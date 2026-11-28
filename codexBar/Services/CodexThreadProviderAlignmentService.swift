import Foundation
import SQLite3

private let alignmentSQLiteTransientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// 在切换受管模型提供商时，同步对齐已有会话的 `model_provider` 记录，
/// 避免 Codex Desktop 在 OpenAI OAuth 与兼容中转间切换后出现「模型提供商不匹配」错误。
final class CodexThreadProviderAlignmentService {
    enum AlignmentError: LocalizedError {
        case sqliteFailed(message: String)
        case incompatibleSchema(message: String)

        var errorDescription: String? {
            switch self {
            case let .sqliteFailed(message):
                return "更新会话提供商数据库失败：\(message)"
            case let .incompatibleSchema(message):
                return "会话数据库表结构不兼容：\(message)"
            }
        }
    }

    static let live = CodexThreadProviderAlignmentService()
    static let defaultSynchronousRolloutLimit = 50
    private static let managedProviderPrefix = "codexbar."
    private static let streamChunkSize = 65_536

    private let codexRootURLProvider: () -> URL
    private let stateSQLiteURLProvider: () -> URL
    private let desktopCatalogSQLiteURLProvider: () -> URL
    private let synchronousRolloutLimit: Int
    private let backgroundQueue: DispatchQueue
    private let fileManager: FileManager

    private let generationLock = NSLock()
    private var generation: UInt64 = 0

    init(
        codexRootURL: @escaping () -> URL = { CodexPaths.codexRoot },
        stateSQLiteURL: @escaping () -> URL = { CodexPaths.stateSQLiteURL },
        desktopCatalogSQLiteURL: @escaping () -> URL = { CodexPaths.desktopCatalogSQLiteURL },
        synchronousRolloutLimit: Int = CodexThreadProviderAlignmentService.defaultSynchronousRolloutLimit,
        backgroundQueue: DispatchQueue = DispatchQueue(
            label: "com.codexbar.thread-provider-alignment",
            qos: .utility
        ),
        fileManager: FileManager = .default
    ) {
        self.codexRootURLProvider = codexRootURL
        self.stateSQLiteURLProvider = stateSQLiteURL
        self.desktopCatalogSQLiteURLProvider = desktopCatalogSQLiteURL
        self.synchronousRolloutLimit = max(0, synchronousRolloutLimit)
        self.backgroundQueue = backgroundQueue
        self.fileManager = fileManager
    }

    /// 仅 `openai` 或 `codexbar.` 前缀属于 Codexbar 受管提供商；第三方自建提供商严禁改动。
    static func isManagedModelProvider(_ id: String) -> Bool {
        id == "openai" || id.hasPrefix(Self.managedProviderPrefix)
    }

    /// 将受管历史会话（`state_*.sqlite`、`sqlite/codex.db` 及 rollout JSONL）对齐到目标受管提供商。
    func alignThreads(to targetProvider: String) throws {
        guard Self.isManagedModelProvider(targetProvider) else { return }

        let activeGeneration = self.advanceGeneration()
        let codexRootURL = self.codexRootURLProvider()
        let stateDBURL = self.stateSQLiteURLProvider()
        let catalogDBURL = self.desktopCatalogSQLiteURLProvider()

        var rolloutPaths: [String] = []
        if self.fileManager.fileExists(atPath: stateDBURL.path) {
            rolloutPaths = try self.updateStateDatabase(at: stateDBURL, to: targetProvider)
        }

        if self.fileManager.fileExists(atPath: catalogDBURL.path) {
            try self.updateDesktopCatalogDatabase(at: catalogDBURL, to: targetProvider)
        }

        guard !rolloutPaths.isEmpty else { return }

        let syncPaths = Array(rolloutPaths.prefix(self.synchronousRolloutLimit))
        let asyncPaths = Array(rolloutPaths.dropFirst(self.synchronousRolloutLimit))

        for path in syncPaths {
            guard self.isGenerationCurrent(activeGeneration) else { return }
            self.rewriteRolloutIfNeeded(atPath: path, targetProvider: targetProvider, codexRootURL: codexRootURL)
        }

        guard !asyncPaths.isEmpty else { return }
        self.backgroundQueue.async { [weak self] in
            guard let self else { return }
            for path in asyncPaths {
                guard self.isGenerationCurrent(activeGeneration) else { return }
                self.rewriteRolloutIfNeeded(atPath: path, targetProvider: targetProvider, codexRootURL: codexRootURL)
            }
        }
    }

    // MARK: - 代际取消控制

    private func advanceGeneration() -> UInt64 {
        self.generationLock.lock()
        defer { self.generationLock.unlock() }
        self.generation &+= 1
        return self.generation
    }

    private func isGenerationCurrent(_ token: UInt64) -> Bool {
        self.generationLock.lock()
        defer { self.generationLock.unlock() }
        return self.generation == token
    }

    // MARK: - 步骤 1 & 2：更新 SQLite 数据库

    private func updateStateDatabase(at url: URL, to targetProvider: String) throws -> [String] {
        try self.withReadWriteDatabase(at: url) { database in
            try Self.validateTable(
                in: database,
                table: "threads",
                requiredColumns: ["rollout_path", "model_provider", "archived", "updated_at"]
            )

            let selectStatement = try AlignmentSQLiteStatement(
                database: database,
                sql: """
                SELECT rollout_path
                FROM threads
                WHERE (model_provider = 'openai' OR model_provider LIKE 'codexbar.%')
                  AND model_provider != ?
                ORDER BY archived ASC, updated_at DESC;
                """
            )
            try selectStatement.bindText(targetProvider, at: 1)

            var paths: [String] = []
            var seen = Set<String>()
            while true {
                let step = sqlite3_step(selectStatement.handle)
                switch step {
                case SQLITE_ROW:
                    if let path = selectStatement.text(at: 0),
                       !path.isEmpty,
                       seen.insert(path).inserted {
                        paths.append(path)
                    }
                case SQLITE_DONE:
                    try self.executeManagedProviderUpdate(
                        in: database,
                        table: "threads",
                        targetProvider: targetProvider
                    )
                    return paths
                default:
                    throw AlignmentError.sqliteFailed(message: Self.errorMessage(for: database, code: step))
                }
            }
        }
    }

    private func updateDesktopCatalogDatabase(at url: URL, to targetProvider: String) throws {
        try self.withReadWriteDatabase(at: url) { database in
            try Self.validateTable(
                in: database,
                table: "local_thread_catalog",
                requiredColumns: ["model_provider"]
            )
            try self.executeManagedProviderUpdate(
                in: database,
                table: "local_thread_catalog",
                targetProvider: targetProvider
            )
        }
    }

    private func executeManagedProviderUpdate(
        in database: OpaquePointer,
        table: String,
        targetProvider: String
    ) throws {
        try Self.exec("BEGIN IMMEDIATE;", in: database)
        do {
            let updateStatement = try AlignmentSQLiteStatement(
                database: database,
                sql: """
                UPDATE \(table)
                SET model_provider = ?
                WHERE (model_provider = 'openai' OR model_provider LIKE 'codexbar.%')
                  AND model_provider != ?;
                """
            )
            try updateStatement.bindText(targetProvider, at: 1)
            try updateStatement.bindText(targetProvider, at: 2)
            try updateStatement.stepDone()
            try Self.exec("COMMIT;", in: database)
        } catch {
            try? Self.exec("ROLLBACK;", in: database)
            throw error
        }
    }

    // MARK: - 步骤 3：安全流式改写 rollout JSONL 首行

    private func rewriteRolloutIfNeeded(
        atPath rawPath: String,
        targetProvider: String,
        codexRootURL: URL
    ) {
        guard let fileURL = self.validatedLocalRolloutURL(rawPath: rawPath, codexRootURL: codexRootURL) else {
            return
        }

        do {
            let readHandle = try FileHandle(forReadingFrom: fileURL)
            var readClosed = false
            defer {
                if !readClosed {
                    try? readHandle.close()
                }
            }

            var firstLineBuffer = Data()
            var newlineOffset: UInt64?
            var consumedBytes: UInt64 = 0

            while true {
                guard let chunk = try readHandle.read(upToCount: 8192), !chunk.isEmpty else {
                    break
                }
                if let newlineIndex = chunk.firstIndex(of: 0x0A) {
                    let prefixCount = chunk.distance(from: chunk.startIndex, to: newlineIndex)
                    firstLineBuffer.append(chunk[..<newlineIndex])
                    newlineOffset = consumedBytes + UInt64(prefixCount)
                    break
                }
                firstLineBuffer.append(chunk)
                consumedBytes += UInt64(chunk.count)
            }

            guard !firstLineBuffer.isEmpty else { return }

            let hadCarriageReturn = firstLineBuffer.last == 0x0D
            let jsonLineData = hadCarriageReturn ? firstLineBuffer.dropLast() : firstLineBuffer

            guard var rootObject = try JSONSerialization.jsonObject(with: jsonLineData, options: []) as? [String: Any],
                  rootObject["type"] as? String == "session_meta",
                  var payload = rootObject["payload"] as? [String: Any],
                  let currentProvider = payload["model_provider"] as? String,
                  Self.isManagedModelProvider(currentProvider),
                  currentProvider != targetProvider else {
                return
            }

            payload["model_provider"] = targetProvider
            rootObject["payload"] = payload

            let updatedLineData = try JSONSerialization.data(
                withJSONObject: rootObject,
                options: [.withoutEscapingSlashes]
            )

            let originalPermissions = (try? self.fileManager.attributesOfItem(atPath: fileURL.path)[.posixPermissions]) as? NSNumber
            let directory = fileURL.deletingLastPathComponent()
            let tempURL = directory.appendingPathComponent("." + fileURL.lastPathComponent + "." + UUID().uuidString + ".tmp")
            defer {
                try? self.fileManager.removeItem(at: tempURL)
            }

            guard self.fileManager.createFile(atPath: tempURL.path, contents: nil) else { return }
            let writeHandle = try FileHandle(forWritingTo: tempURL)
            var writeClosed = false
            defer {
                if !writeClosed {
                    try? writeHandle.close()
                }
            }

            try writeHandle.write(contentsOf: updatedLineData)
            if let newlineOffset {
                if hadCarriageReturn {
                    try writeHandle.write(contentsOf: Data([0x0D, 0x0A]))
                } else {
                    try writeHandle.write(contentsOf: Data([0x0A]))
                }
                try readHandle.seek(toOffset: newlineOffset + 1)
                while true {
                    guard let chunk = try readHandle.read(upToCount: Self.streamChunkSize), !chunk.isEmpty else {
                        break
                    }
                    try writeHandle.write(contentsOf: chunk)
                }
            }

            try writeHandle.close()
            writeClosed = true
            try readHandle.close()
            readClosed = true

            if let originalPermissions {
                try? self.fileManager.setAttributes([.posixPermissions: originalPermissions], ofItemAtPath: tempURL.path)
            }

            _ = try self.fileManager.replaceItemAt(
                fileURL,
                withItemAt: tempURL,
                backupItemName: nil,
                options: []
            )

            if let originalPermissions {
                try? self.fileManager.setAttributes([.posixPermissions: originalPermissions], ofItemAtPath: fileURL.path)
            }
        } catch {
            NSLog("codexbar 改写会话元数据失败（%@）：%@", fileURL.lastPathComponent, error.localizedDescription)
        }
    }

    private func validatedLocalRolloutURL(rawPath: String, codexRootURL: URL) -> URL? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.hasPrefix("/") else { return nil }

        let canonicalRoot = codexRootURL.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"

        let standardizedInput = URL(fileURLWithPath: trimmed).standardizedFileURL
        // 阻止未解析符号链接前的相对越界路径，以及解析符号链接后逃逸出 codexRoot 的路径。
        let resolvedURL = standardizedInput.resolvingSymlinksInPath().standardizedFileURL
        guard resolvedURL.path.hasPrefix(rootPrefix) else { return nil }

        var isDirectory: ObjCBool = false
        guard self.fileManager.fileExists(atPath: resolvedURL.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return nil
        }
        return resolvedURL
    }

    // MARK: - SQLite 工具函数

    private func withReadWriteDatabase<T>(at url: URL, work: (OpaquePointer) throws -> T) throws -> T {
        var database: OpaquePointer?
        let openResult = sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil)
        guard openResult == SQLITE_OK, let database else {
            let message = database.map { Self.errorMessage(for: $0, code: openResult) }
                ?? "无法打开 \(url.lastPathComponent)（错误码 \(openResult)）"
            sqlite3_close(database)
            throw AlignmentError.sqliteFailed(message: message)
        }
        defer { sqlite3_close(database) }

        try Self.exec("PRAGMA busy_timeout = 1000;", in: database)
        return try work(database)
    }

    private static func validateTable(
        in database: OpaquePointer,
        table: String,
        requiredColumns: Set<String>
    ) throws {
        let tableCheck = try AlignmentSQLiteStatement(
            database: database,
            sql: "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1;"
        )
        try tableCheck.bindText(table, at: 1)
        let tableStep = sqlite3_step(tableCheck.handle)
        guard tableStep == SQLITE_ROW else {
            if tableStep == SQLITE_DONE {
                throw AlignmentError.incompatibleSchema(message: "缺少 \(table) 表")
            }
            throw AlignmentError.sqliteFailed(message: Self.errorMessage(for: database, code: tableStep))
        }

        let columnsCheck = try AlignmentSQLiteStatement(
            database: database,
            sql: "PRAGMA table_info(\(table));"
        )
        var columns: Set<String> = []
        while true {
            let step = sqlite3_step(columnsCheck.handle)
            switch step {
            case SQLITE_ROW:
                if let name = columnsCheck.text(at: 1) {
                    columns.insert(name)
                }
            case SQLITE_DONE:
                let missing = requiredColumns.subtracting(columns)
                guard missing.isEmpty else {
                    throw AlignmentError.incompatibleSchema(
                        message: "\(table) 表缺少必要列：\(missing.sorted().joined(separator: ", "))"
                    )
                }
                return
            default:
                throw AlignmentError.sqliteFailed(message: Self.errorMessage(for: database, code: step))
            }
        }
    }

    private static func exec(_ sql: String, in database: OpaquePointer) throws {
        var errorPointer: UnsafeMutablePointer<Int8>?
        let result = sqlite3_exec(database, sql, nil, nil, &errorPointer)
        guard result == SQLITE_OK else {
            let message = errorPointer.map { String(cString: $0) } ?? Self.errorMessage(for: database, code: result)
            sqlite3_free(errorPointer)
            throw AlignmentError.sqliteFailed(message: message)
        }
    }

    private static func errorMessage(for database: OpaquePointer, code: Int32) -> String {
        if let pointer = sqlite3_errmsg(database) {
            return String(cString: pointer)
        }
        return "SQLite 错误（\(code)）"
    }
}

private final class AlignmentSQLiteStatement {
    let handle: OpaquePointer
    private let database: OpaquePointer

    init(database: OpaquePointer, sql: String) throws {
        self.database = database
        var handle: OpaquePointer?
        let result = sqlite3_prepare_v2(database, sql, -1, &handle, nil)
        guard result == SQLITE_OK, let handle else {
            let message = sqlite3_errmsg(database).map { String(cString: $0) } ?? "SQLite prepare 失败"
            throw CodexThreadProviderAlignmentService.AlignmentError.sqliteFailed(message: message)
        }
        self.handle = handle
    }

    deinit {
        sqlite3_finalize(self.handle)
    }

    func bindText(_ value: String, at index: Int32) throws {
        guard sqlite3_bind_text(
            self.handle,
            index,
            value,
            -1,
            alignmentSQLiteTransientDestructor
        ) == SQLITE_OK else {
            let message = sqlite3_errmsg(self.database).map { String(cString: $0) } ?? "SQLite bind 失败"
            throw CodexThreadProviderAlignmentService.AlignmentError.sqliteFailed(message: message)
        }
    }

    func stepDone() throws {
        let result = sqlite3_step(self.handle)
        guard result == SQLITE_DONE else {
            let message = sqlite3_errmsg(self.database).map { String(cString: $0) } ?? "SQLite step 失败"
            throw CodexThreadProviderAlignmentService.AlignmentError.sqliteFailed(message: message)
        }
    }

    func text(at column: Int32) -> String? {
        guard let pointer = sqlite3_column_text(self.handle, column) else { return nil }
        return String(cString: pointer)
    }
}
