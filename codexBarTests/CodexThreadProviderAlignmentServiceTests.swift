import Foundation
import SQLite3
import XCTest

final class CodexThreadProviderAlignmentServiceTests: CodexBarTestCase {
    func testManagedModelProviderDetection() {
        XCTAssertTrue(CodexThreadProviderAlignmentService.isManagedModelProvider("openai"))
        XCTAssertTrue(CodexThreadProviderAlignmentService.isManagedModelProvider("codexbar.openai-oauth"))
        XCTAssertTrue(CodexThreadProviderAlignmentService.isManagedModelProvider("codexbar.relay"))

        XCTAssertFalse(CodexThreadProviderAlignmentService.isManagedModelProvider("CodexPlusPlus"))
        XCTAssertFalse(CodexThreadProviderAlignmentService.isManagedModelProvider("custom"))
        XCTAssertFalse(CodexThreadProviderAlignmentService.isManagedModelProvider("OpenAI"))
        XCTAssertFalse(CodexThreadProviderAlignmentService.isManagedModelProvider(""))
    }

    func testAlignsStateCatalogAndRolloutsWhilePreservingUnmanagedProviders() throws {
        try CodexPaths.ensureDirectories()
        let rolloutManaged1 = try self.writeRollout(
            name: "rollout-1.jsonl",
            provider: "openai",
            extraLines: [#"{"type":"response_item","payload":{"text":"line-2"}}"#]
        )
        let rolloutManaged2 = try self.writeRollout(
            name: "rollout-2.jsonl",
            provider: "codexbar.openai-oauth",
            extraLines: [#"{"type":"response_item","payload":{"text":"keep-me"}}"#]
        )
        let rolloutAlreadyMatched = try self.writeRollout(
            name: "rollout-matched.jsonl",
            provider: "codexbar.relay",
            extraLines: [#"{"type":"response_item","payload":{"text":"unchanged"}}"#]
        )
        let rolloutUnmanaged = try self.writeRollout(
            name: "rollout-unmanaged.jsonl",
            provider: "CodexPlusPlus",
            extraLines: [#"{"type":"response_item","payload":{"text":"third-party"}}"#]
        )

        let matchedDataBefore = try Data(contentsOf: rolloutAlreadyMatched)
        let unmanagedDataBefore = try Data(contentsOf: rolloutUnmanaged)

        // 构造越界路径与指向 codexRoot 外部的符号链接，验证防越界保护。
        let outsideFile = FileManager.default.temporaryDirectory.appendingPathComponent("outside-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: outsideFile) }
        try Data("{\"type\":\"session_meta\",\"payload\":{\"model_provider\":\"openai\"}}\n".utf8).write(to: outsideFile)

        let escapeSymlink = CodexPaths.codexRoot.appendingPathComponent("sessions/escape-link.jsonl")
        try FileManager.default.createDirectory(at: escapeSymlink.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: escapeSymlink, withDestinationURL: outsideFile)

        let stateDBURL = CodexPaths.codexRoot.appendingPathComponent("state_5.sqlite")
        try self.writeStateThreadsDB(
            at: stateDBURL,
            rows: [
                ("t1", "openai", rolloutManaged1.path, 0, 200),
                ("t2", "codexbar.openai-oauth", rolloutManaged2.path, 0, 190),
                ("t3", "codexbar.relay", rolloutAlreadyMatched.path, 0, 180),
                ("t4", "CodexPlusPlus", rolloutUnmanaged.path, 0, 170),
                ("t5", "openai", outsideFile.path, 0, 160),
                ("t6", "openai", escapeSymlink.path, 0, 150),
            ]
        )

        try self.writeDesktopCatalogDB(
            at: CodexPaths.desktopCatalogSQLiteURL,
            rows: [
                ("t1", "openai"),
                ("t2", "codexbar.openai-oauth"),
                ("t4", "CodexPlusPlus"),
                ("t7", "custom"),
            ]
        )

        let queue = DispatchQueue(label: "test.alignment.serial")
        let service = self.makeService(backgroundQueue: queue)
        try service.alignThreads(to: "codexbar.relay")
        queue.sync {}

        let stateProviders = try self.readProviders(at: stateDBURL, table: "threads")
        XCTAssertEqual(stateProviders["t1"], "codexbar.relay")
        XCTAssertEqual(stateProviders["t2"], "codexbar.relay")
        XCTAssertEqual(stateProviders["t3"], "codexbar.relay")
        XCTAssertEqual(stateProviders["t4"], "CodexPlusPlus")

        let catalogProviders = try self.readProviders(at: CodexPaths.desktopCatalogSQLiteURL, table: "local_thread_catalog")
        XCTAssertEqual(catalogProviders["t1"], "codexbar.relay")
        XCTAssertEqual(catalogProviders["t2"], "codexbar.relay")
        XCTAssertEqual(catalogProviders["t4"], "CodexPlusPlus")
        XCTAssertEqual(catalogProviders["t7"], "custom")

        XCTAssertEqual(try self.readRolloutProviderAndLineCount(at: rolloutManaged1).0, "codexbar.relay")
        XCTAssertEqual(try self.readRolloutProviderAndLineCount(at: rolloutManaged1).1, 2)
        XCTAssertEqual(try self.readRolloutProviderAndLineCount(at: rolloutManaged2).0, "codexbar.relay")
        XCTAssertEqual(try Data(contentsOf: rolloutAlreadyMatched), matchedDataBefore)
        XCTAssertEqual(try Data(contentsOf: rolloutUnmanaged), unmanagedDataBefore)

        // 越界文件与符号链接逃逸目标绝不能被修改。
        let outsideText = try String(contentsOf: outsideFile, encoding: .utf8)
        XCTAssertTrue(outsideText.contains(#""model_provider":"openai""#))
    }

    func testSkipsWhenTargetProviderIsUnmanagedAndDoesNotCreateDatabases() throws {
        try CodexPaths.ensureDirectories()
        let service = self.makeService(backgroundQueue: DispatchQueue(label: "test.alignment.noop"))

        try service.alignThreads(to: "CodexPlusPlus")
        try service.alignThreads(to: "codexbar.relay")

        XCTAssertFalse(FileManager.default.fileExists(atPath: CodexPaths.stateSQLiteURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: CodexPaths.desktopCatalogSQLiteURL.path))
    }

    func testSynchronousBatchLimitAndGenerationCancellationOnReentry() throws {
        try CodexPaths.ensureDirectories()
        var rows: [(String, String, String, Int, Int64)] = []
        var rolloutURLs: [URL] = []
        for idx in 1...5 {
            let url = try self.writeRollout(name: "batch-\(idx).jsonl", provider: "openai", extraLines: [])
            rolloutURLs.append(url)
            rows.append(("t\(idx)", "openai", url.path, 0, Int64(100 - idx)))
        }
        try self.writeStateThreadsDB(at: CodexPaths.codexRoot.appendingPathComponent("state_5.sqlite"), rows: rows)

        let queue = DispatchQueue(label: "test.alignment.cancel")
        let gate = DispatchSemaphore(value: 0)
        // 先阻塞后台队列，确保第一次调用的后台任务尚未开始时第二次调用已自增代际号。
        queue.async {
            gate.wait()
        }

        let service = self.makeService(synchronousRolloutLimit: 2, backgroundQueue: queue)
        try service.alignThreads(to: "codexbar.first")

        // 同步前 2 条应已完成，后 3 条在队列阻塞中仍为 openai。
        XCTAssertEqual(try self.readRolloutProviderAndLineCount(at: rolloutURLs[0]).0, "codexbar.first")
        XCTAssertEqual(try self.readRolloutProviderAndLineCount(at: rolloutURLs[1]).0, "codexbar.first")
        XCTAssertEqual(try self.readRolloutProviderAndLineCount(at: rolloutURLs[2]).0, "openai")

        // 第二次调用切换到新目标；同步前 2 条立即改为 codexbar.second，旧后台批次放行后应被代际号取消。
        try service.alignThreads(to: "codexbar.second")
        gate.signal()
        queue.sync {}

        for url in rolloutURLs {
            XCTAssertEqual(try self.readRolloutProviderAndLineCount(at: url).0, "codexbar.second")
        }
    }

    // MARK: - 辅助方法

    private func makeService(
        synchronousRolloutLimit: Int = 50,
        backgroundQueue: DispatchQueue
    ) -> CodexThreadProviderAlignmentService {
        CodexThreadProviderAlignmentService(
            codexRootURL: { CodexPaths.codexRoot },
            stateSQLiteURL: { CodexPaths.stateSQLiteURL },
            desktopCatalogSQLiteURL: { CodexPaths.desktopCatalogSQLiteURL },
            synchronousRolloutLimit: synchronousRolloutLimit,
            backgroundQueue: backgroundQueue
        )
    }

    private func writeRollout(name: String, provider: String, extraLines: [String]) throws -> URL {
        let dir = CodexPaths.codexRoot.appendingPathComponent("sessions/2026/11/27", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        let firstLine = #"{"type":"session_meta","payload":{"id":"\#(name)","model_provider":"\#(provider)","cwd":"/tmp"}}"#
        let content = ([firstLine] + extraLines).joined(separator: "\n") + "\n"
        try CodexPaths.writeSecureFile(Data(content.utf8), to: url)
        return url
    }

    private func readRolloutProviderAndLineCount(at url: URL) throws -> (String, Int) {
        let text = try String(contentsOf: url, encoding: .utf8)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        let firstData = Data(lines[0].utf8)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: firstData, options: []) as? [String: Any])
        let payload = try XCTUnwrap(json["payload"] as? [String: Any])
        let provider = try XCTUnwrap(payload["model_provider"] as? String)
        return (provider, lines.count)
    }

    private func writeStateThreadsDB(at url: URL, rows: [(String, String, String, Int, Int64)]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }

        let sql = """
        CREATE TABLE threads (
            id TEXT PRIMARY KEY,
            model_provider TEXT NOT NULL,
            rollout_path TEXT NOT NULL,
            archived INTEGER NOT NULL DEFAULT 0,
            updated_at INTEGER NOT NULL
        );
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)

        let insertSQL = "INSERT INTO threads (id, model_provider, rollout_path, archived, updated_at) VALUES (?, ?, ?, ?, ?);"
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, insertSQL, -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (id, provider, path, archived, updatedAt) in rows {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, id, -1, transient)
            sqlite3_bind_text(stmt, 2, provider, -1, transient)
            sqlite3_bind_text(stmt, 3, path, -1, transient)
            sqlite3_bind_int(stmt, 4, Int32(archived))
            sqlite3_bind_int64(stmt, 5, updatedAt)
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
        }
    }

    private func writeDesktopCatalogDB(at url: URL, rows: [(String, String)]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }

        let sql = """
        CREATE TABLE local_thread_catalog (
            thread_id TEXT PRIMARY KEY,
            model_provider TEXT NOT NULL
        );
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)

        let insertSQL = "INSERT INTO local_thread_catalog (thread_id, model_provider) VALUES (?, ?);"
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, insertSQL, -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (id, provider) in rows {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, id, -1, transient)
            sqlite3_bind_text(stmt, 2, provider, -1, transient)
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
        }
    }

    private func readProviders(at url: URL, table: String) throws -> [String: String] {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }

        let idColumn = table == "threads" ? "id" : "thread_id"
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT \(idColumn), model_provider FROM \(table);", -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }

        var result: [String: String] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = String(cString: sqlite3_column_text(stmt, 0))
            let provider = String(cString: sqlite3_column_text(stmt, 1))
            result[id] = provider
        }
        return result
    }
}
