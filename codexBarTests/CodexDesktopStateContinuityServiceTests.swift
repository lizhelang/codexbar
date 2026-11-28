import CryptoKit
import Foundation
import SQLite3
import XCTest

final class CodexDesktopStateContinuityServiceTests: CodexBarTestCase {
    func testOwnerHashComputeUsesChatGPTUserIDAndFallsBackToUserID() throws {
        let jwtWithChatGPTUserID = try self.makeJWT(payload: [
            "https://api.openai.com/auth": [
                "chatgpt_user_id": "user-primary",
                "user_id": "user-fallback",
            ],
        ])
        let authPrimary = try self.makeAuthJSON(idToken: jwtWithChatGPTUserID, accountID: "acct-123")
        let expectedPrimary = self.expectedOwnerHash(userID: "user-primary", accountID: "acct-123")
        XCTAssertEqual(CodexDesktopOwnerHash.compute(fromAuthJSONData: authPrimary), expectedPrimary)
        XCTAssertEqual(expectedPrimary.count, 64)

        let jwtWithFallbackOnly = try self.makeJWT(payload: [
            "https://api.openai.com/auth": [
                "chatgpt_user_id": "",
                "user_id": "user-fallback",
            ],
        ])
        let authFallback = try self.makeAuthJSON(idToken: jwtWithFallbackOnly, accountID: "acct-456")
        let expectedFallback = self.expectedOwnerHash(userID: "user-fallback", accountID: "acct-456")
        XCTAssertEqual(CodexDesktopOwnerHash.compute(fromAuthJSONData: authFallback), expectedFallback)

        let invalidAuth = Data(#"{"tokens":{"id_token":"not-a-jwt","account_id":"acct-1"}}"#.utf8)
        XCTAssertNil(CodexDesktopOwnerHash.compute(fromAuthJSONData: invalidAuth))
    }

    func testDoesNotCreateFilesWhenNoDesktopStateFilesExist() throws {
        let service = self.makeService()
        let authData = try self.makeAuthJSON(userID: "user-a", accountID: "acct-a")

        try service.syncProjectsForAccountSwitch(previousAuthData: nil, newAuthData: authData)

        XCTAssertFalse(FileManager.default.fileExists(atPath: CodexPaths.desktopGlobalStateJSONURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: CodexPaths.desktopGlobalStateJSONBackupURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: CodexPaths.desktopGlobalStateSQLiteURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: CodexPaths.desktopGlobalStateSQLitePreviousURL.path))
    }

    func testMirrorsLiveSQLiteProjectsAndSidebarAtomsToJSONWithBackup() throws {
        let authA = try self.makeAuthJSON(userID: "user-a", accountID: "acct-a")
        let ownerA = try XCTUnwrap(CodexDesktopOwnerHash.compute(fromAuthJSONData: authA))

        let staleJSON: [String: Any] = [
            "local-projects": [["id": "proj-1", "name": "Legacy"]],
            "project-order": ["proj-1"],
            "electron-owner-atoms:\(ownerA)": [
                "sidebar-organize-mode-v1": "project",
            ],
            "unrelated-setting": "keep-me",
        ]
        try self.writeJSON(staleJSON, to: CodexPaths.desktopGlobalStateJSONURL)

        try self.writeSettingsSQLite(
            at: CodexPaths.desktopGlobalStateSQLiteURL,
            rows: [
                ("global", "local-projects", #"[{"id":"proj-1","name":"One"},{"id":"proj-2","name":"Two"}]"#),
                ("global", "project-order", #"["proj-1","proj-2"]"#),
                ("global", "pinned-project-ids", #"["proj-2"]"#),
                ("global", "remote-projects", #"[{"id":"remote-1"}]"#),
                ("global", "thread-project-assignments", #"{"thr-1":"proj-2"}"#),
                ("global", "sidebar-project-thread-orders", #"{"proj-2":["thr-1"]}"#),
                ("global", "app-server-project-id-by-legacy-project-id-by-host", #"{"local":{"proj-2":"srv-2"}}"#),
                ("global", "projectless-thread-ids", #"["thr-loose"]"#),
                ("global", "electron-owner-value:electron-saved-workspace-roots:\(ownerA)", #"["/repo/one","/repo/two"]"#),
                ("electron-owner-atoms:\(ownerA)", "flat-project-sidebar-preferences-v1", #"{"mode":"project"}"#),
                ("electron-owner-atoms:\(ownerA)", "sidebar-organize-mode-v1", #""recent""#),
                ("electron-owner-atoms:\(ownerA)", "sidebar-collapsed-sections-v1", #"{"threads":false}"#),
            ]
        )

        try self.makeService().syncProjectsForAccountSwitch(previousAuthData: nil, newAuthData: authA)

        XCTAssertTrue(FileManager.default.fileExists(atPath: CodexPaths.desktopGlobalStateJSONBackupURL.path))
        let backup = try self.readJSON(at: CodexPaths.desktopGlobalStateJSONBackupURL)
        XCTAssertEqual((backup["local-projects"] as? [[String: Any]])?.count, 1)

        let updated = try self.readJSON(at: CodexPaths.desktopGlobalStateJSONURL)
        XCTAssertEqual(updated["unrelated-setting"] as? String, "keep-me")
        XCTAssertEqual((updated["local-projects"] as? [[String: Any]])?.count, 2)
        XCTAssertEqual(updated["project-order"] as? [String], ["proj-1", "proj-2"])
        XCTAssertEqual(updated["pinned-project-ids"] as? [String], ["proj-2"])
        XCTAssertEqual(updated["projectless-thread-ids"] as? [String], ["thr-loose"])
        XCTAssertEqual((updated["thread-project-assignments"] as? [String: String])?["thr-1"], "proj-2")
        XCTAssertEqual(
            updated["electron-owner-value:electron-saved-workspace-roots:\(ownerA)"] as? [String],
            ["/repo/one", "/repo/two"]
        )

        let atoms = try XCTUnwrap(updated["electron-owner-atoms:\(ownerA)"] as? [String: Any])
        // 已存在的侧栏键不被 SQLite 覆盖，仅补齐缺失键。
        XCTAssertEqual(atoms["sidebar-organize-mode-v1"] as? String, "project")
        XCTAssertEqual((atoms["flat-project-sidebar-preferences-v1"] as? [String: String])?["mode"], "project")
        XCTAssertEqual((atoms["sidebar-collapsed-sections-v1"] as? [String: Bool])?["threads"], false)
    }

    func testSelfHealsMissingProjectsFromPreviousSQLiteWithoutCreatingLiveSQLite() throws {
        let authA = try self.makeAuthJSON(userID: "user-a", accountID: "acct-a")
        let ownerA = try XCTUnwrap(CodexDesktopOwnerHash.compute(fromAuthJSONData: authA))

        try self.writeJSON(
            [
                "local-projects": [["id": "proj-1", "name": "Existing"]],
                "project-order": ["proj-1"],
                "pinned-project-ids": ["proj-1"],
                "thread-project-assignments": ["thr-1": "proj-1"],
                "electron-owner-value:electron-saved-workspace-roots:\(ownerA)": ["/repo/one"],
            ],
            to: CodexPaths.desktopGlobalStateJSONURL
        )

        try self.writeSettingsSQLite(
            at: CodexPaths.desktopGlobalStateSQLitePreviousURL,
            rows: [
                ("global", "local-projects", #"[{"id":"proj-1","name":"OldName"},{"id":"proj-2","name":"Recovered"}]"#),
                ("global", "project-order", #"["proj-2","proj-1"]"#),
                ("global", "pinned-project-ids", #"["proj-2"]"#),
                ("global", "thread-project-assignments", #"{"thr-1":"other","thr-2":"proj-2"}"#),
                ("global", "electron-owner-value:electron-saved-workspace-roots:\(ownerA)", #"["/repo/two","/repo/one"]"#),
                ("electron-owner-atoms:\(ownerA)", "flat-project-sidebar-preferences-v1", #"{"mode":"project"}"#),
            ]
        )

        try self.makeService().syncProjectsForAccountSwitch(previousAuthData: nil, newAuthData: authA)

        XCTAssertFalse(FileManager.default.fileExists(atPath: CodexPaths.desktopGlobalStateSQLiteURL.path))
        let updated = try self.readJSON(at: CodexPaths.desktopGlobalStateJSONURL)
        let projects = try XCTUnwrap(updated["local-projects"] as? [[String: Any]])
        XCTAssertEqual(projects.compactMap { $0["id"] as? String }, ["proj-1", "proj-2"])
        XCTAssertEqual(projects.first?["name"] as? String, "Existing")
        XCTAssertEqual(updated["project-order"] as? [String], ["proj-1", "proj-2"])
        XCTAssertEqual(updated["pinned-project-ids"] as? [String], ["proj-1", "proj-2"])
        XCTAssertEqual(
            updated["thread-project-assignments"] as? [String: String],
            ["thr-1": "proj-1", "thr-2": "proj-2"]
        )
        XCTAssertEqual(
            updated["electron-owner-value:electron-saved-workspace-roots:\(ownerA)"] as? [String],
            ["/repo/one", "/repo/two"]
        )
        let atoms = try XCTUnwrap(updated["electron-owner-atoms:\(ownerA)"] as? [String: Any])
        XCTAssertEqual((atoms["flat-project-sidebar-preferences-v1"] as? [String: String])?["mode"], "project")
    }

    func testInheritsWorkspaceAndSidebarVisibilityAcrossOwnersWithoutCopyingSensitiveAtoms() throws {
        let authA = try self.makeAuthJSON(userID: "user-a", accountID: "acct-a")
        let authB = try self.makeAuthJSON(userID: "user-b", accountID: "acct-b")
        let ownerA = try XCTUnwrap(CodexDesktopOwnerHash.compute(fromAuthJSONData: authA))
        let ownerB = try XCTUnwrap(CodexDesktopOwnerHash.compute(fromAuthJSONData: authB))

        try self.writeJSON(
            [
                "electron-owner-value:electron-saved-workspace-roots:\(ownerA)": ["/repo/a1", "/repo/shared"],
                "electron-owner-value:active-workspace-roots:\(ownerA)": ["/repo/a1"],
                "electron-owner-value:electron-workspace-root-labels:\(ownerA)": ["/repo/a1": "A1", "/repo/shared": "SrcShared"],
                "electron-owner-value:project-writable-roots:\(ownerA)": ["proj-a": ["/repo/a1"]],
                "electron-owner-value:thread-workspace-root-hints:\(ownerA)": ["thr-a": "/repo/a1"],
                "electron-owner-value:thread-writable-roots:\(ownerA)": ["thr-a": ["/repo/a1"]],
                "electron-owner-value:thread-projectless-output-directories:\(ownerA)": ["thr-p": "/tmp/out"],
                "electron-owner-value:selected-project:\(ownerA)": "proj-a",
                "electron-owner-atoms:\(ownerA)": [
                    "flat-project-sidebar-preferences-v1": ["mode": "project"],
                    "sidebar-organize-mode-v1": "project",
                    "sidebar-collapsed-sections-v1": ["threads": false],
                    "prompt-history": ["sensitive prompt"],
                    "composer-drafts": ["thr-a": "secret draft"],
                ],
                "electron-owner-value:electron-saved-workspace-roots:\(ownerB)": ["/repo/shared", "/repo/b1"],
                "electron-owner-value:active-workspace-roots:\(ownerB)": [],
                "electron-owner-value:electron-workspace-root-labels:\(ownerB)": ["/repo/shared": "KeepTarget"],
                "electron-owner-atoms:\(ownerB)": [
                    "sidebar-organize-mode-v1": "byProject",
                ],
            ],
            to: CodexPaths.desktopGlobalStateJSONURL
        )

        try self.writeSettingsSQLite(
            at: CodexPaths.desktopGlobalStateSQLiteURL,
            rows: [
                ("global", "electron-owner-value:electron-saved-workspace-roots:\(ownerA)", #"["/repo/a1","/repo/shared"]"#),
                ("global", "electron-owner-value:electron-saved-workspace-roots:\(ownerB)", #"["/repo/shared","/repo/b1"]"#),
                ("global", "electron-owner-value:active-workspace-roots:\(ownerB)", #"[]"#),
                ("global", "electron-owner-value:electron-workspace-root-labels:\(ownerB)", #"{"/repo/shared":"KeepTarget"}"#),
                ("electron-owner-atoms:\(ownerB)", "sidebar-organize-mode-v1", #""byProject""#),
            ]
        )

        try self.makeService().syncProjectsForAccountSwitch(previousAuthData: authA, newAuthData: authB)

        let updated = try self.readJSON(at: CodexPaths.desktopGlobalStateJSONURL)
        XCTAssertEqual(
            updated["electron-owner-value:electron-saved-workspace-roots:\(ownerB)"] as? [String],
            ["/repo/shared", "/repo/b1", "/repo/a1"]
        )
        XCTAssertEqual(
            updated["electron-owner-value:active-workspace-roots:\(ownerB)"] as? [String],
            ["/repo/a1"]
        )
        XCTAssertEqual(
            updated["electron-owner-value:electron-workspace-root-labels:\(ownerB)"] as? [String: String],
            ["/repo/shared": "KeepTarget", "/repo/a1": "A1"]
        )
        XCTAssertEqual(
            updated["electron-owner-value:selected-project:\(ownerB)"] as? String,
            "proj-a"
        )
        XCTAssertEqual(
            (updated["electron-owner-value:thread-workspace-root-hints:\(ownerB)"] as? [String: String])?["thr-a"],
            "/repo/a1"
        )

        let targetAtoms = try XCTUnwrap(updated["electron-owner-atoms:\(ownerB)"] as? [String: Any])
        XCTAssertEqual(targetAtoms["sidebar-organize-mode-v1"] as? String, "byProject")
        XCTAssertEqual((targetAtoms["flat-project-sidebar-preferences-v1"] as? [String: String])?["mode"], "project")
        XCTAssertEqual((targetAtoms["sidebar-collapsed-sections-v1"] as? [String: Bool])?["threads"], false)
        XCTAssertNil(targetAtoms["prompt-history"])
        XCTAssertNil(targetAtoms["composer-drafts"])

        let sqliteRows = try self.readAllSettingsSQLite(at: CodexPaths.desktopGlobalStateSQLiteURL)
        // 验证来源 owner 行未被改动，仅写入目标 owner 行。
        XCTAssertEqual(
            sqliteRows["global\u{0}electron-owner-value:electron-saved-workspace-roots:\(ownerA)"],
            #"["/repo/a1","/repo/shared"]"#
        )
        XCTAssertEqual(
            sqliteRows["global\u{0}electron-owner-value:selected-project:\(ownerB)"],
            #""proj-a""#
        )
        XCTAssertEqual(
            sqliteRows["electron-owner-atoms:\(ownerB)\u{0}flat-project-sidebar-preferences-v1"],
            #"{"mode":"project"}"#
        )
        XCTAssertNil(sqliteRows["electron-owner-atoms:\(ownerB)\u{0}prompt-history"])
    }

    func testSourceOwnerPriorityFallsBackToRendererOwnerThenLargestWorkspaceRootsOwner() throws {
        let authTarget = try self.makeAuthJSON(userID: "user-target", accountID: "acct-target")
        let targetOwner = try XCTUnwrap(CodexDesktopOwnerHash.compute(fromAuthJSONData: authTarget))
        let rendererOwner = "renderer-owner-hash"
        let largestOwner = "largest-owner-hash"

        try self.writeJSON(
            [
                "electron-renderer-content-owner": rendererOwner,
                "electron-owner-value:electron-saved-workspace-roots:\(rendererOwner)": ["/repo/from-renderer"],
                "electron-owner-value:electron-saved-workspace-roots:\(largestOwner)": ["/repo/one", "/repo/two"],
            ],
            to: CodexPaths.desktopGlobalStateJSONURL
        )

        try self.makeService().syncProjectsForAccountSwitch(previousAuthData: nil, newAuthData: authTarget)

        var updated = try self.readJSON(at: CodexPaths.desktopGlobalStateJSONURL)
        XCTAssertEqual(
            updated["electron-owner-value:electron-saved-workspace-roots:\(targetOwner)"] as? [String],
            ["/repo/from-renderer"]
        )

        // 移除 rendererOwner 的工作区键后，应回退到元素最多的 largestOwner。
        try self.writeJSON(
            [
                "electron-renderer-content-owner": rendererOwner,
                "electron-owner-value:electron-saved-workspace-roots:small-owner": ["/repo/small"],
                "electron-owner-value:electron-saved-workspace-roots:\(largestOwner)": ["/repo/one", "/repo/two"],
            ],
            to: CodexPaths.desktopGlobalStateJSONURL
        )
        try self.makeService().syncProjectsForAccountSwitch(previousAuthData: nil, newAuthData: authTarget)
        updated = try self.readJSON(at: CodexPaths.desktopGlobalStateJSONURL)
        XCTAssertEqual(
            updated["electron-owner-value:electron-saved-workspace-roots:\(targetOwner)"] as? [String],
            ["/repo/one", "/repo/two"]
        )
    }

    // MARK: - 辅助方法

    private func makeService() -> CodexDesktopStateContinuityService {
        CodexDesktopStateContinuityService(
            globalStateJSONURL: { CodexPaths.desktopGlobalStateJSONURL },
            globalStateJSONBackupURL: { CodexPaths.desktopGlobalStateJSONBackupURL },
            globalStateSQLiteURL: { CodexPaths.desktopGlobalStateSQLiteURL },
            globalStateSQLitePreviousURL: { CodexPaths.desktopGlobalStateSQLitePreviousURL }
        )
    }

    private func makeAuthJSON(userID: String, accountID: String) throws -> Data {
        let jwt = try self.makeJWT(payload: [
            "https://api.openai.com/auth": [
                "chatgpt_user_id": userID,
            ],
        ])
        return try self.makeAuthJSON(idToken: jwt, accountID: accountID)
    }

    private func makeAuthJSON(idToken: String, accountID: String) throws -> Data {
        let obj: [String: Any] = [
            "auth_mode": "chatgpt",
            "tokens": [
                "id_token": idToken,
                "account_id": accountID,
            ],
        ]
        return try JSONSerialization.data(withJSONObject: obj, options: [])
    }

    private func expectedOwnerHash(userID: String, accountID: String) -> String {
        let json = try! JSONSerialization.data(withJSONObject: [userID, accountID], options: [.withoutEscapingSlashes])
        return SHA256.hash(data: json).map { String(format: "%02x", $0) }.joined()
    }

    private func writeJSON(_ object: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        try CodexPaths.writeSecureFile(data, to: url)
    }

    private func readJSON(at url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data, options: []) as? [String: Any])
    }

    private func writeSettingsSQLite(at url: URL, rows: [(String, String, String)]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }

        let createSQL = """
        CREATE TABLE settings (
            scope TEXT NOT NULL,
            key TEXT NOT NULL,
            value TEXT NOT NULL,
            PRIMARY KEY (scope, key)
        ) WITHOUT ROWID;
        """
        XCTAssertEqual(sqlite3_exec(db, createSQL, nil, nil, nil), SQLITE_OK)

        let insertSQL = "INSERT INTO settings (scope, key, value) VALUES (?, ?, ?);"
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, insertSQL, -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (scope, key, value) in rows {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, scope, -1, transient)
            sqlite3_bind_text(stmt, 2, key, -1, transient)
            sqlite3_bind_text(stmt, 3, value, -1, transient)
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
        }
    }

    private func readAllSettingsSQLite(at url: URL) throws -> [String: String] {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }

        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT scope, key, value FROM settings;", -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }

        var result: [String: String] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let scope = String(cString: sqlite3_column_text(stmt, 0))
            let key = String(cString: sqlite3_column_text(stmt, 1))
            let value = String(cString: sqlite3_column_text(stmt, 2))
            result["\(scope)\u{0}\(key)"] = value
        }
        return result
    }
}
