import CryptoKit
import Foundation
import SQLite3

private let continuitySQLiteTransientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// 计算 Codex Desktop 全局状态中使用的账号所有者哈希（`ownerHash`）。
enum CodexDesktopOwnerHash {
    private static let authClaimNamespace = "https://api.openai.com/auth"

    /// 从 `auth.json` 数据中解析 `chatgpt_user_id`（为空时回退 `user_id`）与 `account_id`，
    /// 按紧凑 JSON 编码 `[userId, accountId]` 后计算小写 SHA-256 十六进制字符串。
    static func compute(fromAuthJSONData authData: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: authData, options: []) as? [String: Any],
              let tokens = root["tokens"] as? [String: Any],
              let idToken = Self.nonEmptyString(tokens["id_token"]),
              let accountID = Self.nonEmptyString(tokens["account_id"]),
              let payload = Self.decodeJWTPayload(idToken),
              let authClaims = payload[Self.authClaimNamespace] as? [String: Any],
              let userID = Self.nonEmptyString(authClaims["chatgpt_user_id"])
                ?? Self.nonEmptyString(authClaims["user_id"]) else {
            return nil
        }

        guard let encoded = try? JSONSerialization.data(
            withJSONObject: [userID, accountID],
            options: [.withoutEscapingSlashes]
        ) else {
            return nil
        }

        let digest = SHA256.hash(data: encoded)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func decodeJWTPayload(_ jwt: String) -> [String: Any]? {
        let segments = jwt.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count >= 2 else { return nil }
        guard let data = Self.decodeBase64URL(String(segments[1])) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any]
    }

    private static func decodeBase64URL(_ segment: String) -> Data? {
        var base64 = segment
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: base64)
    }

    private static func nonEmptyString(_ raw: Any?) -> String? {
        guard let string = raw as? String else { return nil }
        return string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : string
    }
}

/// 负责在切换 OpenAI OAuth 账号时维持 Codex Desktop 项目列表、工作区路径与侧栏可见性偏好的连续性。
struct CodexDesktopStateContinuityService {
    enum ContinuityError: LocalizedError {
        case invalidGlobalStateJSON
        case sqliteFailed(message: String)
        case incompatibleSchema(message: String)

        var errorDescription: String? {
            switch self {
            case .invalidGlobalStateJSON:
                return "桌面端全局状态文件 .codex-global-state.json 格式无效"
            case let .sqliteFailed(message):
                return "读写桌面端全局状态数据库失败：\(message)"
            case let .incompatibleSchema(message):
                return "桌面端全局状态数据库表结构不兼容：\(message)"
            }
        }
    }

    private struct SettingRow {
        let scope: String
        let key: String
        let value: String
    }

    static let live = CodexDesktopStateContinuityService()

    private static let globalProjectKeys: Set<String> = [
        "local-projects",
        "project-order",
        "pinned-project-ids",
        "remote-projects",
        "thread-project-assignments",
        "sidebar-project-thread-orders",
        "app-server-project-id-by-legacy-project-id-by-host",
        "projectless-thread-ids",
    ]

    private static let ownerWorkspaceKeys: [String] = [
        "electron-saved-workspace-roots",
        "active-workspace-roots",
        "electron-workspace-root-labels",
        "project-writable-roots",
        "thread-workspace-root-hints",
        "thread-writable-roots",
        "thread-projectless-output-directories",
        "selected-project",
    ]

    private static let ownerWorkspaceDictKeys: Set<String> = [
        "electron-workspace-root-labels",
        "project-writable-roots",
        "thread-workspace-root-hints",
        "thread-writable-roots",
        "thread-projectless-output-directories",
    ]

    private static let sidebarAtomKeys: [String] = [
        "flat-project-sidebar-preferences-v1",
        "sidebar-organize-mode-v1",
        "sidebar-collapsed-sections-v1",
    ]

    private static let ownerValuePrefix = "electron-owner-value:"
    private static let ownerAtomsPrefix = "electron-owner-atoms:"
    private static let rendererContentOwnerKey = "electron-renderer-content-owner"

    private let globalStateJSONURLProvider: () -> URL
    private let globalStateJSONBackupURLProvider: () -> URL
    private let globalStateSQLiteURLProvider: () -> URL
    private let globalStateSQLitePreviousURLProvider: () -> URL
    private let writeSecureFile: (Data, URL) throws -> Void
    private let fileManager: FileManager

    init(
        globalStateJSONURL: @escaping () -> URL = { CodexPaths.desktopGlobalStateJSONURL },
        globalStateJSONBackupURL: @escaping () -> URL = { CodexPaths.desktopGlobalStateJSONBackupURL },
        globalStateSQLiteURL: @escaping () -> URL = { CodexPaths.desktopGlobalStateSQLiteURL },
        globalStateSQLitePreviousURL: @escaping () -> URL = { CodexPaths.desktopGlobalStateSQLitePreviousURL },
        writeSecureFile: @escaping (Data, URL) throws -> Void = { data, url in
            try CodexPaths.writeSecureFile(data, to: url)
        },
        fileManager: FileManager = .default
    ) {
        self.globalStateJSONURLProvider = globalStateJSONURL
        self.globalStateJSONBackupURLProvider = globalStateJSONBackupURL
        self.globalStateSQLiteURLProvider = globalStateSQLiteURL
        self.globalStateSQLitePreviousURLProvider = globalStateSQLitePreviousURL
        self.writeSecureFile = writeSecureFile
        self.fileManager = fileManager
    }

    /// 在切换账号时同步桌面端项目与工作区状态，防止 Gate 回退或新 owner 隔离导致项目消失。
    func syncProjectsForAccountSwitch(previousAuthData: Data?, newAuthData: Data) throws {
        let jsonURL = self.globalStateJSONURLProvider()
        let jsonBackupURL = self.globalStateJSONBackupURLProvider()
        let sqliteURL = self.globalStateSQLiteURLProvider()
        let previousSQLiteURL = self.globalStateSQLitePreviousURLProvider()

        let jsonExists = self.fileManager.fileExists(atPath: jsonURL.path)
        let sqliteExists = self.fileManager.fileExists(atPath: sqliteURL.path)
        let previousSQLiteExists = self.fileManager.fileExists(atPath: previousSQLiteURL.path)

        // 三份桌面端状态文件均不存在时直接返回，绝不凭空创建。
        guard jsonExists || sqliteExists || previousSQLiteExists else { return }

        var stateJSON: [String: Any]
        if jsonExists {
            let rawData = try Data(contentsOf: jsonURL)
            guard let parsed = try JSONSerialization.jsonObject(with: rawData, options: []) as? [String: Any] else {
                throw ContinuityError.invalidGlobalStateJSON
            }
            stateJSON = parsed
        } else {
            stateJSON = [:]
        }
        let initialJSON = stateJSON

        var sqliteRendererContentOwner: String?
        if sqliteExists {
            let rows = try self.readRelevantSettings(fromSQLiteAt: sqliteURL)
            self.applyLiveSQLiteRows(
                rows,
                into: &stateJSON,
                rendererContentOwner: &sqliteRendererContentOwner
            )
        } else if previousSQLiteExists {
            let rows = try self.readRelevantSettings(fromSQLiteAt: previousSQLiteURL)
            self.mergePreviousSQLiteRows(
                rows,
                into: &stateJSON,
                rendererContentOwner: &sqliteRendererContentOwner
            )
        }

        let targetOwnerHash = CodexDesktopOwnerHash.compute(fromAuthJSONData: newAuthData)
        if let targetOwnerHash,
           let sourceOwnerHash = self.resolveSourceOwnerHash(
               targetOwnerHash: targetOwnerHash,
               previousAuthData: previousAuthData,
               sqliteRendererContentOwner: sqliteRendererContentOwner,
               stateJSON: stateJSON
           ) {
            self.inheritOwnerState(
                from: sourceOwnerHash,
                to: targetOwnerHash,
                in: &stateJSON
            )
        }

        let jsonChanged: Bool
        if jsonExists {
            jsonChanged = !NSDictionary(dictionary: stateJSON).isEqual(to: initialJSON)
        } else {
            jsonChanged = !stateJSON.isEmpty
        }

        if jsonChanged {
            if jsonExists {
                let existingData = try Data(contentsOf: jsonURL)
                try self.writeSecureFile(existingData, jsonBackupURL)
            }
            let updatedData = try JSONSerialization.data(
                withJSONObject: stateJSON,
                options: [.sortedKeys, .withoutEscapingSlashes]
            )
            try self.writeSecureFile(updatedData, jsonURL)
        }

        if sqliteExists, let targetOwnerHash {
            try self.syncTargetOwnerRowsToExistingSQLite(
                at: sqliteURL,
                targetOwnerHash: targetOwnerHash,
                stateJSON: stateJSON
            )
        }
    }

    // MARK: - SQLite -> JSON 镜像与 .previous 自愈合并

    private func applyLiveSQLiteRows(
        _ rows: [SettingRow],
        into stateJSON: inout [String: Any],
        rendererContentOwner: inout String?
    ) {
        for row in rows {
            if row.scope == "global" {
                if row.key == Self.rendererContentOwnerKey {
                    if let parsed = Self.parseJSONFragment(row.value) as? String, !parsed.isEmpty {
                        rendererContentOwner = parsed
                    }
                    continue
                }
                guard Self.isMirroredGlobalKey(row.key),
                      let parsed = Self.parseJSONFragment(row.value) else {
                    continue
                }
                stateJSON[row.key] = parsed
            } else if row.scope.hasPrefix(Self.ownerAtomsPrefix),
                      Self.sidebarAtomKeys.contains(row.key),
                      let parsed = Self.parseJSONFragment(row.value) {
                var atoms = stateJSON[row.scope] as? [String: Any] ?? [:]
                if atoms[row.key] == nil || atoms[row.key] is NSNull {
                    atoms[row.key] = parsed
                    stateJSON[row.scope] = atoms
                }
            }
        }
    }

    private func mergePreviousSQLiteRows(
        _ rows: [SettingRow],
        into stateJSON: inout [String: Any],
        rendererContentOwner: inout String?
    ) {
        for row in rows {
            if row.scope == "global" {
                if row.key == Self.rendererContentOwnerKey {
                    if let parsed = Self.parseJSONFragment(row.value) as? String, !parsed.isEmpty {
                        rendererContentOwner = parsed
                    }
                    continue
                }
                guard Self.isMirroredGlobalKey(row.key),
                      let parsed = Self.parseJSONFragment(row.value) else {
                    continue
                }
                if let workspaceKey = Self.parseOwnerValueKey(row.key)?.workspaceKey {
                    if let merged = Self.mergeOwnerValue(
                        workspaceKey: workspaceKey,
                        sourceValue: parsed,
                        into: stateJSON[row.key]
                    ) {
                        stateJSON[row.key] = merged
                    }
                } else {
                    stateJSON[row.key] = Self.mergeGlobalProjectValue(
                        key: row.key,
                        sourceValue: parsed,
                        into: stateJSON[row.key]
                    )
                }
            } else if row.scope.hasPrefix(Self.ownerAtomsPrefix),
                      Self.sidebarAtomKeys.contains(row.key),
                      let parsed = Self.parseJSONFragment(row.value) {
                var atoms = stateJSON[row.scope] as? [String: Any] ?? [:]
                if atoms[row.key] == nil || atoms[row.key] is NSNull {
                    atoms[row.key] = parsed
                    stateJSON[row.scope] = atoms
                }
            }
        }
    }

    private static func mergeGlobalProjectValue(
        key: String,
        sourceValue: Any,
        into existingValue: Any?
    ) -> Any {
        guard let existingValue, !(existingValue is NSNull) else {
            return sourceValue
        }

        switch key {
        case "local-projects":
            return Self.mergeProjectObjectArray(sourceValue: sourceValue, into: existingValue)
        case "remote-projects":
            if existingValue is [Any], sourceValue is [Any] {
                return Self.mergeProjectObjectArray(sourceValue: sourceValue, into: existingValue)
            }
            if let existingDict = existingValue as? [String: Any],
               let sourceDict = sourceValue as? [String: Any] {
                return Self.mergeMissingDictionaryEntries(source: sourceDict, into: existingDict)
            }
            return existingValue
        case "project-order", "pinned-project-ids", "projectless-thread-ids":
            guard let existingArray = existingValue as? [String],
                  let sourceArray = sourceValue as? [String] else {
                return existingValue
            }
            return Self.unionStringArray(existing: existingArray, appending: sourceArray)
        case "thread-project-assignments",
             "sidebar-project-thread-orders",
             "app-server-project-id-by-legacy-project-id-by-host":
            guard let existingDict = existingValue as? [String: Any],
                  let sourceDict = sourceValue as? [String: Any] else {
                return existingValue
            }
            return Self.mergeMissingDictionaryEntries(
                source: sourceDict,
                into: existingDict,
                mergeNestedDictionaries: key == "app-server-project-id-by-legacy-project-id-by-host"
            )
        default:
            return existingValue
        }
    }

    private static func mergeProjectObjectArray(sourceValue: Any, into existingValue: Any) -> Any {
        guard let existingArray = existingValue as? [Any],
              let sourceArray = sourceValue as? [Any] else {
            return existingValue
        }
        var merged = existingArray
        var existingIDs = Set(existingArray.compactMap { ($0 as? [String: Any])?["id"] as? String })
        for item in sourceArray {
            if let dict = item as? [String: Any], let id = dict["id"] as? String {
                if existingIDs.insert(id).inserted {
                    merged.append(item)
                }
            } else if !merged.contains(where: { ($0 as AnyObject).isEqual(item) }) {
                merged.append(item)
            }
        }
        return merged
    }

    // MARK: - Owner 间工作区/项目继承

    private func resolveSourceOwnerHash(
        targetOwnerHash: String,
        previousAuthData: Data?,
        sqliteRendererContentOwner: String?,
        stateJSON: [String: Any]
    ) -> String? {
        // ① 优先使用 previousAuthData 计算出的来源 owner（需不同于目标且具有非空工作区/项目或侧栏偏好键）
        if let previousAuthData,
           let previousOwner = CodexDesktopOwnerHash.compute(fromAuthJSONData: previousAuthData),
           previousOwner != targetOwnerHash,
           Self.hasNonEmptyOwnerWorkspaceKeys(for: previousOwner, in: stateJSON)
            || Self.hasSidebarPreferenceKeys(for: previousOwner, in: stateJSON) {
            return previousOwner
        }

        // ② 其次使用状态中的 electron-renderer-content-owner（需不同于目标且具有非空工作区键）
        let rendererOwner = (stateJSON[Self.rendererContentOwnerKey] as? String)
            .flatMap { $0.isEmpty ? nil : $0 }
            ?? sqliteRendererContentOwner
        if let rendererOwner,
           rendererOwner != targetOwnerHash,
           Self.hasNonEmptyOwnerWorkspaceKeys(for: rendererOwner, in: stateJSON) {
            return rendererOwner
        }

        // ③ 最后选择 electron-saved-workspace-roots 元素最多且不同于目标的 owner
        let savedRootsPrefix = "\(Self.ownerValuePrefix)electron-saved-workspace-roots:"
        var bestOwner: String?
        var bestCount = 0
        for (key, value) in stateJSON where key.hasPrefix(savedRootsPrefix) {
            let ownerHash = String(key.dropFirst(savedRootsPrefix.count))
            guard !ownerHash.isEmpty, ownerHash != targetOwnerHash else { continue }
            guard let roots = value as? [Any], !roots.isEmpty else { continue }
            if roots.count > bestCount || (roots.count == bestCount && (bestOwner == nil || ownerHash < bestOwner!)) {
                bestOwner = ownerHash
                bestCount = roots.count
            }
        }
        return bestOwner
    }

    private func inheritOwnerState(
        from sourceOwnerHash: String,
        to targetOwnerHash: String,
        in stateJSON: inout [String: Any]
    ) {
        for workspaceKey in Self.ownerWorkspaceKeys {
            let sourceKey = "\(Self.ownerValuePrefix)\(workspaceKey):\(sourceOwnerHash)"
            let targetKey = "\(Self.ownerValuePrefix)\(workspaceKey):\(targetOwnerHash)"
            guard let sourceValue = stateJSON[sourceKey] else { continue }
            if let merged = Self.mergeOwnerValue(
                workspaceKey: workspaceKey,
                sourceValue: sourceValue,
                into: stateJSON[targetKey]
            ) {
                stateJSON[targetKey] = merged
            }
        }

        let sourceAtomsScope = "\(Self.ownerAtomsPrefix)\(sourceOwnerHash)"
        let targetAtomsScope = "\(Self.ownerAtomsPrefix)\(targetOwnerHash)"
        guard let sourceAtoms = stateJSON[sourceAtomsScope] as? [String: Any] else { return }

        var targetAtoms = stateJSON[targetAtomsScope] as? [String: Any] ?? [:]
        var changedAtoms = false
        for atomKey in Self.sidebarAtomKeys {
            guard let sourceAtomValue = sourceAtoms[atomKey], !(sourceAtomValue is NSNull) else { continue }
            if targetAtoms[atomKey] == nil || targetAtoms[atomKey] is NSNull {
                targetAtoms[atomKey] = sourceAtomValue
                changedAtoms = true
            }
        }
        if changedAtoms {
            stateJSON[targetAtomsScope] = targetAtoms
        }
    }

    private static func mergeOwnerValue(
        workspaceKey: String,
        sourceValue: Any,
        into existingTargetValue: Any?
    ) -> Any? {
        guard !(sourceValue is NSNull) else { return existingTargetValue }

        switch workspaceKey {
        case "electron-saved-workspace-roots":
            guard let sourceRoots = sourceValue as? [String], !sourceRoots.isEmpty else {
                return existingTargetValue
            }
            let existingRoots = existingTargetValue as? [String] ?? []
            return Self.unionStringArray(existing: existingRoots, appending: sourceRoots)

        case "active-workspace-roots":
            if let existingRoots = existingTargetValue as? [Any], !existingRoots.isEmpty {
                return existingTargetValue
            }
            guard let sourceRoots = sourceValue as? [Any], !sourceRoots.isEmpty else {
                return existingTargetValue
            }
            return sourceValue

        case _ where Self.ownerWorkspaceDictKeys.contains(workspaceKey):
            guard let sourceDict = sourceValue as? [String: Any], !sourceDict.isEmpty else {
                return existingTargetValue
            }
            let existingDict = existingTargetValue as? [String: Any] ?? [:]
            return Self.mergeMissingDictionaryEntries(source: sourceDict, into: existingDict)

        case "selected-project":
            if let existingTargetValue, !(existingTargetValue is NSNull) {
                return existingTargetValue
            }
            return sourceValue

        default:
            return existingTargetValue
        }
    }

    private static func hasNonEmptyOwnerWorkspaceKeys(for ownerHash: String, in stateJSON: [String: Any]) -> Bool {
        for workspaceKey in Self.ownerWorkspaceKeys {
            let fullKey = "\(Self.ownerValuePrefix)\(workspaceKey):\(ownerHash)"
            guard let value = stateJSON[fullKey] else { continue }
            if Self.isNonEmptyJSONValue(value) {
                return true
            }
        }
        return false
    }

    private static func hasSidebarPreferenceKeys(for ownerHash: String, in stateJSON: [String: Any]) -> Bool {
        guard let atoms = stateJSON["\(Self.ownerAtomsPrefix)\(ownerHash)"] as? [String: Any] else {
            return false
        }
        return Self.sidebarAtomKeys.contains { key in
            guard let value = atoms[key] else { return false }
            return !(value is NSNull)
        }
    }

    // MARK: - 选择性写回已存在的 .codex-global-state.sqlite

    private func syncTargetOwnerRowsToExistingSQLite(
        at sqliteURL: URL,
        targetOwnerHash: String,
        stateJSON: [String: Any]
    ) throws {
        var desiredRows: [(scope: String, key: String, encodedValue: String, rawValue: Any)] = []

        for workspaceKey in Self.ownerWorkspaceKeys {
            let fullKey = "\(Self.ownerValuePrefix)\(workspaceKey):\(targetOwnerHash)"
            guard let rawValue = stateJSON[fullKey],
                  let encoded = Self.encodeJSONFragment(rawValue) else {
                continue
            }
            desiredRows.append((scope: "global", key: fullKey, encodedValue: encoded, rawValue: rawValue))
        }

        let targetAtomsScope = "\(Self.ownerAtomsPrefix)\(targetOwnerHash)"
        if let targetAtoms = stateJSON[targetAtomsScope] as? [String: Any] {
            for atomKey in Self.sidebarAtomKeys {
                guard let rawValue = targetAtoms[atomKey],
                      !(rawValue is NSNull),
                      let encoded = Self.encodeJSONFragment(rawValue) else {
                    continue
                }
                desiredRows.append((scope: targetAtomsScope, key: atomKey, encodedValue: encoded, rawValue: rawValue))
            }
        }

        guard !desiredRows.isEmpty else { return }

        try self.withDatabase(at: sqliteURL, flags: SQLITE_OPEN_READWRITE) { database in
            try Self.validateSettingsSchema(in: database)
            let existingByScopeKey = try self.readTargetOwnerValues(
                in: database,
                targetOwnerHash: targetOwnerHash,
                targetAtomsScope: targetAtomsScope
            )

            let rowsToUpsert = desiredRows.filter { candidate in
                guard let existingRawText = existingByScopeKey["\(candidate.scope)\u{0}\(candidate.key)"] else {
                    return true
                }
                if let existingParsed = Self.parseJSONFragment(existingRawText) {
                    return !Self.jsonValuesEqual(existingParsed, candidate.rawValue)
                }
                return existingRawText != candidate.encodedValue
            }

            guard !rowsToUpsert.isEmpty else { return }

            try Self.exec("BEGIN IMMEDIATE;", in: database)
            do {
                let statement = try ContinuitySQLiteStatement(
                    database: database,
                    sql: "INSERT OR REPLACE INTO settings (scope, key, value) VALUES (?, ?, ?);"
                )
                for row in rowsToUpsert {
                    try statement.reset()
                    try statement.bindText(row.scope, at: 1)
                    try statement.bindText(row.key, at: 2)
                    try statement.bindText(row.encodedValue, at: 3)
                    try statement.stepDone()
                }
                try Self.exec("COMMIT;", in: database)
            } catch {
                try? Self.exec("ROLLBACK;", in: database)
                throw error
            }
        }
    }

    // MARK: - SQLite 工具函数

    private func readRelevantSettings(fromSQLiteAt url: URL) throws -> [SettingRow] {
        try self.withDatabase(at: url, flags: SQLITE_OPEN_READONLY) { database in
            try Self.validateSettingsSchema(in: database)
            let statement = try ContinuitySQLiteStatement(
                database: database,
                sql: """
                SELECT scope, key, value
                FROM settings
                WHERE scope = 'global' OR scope LIKE 'electron-owner-atoms:%';
                """
            )

            var rows: [SettingRow] = []
            while true {
                let step = sqlite3_step(statement.handle)
                switch step {
                case SQLITE_ROW:
                    if let scope = statement.text(at: 0),
                       let key = statement.text(at: 1),
                       let value = statement.text(at: 2) {
                        rows.append(SettingRow(scope: scope, key: key, value: value))
                    }
                case SQLITE_DONE:
                    return rows
                default:
                    throw ContinuityError.sqliteFailed(message: Self.errorMessage(for: database, code: step))
                }
            }
        }
    }

    private func readTargetOwnerValues(
        in database: OpaquePointer,
        targetOwnerHash: String,
        targetAtomsScope: String
    ) throws -> [String: String] {
        let statement = try ContinuitySQLiteStatement(
            database: database,
            sql: """
            SELECT scope, key, value
            FROM settings
            WHERE (scope = 'global' AND key LIKE ?) OR scope = ?;
            """
        )
        try statement.bindText("\(Self.ownerValuePrefix)%:\(targetOwnerHash)", at: 1)
        try statement.bindText(targetAtomsScope, at: 2)

        var existing: [String: String] = [:]
        while true {
            let step = sqlite3_step(statement.handle)
            switch step {
            case SQLITE_ROW:
                if let scope = statement.text(at: 0),
                   let key = statement.text(at: 1),
                   let value = statement.text(at: 2) {
                    existing["\(scope)\u{0}\(key)"] = value
                }
            case SQLITE_DONE:
                return existing
            default:
                throw ContinuityError.sqliteFailed(message: Self.errorMessage(for: database, code: step))
            }
        }
    }

    private func withDatabase<T>(
        at url: URL,
        flags: Int32,
        work: (OpaquePointer) throws -> T
    ) throws -> T {
        var database: OpaquePointer?
        let openResult = sqlite3_open_v2(url.path, &database, flags, nil)
        guard openResult == SQLITE_OK, let database else {
            let message = database.map { Self.errorMessage(for: $0, code: openResult) }
                ?? "无法打开 \(url.lastPathComponent)（错误码 \(openResult)）"
            sqlite3_close(database)
            throw ContinuityError.sqliteFailed(message: message)
        }
        defer { sqlite3_close(database) }

        try Self.exec("PRAGMA busy_timeout = 1000;", in: database)
        return try work(database)
    }

    private static func validateSettingsSchema(in database: OpaquePointer) throws {
        let tableCheck = try ContinuitySQLiteStatement(
            database: database,
            sql: "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'settings' LIMIT 1;"
        )
        let tableStep = sqlite3_step(tableCheck.handle)
        guard tableStep == SQLITE_ROW else {
            if tableStep == SQLITE_DONE {
                throw ContinuityError.incompatibleSchema(message: "缺少 settings 表")
            }
            throw ContinuityError.sqliteFailed(message: Self.errorMessage(for: database, code: tableStep))
        }

        let columnsCheck = try ContinuitySQLiteStatement(
            database: database,
            sql: "PRAGMA table_info(settings);"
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
                let required: Set<String> = ["scope", "key", "value"]
                let missing = required.subtracting(columns)
                guard missing.isEmpty else {
                    throw ContinuityError.incompatibleSchema(
                        message: "settings 表缺少必要列：\(missing.sorted().joined(separator: ", "))"
                    )
                }
                return
            default:
                throw ContinuityError.sqliteFailed(message: Self.errorMessage(for: database, code: step))
            }
        }
    }

    private static func exec(_ sql: String, in database: OpaquePointer) throws {
        var errorPointer: UnsafeMutablePointer<Int8>?
        let result = sqlite3_exec(database, sql, nil, nil, &errorPointer)
        guard result == SQLITE_OK else {
            let message = errorPointer.map { String(cString: $0) } ?? Self.errorMessage(for: database, code: result)
            sqlite3_free(errorPointer)
            throw ContinuityError.sqliteFailed(message: message)
        }
    }

    private static func errorMessage(for database: OpaquePointer, code: Int32) -> String {
        if let pointer = sqlite3_errmsg(database) {
            return String(cString: pointer)
        }
        return "SQLite 错误（\(code)）"
    }

    // MARK: - 键与 JSON 辅助方法

    private static func isMirroredGlobalKey(_ key: String) -> Bool {
        Self.globalProjectKeys.contains(key) || Self.parseOwnerValueKey(key) != nil
    }

    private static func parseOwnerValueKey(_ key: String) -> (workspaceKey: String, ownerHash: String)? {
        guard key.hasPrefix(Self.ownerValuePrefix) else { return nil }
        let remainder = key.dropFirst(Self.ownerValuePrefix.count)
        guard let separator = remainder.firstIndex(of: ":") else { return nil }
        let workspaceKey = String(remainder[..<separator])
        let ownerHash = String(remainder[remainder.index(after: separator)...])
        guard Self.ownerWorkspaceKeys.contains(workspaceKey), !ownerHash.isEmpty else {
            return nil
        }
        return (workspaceKey, ownerHash)
    }

    private static func parseJSONFragment(_ text: String) -> Any? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    private static func encodeJSONFragment(_ value: Any) -> String? {
        // 使用单元素数组包装，安全编码字符串、布尔、数字、null 及容器类型，避免 NSJSONSerialization 顶层类型异常。
        guard JSONSerialization.isValidJSONObject([value]),
              let wrappedData = try? JSONSerialization.data(
                  withJSONObject: [value],
                  options: [.sortedKeys, .withoutEscapingSlashes]
              ),
              let wrappedString = String(data: wrappedData, encoding: .utf8),
              wrappedString.count >= 2,
              wrappedString.first == "[",
              wrappedString.last == "]" else {
            return nil
        }
        return String(wrappedString.dropFirst().dropLast())
    }

    private static func jsonValuesEqual(_ lhs: Any, _ rhs: Any) -> Bool {
        if let leftDict = lhs as? [String: Any], let rightDict = rhs as? [String: Any] {
            return NSDictionary(dictionary: leftDict).isEqual(to: rightDict)
        }
        if let leftArray = lhs as? [Any], let rightArray = rhs as? [Any] {
            return NSArray(array: leftArray).isEqual(to: rightArray)
        }
        return (lhs as AnyObject).isEqual(rhs)
    }

    private static func isNonEmptyJSONValue(_ value: Any) -> Bool {
        if value is NSNull { return false }
        if let array = value as? [Any] { return !array.isEmpty }
        if let dict = value as? [String: Any] { return !dict.isEmpty }
        if let string = value as? String { return !string.isEmpty }
        return true
    }

    private static func unionStringArray(existing: [String], appending source: [String]) -> [String] {
        var result = existing
        var seen = Set(existing)
        for item in source where seen.insert(item).inserted {
            result.append(item)
        }
        return result
    }

    private static func mergeMissingDictionaryEntries(
        source: [String: Any],
        into existing: [String: Any],
        mergeNestedDictionaries: Bool = false
    ) -> [String: Any] {
        var result = existing
        for (key, sourceValue) in source {
            if let existingValue = result[key], !(existingValue is NSNull) {
                if mergeNestedDictionaries,
                   let existingNested = existingValue as? [String: Any],
                   let sourceNested = sourceValue as? [String: Any] {
                    result[key] = Self.mergeMissingDictionaryEntries(
                        source: sourceNested,
                        into: existingNested,
                        mergeNestedDictionaries: false
                    )
                }
                continue
            }
            if !(sourceValue is NSNull) {
                result[key] = sourceValue
            }
        }
        return result
    }
}

private final class ContinuitySQLiteStatement {
    let handle: OpaquePointer
    private let database: OpaquePointer

    init(database: OpaquePointer, sql: String) throws {
        self.database = database
        var handle: OpaquePointer?
        let result = sqlite3_prepare_v2(database, sql, -1, &handle, nil)
        guard result == SQLITE_OK, let handle else {
            let message = sqlite3_errmsg(database).map { String(cString: $0) } ?? "SQLite prepare 失败"
            throw CodexDesktopStateContinuityService.ContinuityError.sqliteFailed(message: message)
        }
        self.handle = handle
    }

    deinit {
        sqlite3_finalize(self.handle)
    }

    func reset() throws {
        guard sqlite3_reset(self.handle) == SQLITE_OK,
              sqlite3_clear_bindings(self.handle) == SQLITE_OK else {
            let message = sqlite3_errmsg(self.database).map { String(cString: $0) } ?? "SQLite reset 失败"
            throw CodexDesktopStateContinuityService.ContinuityError.sqliteFailed(message: message)
        }
    }

    func bindText(_ value: String, at index: Int32) throws {
        guard sqlite3_bind_text(
            self.handle,
            index,
            value,
            -1,
            continuitySQLiteTransientDestructor
        ) == SQLITE_OK else {
            let message = sqlite3_errmsg(self.database).map { String(cString: $0) } ?? "SQLite bind 失败"
            throw CodexDesktopStateContinuityService.ContinuityError.sqliteFailed(message: message)
        }
    }

    func stepDone() throws {
        let result = sqlite3_step(self.handle)
        guard result == SQLITE_DONE else {
            let message = sqlite3_errmsg(self.database).map { String(cString: $0) } ?? "SQLite step 失败"
            throw CodexDesktopStateContinuityService.ContinuityError.sqliteFailed(message: message)
        }
    }

    func text(at column: Int32) -> String? {
        guard let pointer = sqlite3_column_text(self.handle, column) else { return nil }
        return String(cString: pointer)
    }
}
