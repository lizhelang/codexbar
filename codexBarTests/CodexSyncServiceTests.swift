import Foundation
import XCTest

final class CodexSyncServiceTests: CodexBarTestCase {
    func testSynchronizeRestoresPreviousFilesWhenConfigWriteFails() throws {
        try CodexPaths.ensureDirectories()

        let originalAuth = Data(#"{"auth_mode":"chatgpt","tokens":{"account_id":"old"}}"#.utf8)
        let originalToml = Data("model = \"gpt-5.5-mini\"\n".utf8)
        try CodexPaths.writeSecureFile(originalAuth, to: CodexPaths.authURL)
        try CodexPaths.writeSecureFile(originalToml, to: CodexPaths.configTomlURL)

        let account = CodexBarProviderAccount(
            id: "acct_new",
            kind: .oauthTokens,
            label: "new@example.com",
            email: "new@example.com",
            openAIAccountId: "acct_new",
            accessToken: "access-new",
            refreshToken: "refresh-new",
            idToken: "id-new"
        )
        let provider = CodexBarProvider(
            id: "openai-oauth",
            kind: .openAIOAuth,
            label: "OpenAI",
            activeAccountId: account.id,
            accounts: [account]
        )
        let config = CodexBarConfig(
            active: CodexBarActiveSelection(providerId: provider.id, accountId: account.id),
            providers: [provider]
        )

        var configWriteAttempts = 0
        let service = CodexSyncService(
            writeSecureFile: { data, url in
                if url == CodexPaths.configTomlURL {
                    configWriteAttempts += 1
                    if configWriteAttempts == 1 {
                        throw SyncFailure.configWriteFailed
                    }
                }
                try CodexPaths.writeSecureFile(data, to: url)
            }
        )

        XCTAssertThrowsError(try service.synchronize(config: config)) { error in
            XCTAssertEqual(error as? SyncFailure, .configWriteFailed)
        }

        XCTAssertEqual(try Data(contentsOf: CodexPaths.authURL), originalAuth)
        XCTAssertEqual(try Data(contentsOf: CodexPaths.configTomlURL), originalToml)
    }

    func testSynchronizePreservesChatGPTAuthAndWritesConfiguredServiceTierWhenAggregateModeIsEnabled() throws {
        try CodexPaths.ensureDirectories()
        try CodexPaths.writeSecureFile(
            Data(
                """
                model_context_window = 999999
                service_tier = "fast"
                preferred_auth_method = "chatgpt"
                model = "gpt-5.5-mini"
                """.utf8
            ),
            to: CodexPaths.configTomlURL
        )

        let account = CodexBarProviderAccount(
            id: "acct_pool",
            kind: .oauthTokens,
            label: "pool@example.com",
            email: "pool@example.com",
            openAIAccountId: "acct_pool",
            accessToken: "access-pool",
            refreshToken: "refresh-pool",
            idToken: "id-pool"
        )
        let provider = CodexBarProvider(
            id: "openai-oauth",
            kind: .openAIOAuth,
            label: "OpenAI",
            activeAccountId: account.id,
            accounts: [account]
        )
        let config = CodexBarConfig(
            global: CodexBarGlobalSettings(
                defaultModel: "gpt-5.6-sol",
                reviewModel: "gpt-5.6-sol",
                reasoningEffort: "ultra",
                serviceTier: "fast",
                modelContextWindows: ["gpt-5.6-sol": 512_000]
            ),
            active: CodexBarActiveSelection(providerId: provider.id, accountId: account.id),
            openAI: CodexBarOpenAISettings(accountUsageMode: .aggregateGateway),
            providers: [provider]
        )

        try CodexSyncService().synchronize(config: config)

        let authText = try String(contentsOf: CodexPaths.authURL, encoding: .utf8)
        let tomlText = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)

        XCTAssertTrue(authText.contains(#""auth_mode" : "chatgpt""#))
        XCTAssertTrue(authText.contains("access-pool"))
        XCTAssertFalse(authText.contains("codexbar-local-gateway"))
        XCTAssertTrue(tomlText.contains(#"openai_base_url = "http://127.0.0.1:1456/v1""#))
        XCTAssertTrue(tomlText.contains(#"service_tier = "fast""#))
        XCTAssertTrue(tomlText.contains(#"model_reasoning_effort = "ultra""#))
        XCTAssertTrue(tomlText.contains(#"model_context_window = 512000"#))
        XCTAssertFalse(tomlText.contains("999999"))
        XCTAssertFalse(tomlText.contains("preferred_auth_method"))
    }

    func testSynchronizeRemovesLegacyFlexServiceTierForStandardRouting() throws {
        try CodexPaths.ensureDirectories()
        try CodexPaths.writeSecureFile(
            Data(
                """
                service_tier = "flex"
                model = "gpt-5.5-mini"
                """.utf8
            ),
            to: CodexPaths.configTomlURL
        )

        let account = CodexBarProviderAccount(
            id: "acct_standard",
            kind: .oauthTokens,
            label: "standard@example.com",
            email: "standard@example.com",
            openAIAccountId: "acct_standard",
            accessToken: "access-standard",
            refreshToken: "refresh-standard",
            idToken: "id-standard"
        )
        let provider = CodexBarProvider(
            id: "openai-oauth",
            kind: .openAIOAuth,
            label: "OpenAI",
            activeAccountId: account.id,
            accounts: [account]
        )
        let config = CodexBarConfig(
            global: CodexBarGlobalSettings(
                defaultModel: "gpt-5.6-sol",
                reviewModel: "gpt-5.6-sol",
                reasoningEffort: "medium",
                serviceTier: "standard"
            ),
            active: CodexBarActiveSelection(providerId: provider.id, accountId: account.id),
            providers: [provider]
        )

        try CodexSyncService().synchronize(config: config)

        let tomlText = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)

        XCTAssertFalse(tomlText.contains("service_tier"), tomlText)
        XCTAssertFalse(tomlText.contains("flex"), tomlText)
        XCTAssertTrue(tomlText.contains(#"model = "gpt-5.6-sol""#))
    }

    func testSynchronizeDropsServiceTierTheCodexCatalogNoLongerOffersForCurrentModel() throws {
        try CodexPaths.ensureDirectories()
        try CodexPaths.writeSecureFile(Data(#"service_tier = "fast""#.utf8), to: CodexPaths.configTomlURL)
        try CodexServiceTierCatalogTests.writeFixture(models: [
            CodexServiceTierCatalogTests.model("gpt-5.6-sol", tiers: []),
            CodexServiceTierCatalogTests.model("gpt-6-astra", tiers: [("priority", "Fast"), ("ultrafast", "Ultrafast")]),
        ])

        let config = Self.oauthConfig(model: "gpt-5.6-sol", serviceTier: "fast")
        try CodexSyncService().synchronize(config: config)

        let tomlText = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)
        XCTAssertFalse(tomlText.contains("service_tier"), tomlText)
    }

    func testSynchronizeWritesCatalogAdvertisedTierEvenWhenNotBuiltIn() throws {
        try CodexPaths.ensureDirectories()
        try CodexServiceTierCatalogTests.writeFixture(models: [
            CodexServiceTierCatalogTests.model("gpt-6-astra", tiers: [("priority", "Fast"), ("ultrafast", "Ultrafast")]),
        ])

        let config = Self.oauthConfig(model: "gpt-6-astra", serviceTier: "ultrafast")
        try CodexSyncService().synchronize(config: config)

        let tomlText = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)
        XCTAssertTrue(tomlText.contains(#"service_tier = "ultrafast""#), tomlText)
    }

    func testSynchronizeWritesDefaultSentinelWhenCatalogDeclaresDefaultTier() throws {
        try CodexPaths.ensureDirectories()
        try CodexServiceTierCatalogTests.writeFixture(models: [
            CodexServiceTierCatalogTests.model("gpt-6-astra", tiers: [("priority", "Fast")], defaultTier: "priority"),
        ])

        let config = Self.oauthConfig(model: "gpt-6-astra", serviceTier: "standard")
        try CodexSyncService().synchronize(config: config)

        let tomlText = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)
        XCTAssertTrue(tomlText.contains(#"service_tier = "default""#), tomlText)
    }

    private static func oauthConfig(model: String, serviceTier: String) -> CodexBarConfig {
        let account = CodexBarProviderAccount(
            id: "acct_tier",
            kind: .oauthTokens,
            label: "tier@example.com",
            email: "tier@example.com",
            openAIAccountId: "acct_tier",
            accessToken: "access-tier",
            refreshToken: "refresh-tier",
            idToken: "id-tier"
        )
        let provider = CodexBarProvider(
            id: "openai-oauth",
            kind: .openAIOAuth,
            label: "OpenAI",
            activeAccountId: account.id,
            accounts: [account]
        )
        return CodexBarConfig(
            global: CodexBarGlobalSettings(
                defaultModel: model,
                reviewModel: model,
                reasoningEffort: "medium",
                serviceTier: serviceTier
            ),
            active: CodexBarActiveSelection(providerId: provider.id, accountId: account.id),
            providers: [provider]
        )
    }

    func testSynchronizeRemovesStaleGPT56ContextWindowWithoutOverride() throws {
        try CodexPaths.ensureDirectories()
        try CodexPaths.writeSecureFile(
            Data(
                """
                model_context_window = 999999
                model = "gpt-5.5"
                """.utf8
            ),
            to: CodexPaths.configTomlURL
        )

        let account = CodexBarProviderAccount(
            id: "acct_gpt56_context",
            kind: .oauthTokens,
            label: "gpt56-context@example.com",
            email: "gpt56-context@example.com",
            openAIAccountId: "acct_gpt56_context",
            accessToken: "access-gpt56-context",
            refreshToken: "refresh-gpt56-context",
            idToken: "id-gpt56-context"
        )
        let provider = CodexBarProvider(
            id: "openai-oauth",
            kind: .openAIOAuth,
            label: "OpenAI",
            activeAccountId: account.id,
            accounts: [account]
        )
        let config = CodexBarConfig(
            global: CodexBarGlobalSettings(
                defaultModel: "gpt-5.6-luna",
                reviewModel: "gpt-5.6-luna"
            ),
            active: CodexBarActiveSelection(providerId: provider.id, accountId: account.id),
            providers: [provider]
        )

        try CodexSyncService().synchronize(config: config)

        let tomlText = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)
        XCTAssertTrue(tomlText.contains(#"model = "gpt-5.6-luna""#))
        XCTAssertFalse(tomlText.contains("model_context_window"))
        XCTAssertFalse(tomlText.contains("999999"))
    }

    func testSynchronizeRemovesContextWindowWhenCurrentModelHasNoOverride() throws {
        try CodexPaths.ensureDirectories()
        try CodexPaths.writeSecureFile(
            Data(
                """
                model_context_window = 999999
                model = "gpt-5.4"
                """.utf8
            ),
            to: CodexPaths.configTomlURL
        )

        let account = CodexBarProviderAccount(
            id: "acct_no_context_override",
            kind: .oauthTokens,
            label: "no-context@example.com",
            email: "no-context@example.com",
            openAIAccountId: "acct_no_context_override",
            accessToken: "access-no-context",
            refreshToken: "refresh-no-context",
            idToken: "id-no-context"
        )
        let provider = CodexBarProvider(
            id: "openai-oauth",
            kind: .openAIOAuth,
            label: "OpenAI",
            activeAccountId: account.id,
            accounts: [account]
        )
        let config = CodexBarConfig(
            global: CodexBarGlobalSettings(
                defaultModel: "gpt-5.5",
                reviewModel: "gpt-5.5",
                modelContextWindows: ["gpt-5.4": 1_000_000]
            ),
            active: CodexBarActiveSelection(providerId: provider.id, accountId: account.id),
            providers: [provider]
        )

        try CodexSyncService().synchronize(config: config)

        let tomlText = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)
        XCTAssertFalse(tomlText.contains("model_context_window"))
        XCTAssertTrue(tomlText.contains(#"model = "gpt-5.5""#))
    }

    func testSynchronizeWritesOAuthLifecycleMetadataToAuthJSON() throws {
        let tokenLastRefreshAt = Date(timeIntervalSince1970: 1_790_000_000)
        let account = CodexBarProviderAccount(
            id: "acct_sync_metadata",
            kind: .oauthTokens,
            label: "sync@example.com",
            email: "sync@example.com",
            openAIAccountId: "acct_sync_metadata",
            accessToken: "access-sync",
            refreshToken: "refresh-sync",
            idToken: "id-sync",
            expiresAt: Date(timeIntervalSince1970: 1_790_003_600),
            oauthClientID: "app_sync_client",
            tokenLastRefreshAt: tokenLastRefreshAt,
            lastRefresh: tokenLastRefreshAt
        )
        let provider = CodexBarProvider(
            id: "openai-oauth",
            kind: .openAIOAuth,
            label: "OpenAI",
            activeAccountId: account.id,
            accounts: [account]
        )
        let config = CodexBarConfig(
            active: CodexBarActiveSelection(providerId: provider.id, accountId: account.id),
            providers: [provider]
        )

        try CodexSyncService().synchronize(config: config)

        let authObject = try self.readAuthJSON()
        let tokens = try XCTUnwrap(authObject["tokens"] as? [String: Any])
        let formatter = ISO8601DateFormatter()

        XCTAssertEqual(authObject["client_id"] as? String, "app_sync_client")
        XCTAssertEqual(authObject["last_refresh"] as? String, formatter.string(from: tokenLastRefreshAt))
        XCTAssertEqual(tokens["access_token"] as? String, "access-sync")
        XCTAssertEqual(tokens["refresh_token"] as? String, "refresh-sync")
        XCTAssertEqual(tokens["account_id"] as? String, "acct_sync_metadata")
    }

    func testSynchronizeWritesOpenRouterGatewayConfigAndProviderModel() throws {
        let account = CodexBarProviderAccount(
            id: "acct_openrouter",
            kind: .apiKey,
            label: "OpenRouter Primary",
            apiKey: "sk-or-v1-primary"
        )
        let provider = CodexBarProvider(
            id: "openrouter",
            kind: .openRouter,
            label: "OpenRouter",
            enabled: true,
            selectedModelID: "anthropic/claude-3.7-sonnet",
            activeAccountId: account.id,
            accounts: [account]
        )
        let config = CodexBarConfig(
            global: CodexBarGlobalSettings(
                defaultModel: "gpt-5.5",
                reviewModel: "gpt-5.5",
                reasoningEffort: "high"
            ),
            active: CodexBarActiveSelection(providerId: provider.id, accountId: account.id),
            providers: [provider]
        )

        try CodexSyncService().synchronize(config: config)

        let tomlText = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)

        XCTAssertFalse(FileManager.default.fileExists(atPath: CodexPaths.authURL.path))
        XCTAssertTrue(tomlText.contains(#"model_provider = "codexbar.openrouter""#))
        XCTAssertTrue(tomlText.contains(#"base_url = "http://127.0.0.1:1457/v1""#))
        XCTAssertTrue(tomlText.contains(#"model = "anthropic/claude-3.7-sonnet""#))
        XCTAssertTrue(tomlText.contains(#"review_model = "anthropic/claude-3.7-sonnet""#))
    }

    func testSynchronizeRoutesChatWireProviderThroughLocalGateway() throws {
        let account = CodexBarProviderAccount(
            id: "acct_chat",
            kind: .apiKey,
            label: "DeepSeek Primary",
            apiKey: "sk-deepseek"
        )
        let provider = CodexBarProvider(
            id: "deepseek",
            kind: .openAICompatible,
            label: "DeepSeek",
            enabled: true,
            baseURL: "https://api.deepseek.com/v1",
            wireAPI: .chat,
            presetID: "deepseek",
            defaultModel: "deepseek-chat",
            selectedModelID: "deepseek-chat",
            activeAccountId: account.id,
            accounts: [account]
        )
        let config = CodexBarConfig(
            active: CodexBarActiveSelection(providerId: provider.id, accountId: account.id),
            providers: [provider]
        )

        try CodexSyncService().synchronize(config: config)

        let tomlText = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)
        XCTAssertTrue(tomlText.contains(#"model_provider = "codexbar.deepseek""#))
        XCTAssertTrue(tomlText.contains(#"base_url = "http://127.0.0.1:1458/v1""#))
        XCTAssertFalse(tomlText.contains("openai_base_url"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: CodexPaths.authURL.path))
        XCTAssertFalse(tomlText.contains("api.deepseek.com"))
        XCTAssertTrue(tomlText.contains(#"model = "deepseek-chat""#))
    }

    func testSynchronizeRoutesResponsesWireCompatibleProviderDirectly() throws {
        let account = CodexBarProviderAccount(
            id: "acct_direct",
            kind: .apiKey,
            label: "Direct",
            apiKey: "sk-direct"
        )
        let provider = CodexBarProvider(
            id: "direct",
            kind: .openAICompatible,
            label: "Direct",
            enabled: true,
            baseURL: "https://api.direct.invalid/v1",
            wireAPI: .responses,
            defaultModel: "gpt-5",
            activeAccountId: account.id,
            accounts: [account]
        )
        let config = CodexBarConfig(
            active: CodexBarActiveSelection(providerId: provider.id, accountId: account.id),
            providers: [provider]
        )

        try CodexSyncService().synchronize(config: config)

        let tomlText = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)
        XCTAssertTrue(tomlText.contains(#"model_provider = "codexbar.direct""#))
        XCTAssertTrue(tomlText.contains(#"[model_providers."codexbar.direct"]"#))
        XCTAssertTrue(tomlText.contains(#"base_url = "https://api.direct.invalid/v1""#))
        XCTAssertFalse(tomlText.contains("openai_base_url"))
        XCTAssertFalse(tomlText.contains("127.0.0.1"))
    }

    func testRouteResolverSwitchModeUsesFixedOAuthIdentityAndRequestTarget() throws {
        let activeAccount = CodexBarProviderAccount(
            id: "acct_active",
            kind: .oauthTokens,
            label: "active@example.com",
            email: "active@example.com",
            openAIAccountId: "acct_active",
            accessToken: "access-active",
            refreshToken: "refresh-active",
            idToken: "id-active"
        )
        let oauthProvider = CodexBarProvider(
            id: "openai-oauth",
            kind: .openAIOAuth,
            label: "OpenAI",
            activeAccountId: activeAccount.id,
            accounts: [activeAccount]
        )
        let compatibleAccount = CodexBarProviderAccount(
            id: "acct_relay",
            kind: .apiKey,
            label: "Relay",
            apiKey: "sk-relay"
        )
        let compatibleProvider = CodexBarProvider(
            id: "relay-provider",
            kind: .openAICompatible,
            label: "Relay",
            activeAccountId: compatibleAccount.id,
            accounts: [compatibleAccount]
        )
        let config = CodexBarConfig(
            active: CodexBarActiveSelection(providerId: oauthProvider.id, accountId: activeAccount.id),
            openAI: CodexBarOpenAISettings(
                accountUsageMode: .switchAccount,
                remoteConnectionAccountID: activeAccount.id,
                hybridTargetSelection: CodexBarHybridTargetSelection(
                    providerId: compatibleProvider.id,
                    accountId: compatibleAccount.id
                )
            ),
            providers: [oauthProvider, compatibleProvider]
        )

        let route = try CodexRouteResolver.resolve(config: config)

        XCTAssertEqual(route.mode, .switchAccount)
        XCTAssertEqual(route.authAccount.id, activeAccount.id)
        XCTAssertEqual(route.targetAccount.id, compatibleAccount.id)
        XCTAssertEqual(route.targetProvider.id, compatibleProvider.id)
        XCTAssertTrue(route.requiresOpenAIAuth)
    }

    func testSynchronizeUsesRemoteConnectionAccountForCustomProvider() throws {
        let remoteAccount = CodexBarProviderAccount(
            id: "acct_remote",
            kind: .oauthTokens,
            label: "remote@example.com",
            email: "remote@example.com",
            openAIAccountId: "remote_openai_account",
            accessToken: "access-remote",
            refreshToken: "refresh-remote",
            idToken: "id-remote"
        )
        let oauthProvider = CodexBarProvider(
            id: "openai-oauth",
            kind: .openAIOAuth,
            label: "OpenAI",
            activeAccountId: remoteAccount.id,
            accounts: [remoteAccount]
        )
        let compatibleAccount = CodexBarProviderAccount(
            id: "acct_relay",
            kind: .apiKey,
            label: "Relay",
            apiKey: "sk-relay-secret"
        )
        let compatibleProvider = CodexBarProvider(
            id: "relay-provider",
            kind: .openAICompatible,
            label: "Relay",
            baseURL: "https://relay.example.com/v1/",
            activeAccountId: compatibleAccount.id,
            accounts: [compatibleAccount]
        )
        let config = CodexBarConfig(
            active: CodexBarActiveSelection(providerId: compatibleProvider.id, accountId: compatibleAccount.id),
            openAI: CodexBarOpenAISettings(
                accountUsageMode: .switchAccount,
                remoteConnectionAccountID: remoteAccount.id,
                hybridTargetSelection: CodexBarHybridTargetSelection(
                    providerId: compatibleProvider.id,
                    accountId: compatibleAccount.id
                )
            ),
            providers: [oauthProvider, compatibleProvider]
        )

        try CodexSyncService().synchronize(config: config)

        let authObject = try self.readAuthJSON()
        let tokens = try XCTUnwrap(authObject["tokens"] as? [String: Any])
        let tomlText = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)

        XCTAssertEqual(authObject["auth_mode"] as? String, "chatgpt")
        XCTAssertTrue(authObject["OPENAI_API_KEY"] is NSNull)
        XCTAssertEqual(tokens["access_token"] as? String, "access-remote")
        XCTAssertEqual(tokens["account_id"] as? String, "remote_openai_account")
        XCTAssertTrue(tomlText.contains(#"model_provider = "codexbar.relay-provider""#))
        XCTAssertTrue(tomlText.contains(#"[model_providers."codexbar.relay-provider"]"#))
        XCTAssertTrue(tomlText.contains(#"wire_api = "responses""#))
        XCTAssertTrue(tomlText.contains("requires_openai_auth = true"))
        XCTAssertTrue(tomlText.contains(#"base_url = "https://relay.example.com/v1""#))
        XCTAssertTrue(tomlText.contains(#"experimental_bearer_token = "sk-relay-secret""#))
        XCTAssertFalse(tomlText.contains("openai_base_url ="))
    }

    func testSynchronizeUsesRemoteOnlyRemoteConnectionAccountForCustomProvider() throws {
        let remoteAccount = CodexBarProviderAccount(
            id: "remote_only_local",
            kind: .oauthTokens,
            label: "remote@example.com",
            email: "remote@example.com",
            openAIAccountId: "remote_openai_account",
            accessToken: "access-remote-only",
            refreshToken: "refresh-remote-only",
            idToken: "id-remote-only",
            oauthClientID: "client-remote-only"
        )
        let compatibleAccount = CodexBarProviderAccount(
            id: "acct_relay",
            kind: .apiKey,
            label: "Relay",
            apiKey: "sk-relay-secret"
        )
        let compatibleProvider = CodexBarProvider(
            id: "relay-provider",
            kind: .openAICompatible,
            label: "Relay",
            baseURL: "https://relay.example.com/v1/",
            activeAccountId: compatibleAccount.id,
            accounts: [compatibleAccount]
        )
        let config = CodexBarConfig(
            active: CodexBarActiveSelection(providerId: compatibleProvider.id, accountId: compatibleAccount.id),
            openAI: CodexBarOpenAISettings(
                accountUsageMode: .switchAccount,
                remoteConnectionAccountID: remoteAccount.id,
                remoteConnectionAccounts: [remoteAccount],
                hybridTargetSelection: CodexBarHybridTargetSelection(
                    providerId: compatibleProvider.id,
                    accountId: compatibleAccount.id
                )
            ),
            providers: [compatibleProvider]
        )

        XCTAssertEqual(config.remoteConnectionAccount()?.id, "remote_only_local")

        try CodexSyncService().synchronize(config: config)

        let authObject = try self.readAuthJSON()
        let tokens = try XCTUnwrap(authObject["tokens"] as? [String: Any])
        let tomlText = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)

        XCTAssertEqual(authObject["auth_mode"] as? String, "chatgpt")
        XCTAssertTrue(authObject["OPENAI_API_KEY"] is NSNull)
        XCTAssertEqual(authObject["client_id"] as? String, "client-remote-only")
        XCTAssertEqual(tokens["access_token"] as? String, "access-remote-only")
        XCTAssertEqual(tokens["refresh_token"] as? String, "refresh-remote-only")
        XCTAssertEqual(tokens["id_token"] as? String, "id-remote-only")
        XCTAssertEqual(tokens["account_id"] as? String, "remote_openai_account")
        XCTAssertTrue(tomlText.contains(#"model_provider = "codexbar.relay-provider""#))
        XCTAssertTrue(tomlText.contains("requires_openai_auth = true"))
        XCTAssertTrue(tomlText.contains(#"base_url = "https://relay.example.com/v1""#))
    }

    func testSynchronizeUsesFixedOAuthIdentityAndOpenAIGatewayForOpenAITarget() throws {
        let loginAccount = CodexBarProviderAccount(
            id: "acct_login",
            kind: .oauthTokens,
            label: "login@example.com",
            email: "login@example.com",
            openAIAccountId: "remote_login_account",
            accessToken: "access-login",
            refreshToken: "refresh-login",
            idToken: "id-login"
        )
        let quotaAccount = CodexBarProviderAccount(
            id: "acct_quota",
            kind: .oauthTokens,
            label: "quota@example.com",
            email: "quota@example.com",
            openAIAccountId: "remote_quota_account",
            accessToken: "access-quota",
            refreshToken: "refresh-quota",
            idToken: "id-quota"
        )
        let oauthProvider = CodexBarProvider(
            id: "openai-oauth",
            kind: .openAIOAuth,
            label: "OpenAI",
            activeAccountId: quotaAccount.id,
            accounts: [loginAccount, quotaAccount]
        )
        let config = CodexBarConfig(
            active: CodexBarActiveSelection(providerId: oauthProvider.id, accountId: quotaAccount.id),
            openAI: CodexBarOpenAISettings(
                accountUsageMode: .switchAccount,
                remoteConnectionAccountID: loginAccount.id
            ),
            providers: [oauthProvider]
        )

        try CodexSyncService().synchronize(config: config)

        let authObject = try self.readAuthJSON()
        let tokens = try XCTUnwrap(authObject["tokens"] as? [String: Any])
        let tomlText = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)

        XCTAssertEqual(authObject["auth_mode"] as? String, "chatgpt")
        XCTAssertEqual(tokens["access_token"] as? String, "access-login")
        XCTAssertEqual(tokens["account_id"] as? String, "remote_login_account")
        XCTAssertTrue(tomlText.contains(#"model_provider = "openai""#))
        XCTAssertTrue(tomlText.contains(#"openai_base_url = "http://127.0.0.1:1456/v1""#))
        XCTAssertFalse(tomlText.contains("[model_providers.CodexbarRemote]"))
        XCTAssertFalse(tomlText.contains("access-quota"))
    }

    func testSynchronizeRequiresRemoteConnectionAccountTokens() throws {
        let compatibleAccount = CodexBarProviderAccount(
            id: "acct_relay",
            kind: .apiKey,
            label: "Relay",
            apiKey: "sk-relay-secret"
        )
        let compatibleProvider = CodexBarProvider(
            id: "relay-provider",
            kind: .openAICompatible,
            label: "Relay",
            baseURL: "https://relay.example.com/v1/",
            activeAccountId: compatibleAccount.id,
            accounts: [compatibleAccount]
        )
        let config = CodexBarConfig(
            active: CodexBarActiveSelection(providerId: compatibleProvider.id, accountId: compatibleAccount.id),
            openAI: CodexBarOpenAISettings(
                accountUsageMode: .switchAccount,
                remoteConnectionAccountID: "missing_remote_account",
                hybridTargetSelection: CodexBarHybridTargetSelection(
                    providerId: compatibleProvider.id,
                    accountId: compatibleAccount.id
                )
            ),
            providers: [compatibleProvider]
        )

        XCTAssertThrowsError(try CodexSyncService().synchronize(config: config)) { error in
            guard case CodexSyncError.missingRemoteConnectionAccount = error else {
                XCTFail("Expected missingRemoteConnectionAccount, got \(error)")
                return
            }
        }
    }

    func testSynchronizeUsesRemoteConnectionAccountForOpenRouterProvider() throws {
        let remoteAccount = CodexBarProviderAccount(
            id: "acct_remote",
            kind: .oauthTokens,
            label: "remote@example.com",
            email: "remote@example.com",
            openAIAccountId: "remote_openai_account",
            accessToken: "access-remote",
            refreshToken: "refresh-remote",
            idToken: "id-remote"
        )
        let oauthProvider = CodexBarProvider(
            id: "openai-oauth",
            kind: .openAIOAuth,
            label: "OpenAI",
            activeAccountId: remoteAccount.id,
            accounts: [remoteAccount]
        )
        let openRouterAccount = CodexBarProviderAccount(
            id: "acct_openrouter",
            kind: .apiKey,
            label: "OpenRouter Primary",
            apiKey: "sk-or-v1-primary"
        )
        let openRouterProvider = CodexBarProvider(
            id: "openrouter",
            kind: .openRouter,
            label: "OpenRouter",
            enabled: true,
            selectedModelID: "anthropic/claude-3.7-sonnet",
            activeAccountId: openRouterAccount.id,
            accounts: [openRouterAccount]
        )
        let config = CodexBarConfig(
            active: CodexBarActiveSelection(providerId: openRouterProvider.id, accountId: openRouterAccount.id),
            openAI: CodexBarOpenAISettings(
                accountUsageMode: .switchAccount,
                remoteConnectionAccountID: remoteAccount.id,
                hybridTargetSelection: CodexBarHybridTargetSelection(
                    providerId: openRouterProvider.id,
                    accountId: openRouterAccount.id
                )
            ),
            providers: [oauthProvider, openRouterProvider]
        )

        try CodexSyncService().synchronize(config: config)

        let authObject = try self.readAuthJSON()
        let tokens = try XCTUnwrap(authObject["tokens"] as? [String: Any])
        let tomlText = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)

        XCTAssertEqual(authObject["auth_mode"] as? String, "chatgpt")
        XCTAssertTrue(authObject["OPENAI_API_KEY"] is NSNull)
        XCTAssertEqual(tokens["account_id"] as? String, "remote_openai_account")
        XCTAssertTrue(tomlText.contains(#"model_provider = "codexbar.openrouter""#))
        XCTAssertTrue(tomlText.contains(#"model = "anthropic/claude-3.7-sonnet""#))
        XCTAssertTrue(tomlText.contains(#"base_url = "http://127.0.0.1:1457/v1""#))
        XCTAssertTrue(tomlText.contains(#"experimental_bearer_token = "codexbar-openrouter-gateway""#))
        XCTAssertFalse(tomlText.contains("openai_base_url ="))
    }

    func testRouteResolverFallsBackToActiveTargetWhenRequestTargetIsUnset() throws {
        let remoteAccount = CodexBarProviderAccount(
            id: "acct_remote",
            kind: .oauthTokens,
            label: "remote@example.com",
            email: "remote@example.com",
            openAIAccountId: "remote_openai_account",
            accessToken: "access-remote",
            refreshToken: "refresh-remote",
            idToken: "id-remote"
        )
        let oauthProvider = CodexBarProvider(
            id: "openai-oauth",
            kind: .openAIOAuth,
            label: "OpenAI",
            activeAccountId: remoteAccount.id,
            accounts: [remoteAccount]
        )
        let config = CodexBarConfig(
            active: CodexBarActiveSelection(providerId: oauthProvider.id, accountId: remoteAccount.id),
            openAI: CodexBarOpenAISettings(
                accountUsageMode: .switchAccount,
                remoteConnectionAccountID: remoteAccount.id
            ),
            providers: [oauthProvider]
        )

        let route = try CodexRouteResolver.resolve(config: config)

        XCTAssertEqual(route.authAccount.id, remoteAccount.id)
        XCTAssertEqual(route.targetProvider.id, oauthProvider.id)
        XCTAssertEqual(route.targetAccount.id, remoteAccount.id)
        XCTAssertFalse(route.requiresOpenAIAuth)
    }

    func testThirdPartyRoundTripPreservesOpenAILoginAndUnrelatedConfiguration() throws {
        var config = Self.oauthConfig(model: "gpt-5.6-sol", serviceTier: "standard")
        config.openAI.accountUsageMode = .switchAccount
        let oauthSelection = config.active
        let chat = self.compatibleProvider(id: "chat", wire: .chat)
        let direct = self.compatibleProvider(id: "direct", wire: .responses)
        config.providers += [chat, direct]
        let unrelated = """
        [profiles.personal]
        model = "keep-profile-model"
        model_provider = "personal"
        openai_base_url = "https://personal.invalid/v1"
        [model_providers.personal]
        name = "Personal"
        base_url = "https://personal.invalid/v1"
        [mcp_servers.demo]
        command = "keep-command"
        """
        try CodexPaths.writeSecureFile(Data(unrelated.utf8), to: CodexPaths.configTomlURL)
        let service = CodexSyncService()
        try service.synchronize(config: config)
        let originalAuth = try Data(contentsOf: CodexPaths.authURL)
        let preservedBackup = Data("saved-login-backup".utf8)
        try CodexPaths.writeSecureFile(preservedBackup, to: CodexPaths.authBackupURL)

        for provider in [chat, direct] {
            config.active = CodexBarActiveSelection(providerId: provider.id, accountId: provider.activeAccountId)
            try service.synchronize(config: config)
            XCTAssertEqual(try Data(contentsOf: CodexPaths.authURL), originalAuth)
            XCTAssertEqual(try Data(contentsOf: CodexPaths.authBackupURL), preservedBackup)
            let text = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)
            let root = String(text.prefix { $0 != "[" })
            XCTAssertTrue(root.contains("model_provider = \"codexbar.\(provider.id)\""))
            XCTAssertFalse(root.contains("openai_base_url"))
            XCTAssertTrue(root.contains("review_model = \"\(provider.selectedModelID!)\""))
            XCTAssertTrue(text.contains(unrelated))
            XCTAssertTrue(text.contains(#"[model_providers."codexbar.chat"]"#))
            XCTAssertTrue(text.contains(#"[model_providers."codexbar.direct"]"#))
        }
        config.active = oauthSelection
        try service.synchronize(config: config)
        let text = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)
        let root = String(text.prefix { $0 != "[" })
        XCTAssertTrue(root.contains(#"model_provider = "openai""#))
        XCTAssertTrue(root.contains(#"model = "gpt-5.6-sol""#))
        XCTAssertFalse(root.contains("openai_base_url"))
        XCTAssertEqual((try self.readAuthJSON())["auth_mode"] as? String, "chatgpt")
        XCTAssertTrue(text.contains(unrelated))
    }

    func testProviderRoundTripPreservesUserModelCatalogReferences() throws {
        var config = Self.oauthConfig(model: "gpt-5.6-sol", serviceTier: "standard")
        config.openAI.accountUsageMode = .switchAccount
        let oauthSelection = config.active
        let direct = self.compatibleProvider(id: "zhipu-glm", wire: .responses)
        let chat = self.compatibleProvider(id: "custom-chat", wire: .chat)
        config.providers += [direct, chat]
        let rootCatalog = #"model_catalog_json = "/Users/Example User/.codex/模型目录/zhipu models.json" # user managed"#
        let profile = """
        [profiles.personal]
        model = "keep-profile-model"
        model_provider = "personal"
        model_catalog_json = '/Users/Example User/.codex/personal models.json'
        """
        try CodexPaths.writeSecureFile(Data("\(rootCatalog)\n\(profile)\n".utf8), to: CodexPaths.configTomlURL)
        let service = CodexSyncService()
        let selections = [
            (oauthSelection, "gpt-5.6-sol"),
            (CodexBarActiveSelection(providerId: direct.id, accountId: direct.activeAccountId), direct.selectedModelID!),
            (CodexBarActiveSelection(providerId: chat.id, accountId: chat.activeAccountId), chat.selectedModelID!),
            (oauthSelection, "gpt-5.6-sol"),
        ]

        for (selection, expectedModel) in selections {
            config.active = selection
            try service.synchronize(config: config)
            let text = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)
            let root = text.components(separatedBy: "[profiles.personal]")[0]
            XCTAssertTrue(root.contains(rootCatalog))
            XCTAssertEqual(root.components(separatedBy: "model_catalog_json").count, 2)
            XCTAssertTrue(root.contains("model = \"\(expectedModel)\"\n"))
            XCTAssertTrue(text.contains(profile))
        }
    }

    func testProviderRoundTripDoesNotInventModelCatalogReference() throws {
        var config = Self.oauthConfig(model: "gpt-5.6-sol", serviceTier: "standard")
        config.openAI.accountUsageMode = .switchAccount
        let oauthSelection = config.active
        let direct = self.compatibleProvider(id: "zhipu-glm", wire: .responses)
        let chat = self.compatibleProvider(id: "custom-chat", wire: .chat)
        config.providers += [direct, chat]
        let service = CodexSyncService()

        for selection in [
            oauthSelection,
            CodexBarActiveSelection(providerId: direct.id, accountId: direct.activeAccountId),
            CodexBarActiveSelection(providerId: chat.id, accountId: chat.activeAccountId),
            oauthSelection,
        ] {
            config.active = selection
            try service.synchronize(config: config)
            let text = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)
            XCTAssertFalse(text.contains("model_catalog_json"))
        }
    }

    func testThirdPartyMigrationKeepsAuthUntouchedAndRemovesLegacyRouting() throws {
        let provider = self.compatibleProvider(id: "direct", wire: .responses)
        let config = CodexBarConfig(
            active: CodexBarActiveSelection(providerId: provider.id, accountId: provider.activeAccountId),
            providers: [provider]
        )
        let originalAuth = Data(#"{"auth_mode":"chatgpt","custom_metadata":"preserve"}"#.utf8)
        try CodexPaths.writeSecureFile(originalAuth, to: CodexPaths.authURL)
        try CodexPaths.writeSecureFile(Data("""
        model_provider = "openai"
        openai_base_url = "http://127.0.0.1:1458/v1"
        [model_providers.CodexbarRemote]
        experimental_bearer_token = "old-fixture-key"
        """.utf8), to: CodexPaths.configTomlURL)

        try CodexSyncService().synchronize(config: config)

        XCTAssertEqual(try Data(contentsOf: CodexPaths.authURL), originalAuth)
        let text = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)
        XCTAssertFalse(text.contains("openai_base_url"))
        XCTAssertFalse(text.contains("CodexbarRemote"))
        XCTAssertFalse(text.contains("old-fixture-key"))
        XCTAssertTrue(text.contains("requires_openai_auth = false"))
        let permissions = try FileManager.default.attributesOfItem(atPath: CodexPaths.configTomlURL.path)
        XCTAssertEqual((permissions[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testProviderRemovalAndKeyChangeRefreshOnlyManagedBlocks() throws {
        var first = self.compatibleProvider(id: "first", wire: .responses)
        let second = self.compatibleProvider(id: "second", wire: .responses)
        var config = CodexBarConfig(
            active: CodexBarActiveSelection(providerId: first.id, accountId: first.activeAccountId),
            providers: [first, second]
        )
        let service = CodexSyncService()
        try service.synchronize(config: config)
        first.accounts[0].apiKey = "updated-fixture-key"
        config.providers = [first]
        try service.synchronize(config: config)
        try service.synchronize(config: config)
        let text = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)
        XCTAssertFalse(text.contains("codexbar.second"))
        XCTAssertFalse(text.contains("fixture-key-first"))
        XCTAssertTrue(text.contains("updated-fixture-key"))
        XCTAssertEqual(text.components(separatedBy: #"[model_providers."codexbar.first"]"#).count, 2)
    }

    func testInvalidThirdPartyConfigDoesNotChangeLoginOrConfiguration() throws {
        var provider = self.compatibleProvider(id: "invalid", wire: .responses)
        provider.baseURL = "file:///tmp/not-a-provider"
        let config = CodexBarConfig(
            active: CodexBarActiveSelection(providerId: provider.id, accountId: provider.activeAccountId),
            providers: [provider]
        )
        let original = Data("model = \"keep\"\n".utf8)
        try CodexPaths.writeSecureFile(original, to: CodexPaths.configTomlURL)
        XCTAssertThrowsError(try CodexSyncService().synchronize(config: config))
        XCTAssertEqual(try Data(contentsOf: CodexPaths.configTomlURL), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: CodexPaths.authURL.path))
    }

    func testThirdPartySyncFailureNeverWritesAuth() throws {
        let provider = self.compatibleProvider(id: "direct", wire: .responses)
        let config = CodexBarConfig(
            active: CodexBarActiveSelection(providerId: provider.id, accountId: provider.activeAccountId),
            providers: [provider]
        )
        let original = Data("model = \"keep\"\n".utf8)
        try CodexPaths.writeSecureFile(original, to: CodexPaths.configTomlURL)
        var writes = 0
        let service = CodexSyncService(writeSecureFile: { data, url in
            XCTAssertNotEqual(url, CodexPaths.authURL)
            writes += 1
            if writes == 1 { throw SyncFailure.configWriteFailed }
            try CodexPaths.writeSecureFile(data, to: url)
        })
        XCTAssertThrowsError(try service.synchronize(config: config))
        XCTAssertEqual(try Data(contentsOf: CodexPaths.configTomlURL), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: CodexPaths.authURL.path))
    }

    func testSyncPreservesMultilineInstructionExamplesAndEscapesProviderValues() throws {
        var provider = self.compatibleProvider(id: "example", wire: .responses)
        provider.label = "Line 1\nLine 2 \"quoted\""
        provider.accounts[0].apiKey = #"fixture-$1-\-key"#
        let config = CodexBarConfig(
            active: CodexBarActiveSelection(providerId: provider.id, accountId: provider.activeAccountId),
            providers: [provider]
        )
        let instructions = """
        developer_instructions = '''
        Example:
        model = "example-model"
        model_provider = "example-provider"


        [model_providers."codexbar.example"]
        name = "keep this example"
        '''
        """
        try CodexPaths.writeSecureFile(Data(instructions.utf8), to: CodexPaths.configTomlURL)
        let service = CodexSyncService()
        try service.synchronize(config: config)
        try service.synchronize(config: config)
        let text = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)
        XCTAssertTrue(text.contains(instructions))
        XCTAssertTrue(text.hasPrefix("model_reasoning_effort") || text.hasPrefix("review_model"))
        XCTAssertEqual(text.components(separatedBy: #"model_provider = "codexbar.example""#).count, 2)
        XCTAssertTrue(text.contains(#"name = "Line 1\u000ALine 2 \"quoted\"""#))
        XCTAssertTrue(text.contains(#"experimental_bearer_token = "fixture-$1-\\-key""#))
    }

    func testResponsesPresetsSyncOfficialEndpointsWithoutChatGateway() throws {
        let expected = [
            ("deepseek", "https://api.deepseek.com", "deepseek-flash"),
            ("zhipu-glm", "https://open.bigmodel.cn/api/v1", "glm-5.3"),
            ("requesty", "https://router.requesty.ai/v1", "openai-responses/gpt-5"),
            ("trustedrouter", "https://api.trustedrouter.com/v1", "openai/gpt-6.1-terra"),
        ]
        XCTAssertTrue(CodexBarProviderPresetCatalog.all.allSatisfy { $0.wireAPI == .responses })
        for (id, baseURL, model) in expected {
            let preset = try XCTUnwrap(CodexBarProviderPresetCatalog.preset(id: id))
            var provider = self.compatibleProvider(id: id, wire: preset.wireAPI)
            provider.baseURL = preset.baseURL
            provider.presetID = id
            provider.defaultModel = preset.defaultModelID
            provider.selectedModelID = preset.defaultModelID
            let config = CodexBarConfig(
                active: CodexBarActiveSelection(providerId: id, accountId: provider.activeAccountId),
                providers: [provider]
            )

            try CodexSyncService().synchronize(config: config)

            let text = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)
            XCTAssertTrue(text.contains("base_url = \"\(baseURL)\""), id)
            XCTAssertTrue(text.contains("model = \"\(model)\""), id)
            XCTAssertEqual(text.contains(#"http_headers = { "X-Title" = "codexbar" }"#), id == "trustedrouter", id)
            XCTAssertFalse(text.contains(ChatCompletionsGatewayConfiguration.baseURLString), id)
            XCTAssertFalse(provider.usesChatCompletionsGateway, id)
            XCTAssertFalse(FileManager.default.fileExists(atPath: CodexPaths.authURL.path), id)
        }
    }

    func testCustomProviderWebSocketOverrideIsWrittenInSelectedProviderBlock() throws {
        let provider = self.compatibleProvider(id: "direct-ws", wire: .responses)
        var config = CodexBarConfig(
            active: CodexBarActiveSelection(providerId: provider.id, accountId: provider.activeAccountId),
            providers: [provider]
        )
        let service = CodexSyncService()

        config.openAI.webSocketSupportOverride = .enabled
        try service.synchronize(config: config)
        var text = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)
        XCTAssertTrue(text.contains("supports_websockets = true"))
        XCTAssertFalse(String(text.prefix { $0 != "[" }).contains("supports_websockets"))

        config.openAI.webSocketSupportOverride = .disabled
        try service.synchronize(config: config)
        text = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)
        XCTAssertTrue(text.contains("supports_websockets = false"))

        config.openAI.webSocketSupportOverride = .automatic
        try service.synchronize(config: config)
        text = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)
        XCTAssertFalse(text.contains("supports_websockets"))
    }

    func testChatGatewayDoesNotAdvertiseUnsupportedWebSocketTransport() throws {
        let provider = self.compatibleProvider(id: "chat-ws", wire: .chat)
        var config = CodexBarConfig(
            active: CodexBarActiveSelection(providerId: provider.id, accountId: provider.activeAccountId),
            providers: [provider]
        )
        config.openAI.webSocketSupportOverride = .enabled
        try CodexSyncService().synchronize(config: config)

        let text = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)
        XCTAssertTrue(text.contains(#"base_url = "http://127.0.0.1:1458/v1""#))
        XCTAssertFalse(text.contains("supports_websockets = true"))
    }

    func testProviderDefinitionSyncDoesNotTreatInvalidRequestTargetAsEmptyRoute() throws {
        let provider = self.compatibleProvider(id: "invalid-target", wire: .responses)
        var config = CodexBarConfig(
            active: CodexBarActiveSelection(providerId: provider.id, accountId: provider.activeAccountId),
            providers: [provider]
        )
        let legacyAuth = Data(#"{"auth_mode":"apikey","OPENAI_API_KEY":"third-party-fixture-key"}"#.utf8)
        try CodexPaths.writeSecureFile(legacyAuth, to: CodexPaths.authURL)
        let service = CodexSyncService()
        try service.synchronize(config: config)
        let codexBefore = try Data(contentsOf: CodexPaths.configTomlURL)

        config.openAI.hybridTargetSelection = CodexBarHybridTargetSelection(providerId: "missing-provider")
        XCTAssertThrowsError(try service.synchronizeProviderDefinitions(config: config)) { error in
            guard case CodexSyncError.missingRequestTarget = error else {
                return XCTFail("Expected invalid request target error, got \(error)")
            }
        }

        XCTAssertEqual(try Data(contentsOf: CodexPaths.authURL), legacyAuth)
        XCTAssertEqual(try Data(contentsOf: CodexPaths.configTomlURL), codexBefore)
    }

    func testProviderDefinitionSyncCanRestoreBuiltInOpenAIOnlyWithOAuthAuth() throws {
        let initialTOML = Data(
            """
            model_provider = "codexbar.retired"

            [model_providers."codexbar.retired"]
            name = "Retired"
            experimental_bearer_token = "third-party-fixture-key"
            """.utf8
        )
        let validOAuth = Data(
            #"{"auth_mode":"chatgpt","OPENAI_API_KEY":null,"tokens":{"access_token":"access-valid","refresh_token":"refresh-valid","id_token":"id-valid","account_id":"openai-valid"}}"#.utf8
        )
        try CodexPaths.writeSecureFile(initialTOML, to: CodexPaths.configTomlURL)
        try CodexPaths.writeSecureFile(validOAuth, to: CodexPaths.authURL)

        try CodexSyncService().synchronizeProviderDefinitions(config: CodexBarConfig())

        let result = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)
        XCTAssertTrue(result.contains(#"model_provider = "openai""#))
        XCTAssertFalse(result.contains("codexbar.retired"))
        XCTAssertFalse(result.contains("third-party-fixture-key"))
        XCTAssertEqual(try Data(contentsOf: CodexPaths.authURL), validOAuth)
    }

    func testCompatibleProviderNamedOpenAIDisambiguatesConfigName() throws {
        var relay = self.compatibleProvider(id: "openai-relay", wire: .responses)
        relay.label = "OpenAI"
        relay.baseURL = "https://relay.example.com/v1"

        let openRouterAccount = CodexBarProviderAccount(
            id: "acct-openrouter",
            kind: .apiKey,
            label: "OpenAI",
            apiKey: "fixture-openrouter-key"
        )
        let openRouterNamedOpenAI = CodexBarProvider(
            id: "openrouter-named-openai",
            kind: .openRouter,
            label: "openai",
            defaultModel: "openai/gpt-5",
            selectedModelID: "openai/gpt-5",
            activeAccountId: openRouterAccount.id,
            accounts: [openRouterAccount]
        )

        let config = CodexBarConfig(
            active: CodexBarActiveSelection(providerId: relay.id, accountId: relay.activeAccountId),
            providers: [relay, openRouterNamedOpenAI]
        )

        try CodexSyncService().synchronize(config: config)

        let text = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)
        XCTAssertTrue(text.contains(#"name = "OpenAI (relay.example.com)""#))
        XCTAssertTrue(text.contains(#"name = "openai (Compatible)""#))
        XCTAssertFalse(text.contains("name = \"OpenAI\"\n"))
    }

    func testSynchronizeAndProviderDefinitionSyncInvokeContinuityAndAlignmentHooksNonFatally() throws {
        let provider = self.compatibleProvider(id: "relay", wire: .responses)
        let oauthAccount = CodexBarProviderAccount(
            id: "acct_new",
            kind: .oauthTokens,
            label: "new@example.com",
            email: "new@example.com",
            openAIAccountId: "acct_new",
            accessToken: "access-new",
            refreshToken: "refresh-new",
            idToken: "id-new"
        )
        let oauthProvider = CodexBarProvider(
            id: "openai-oauth",
            kind: .openAIOAuth,
            label: "OpenAI",
            activeAccountId: oauthAccount.id,
            accounts: [oauthAccount]
        )
        let config = CodexBarConfig(
            active: CodexBarActiveSelection(providerId: oauthProvider.id, accountId: oauthAccount.id),
            providers: [oauthProvider, provider]
        )

        var continuityCalls = 0
        var alignedProviders: [String] = []
        let service = CodexSyncService(
            syncDesktopStateForAccountSwitch: { _, _ in
                continuityCalls += 1
                throw SyncFailure.configWriteFailed
            },
            alignThreadModelProvider: { target in
                alignedProviders.append(target)
                throw SyncFailure.configWriteFailed
            }
        )

        // 即使内部连续性与对齐钩子抛出错误，synchronize 仍应成功返回。
        try service.synchronize(config: config)
        XCTAssertEqual(continuityCalls, 1)
        XCTAssertEqual(alignedProviders, ["openai"])

        // 根级 model_provider 未变化时，synchronizeProviderDefinitions 不触发对齐钩子。
        var updatedConfig = config
        updatedConfig.providers[1].accounts[0].apiKey = "rotated-key"
        try service.synchronizeProviderDefinitions(config: updatedConfig)
        XCTAssertEqual(alignedProviders, ["openai"])

        // 切到兼容中转时，应触发对齐钩子为 codexbar.relay，且不改写 auth.json，不触发账号切换连续性钩子。
        var relayConfig = config
        relayConfig.active = CodexBarActiveSelection(providerId: provider.id, accountId: provider.activeAccountId)
        try service.synchronize(config: relayConfig)
        XCTAssertEqual(continuityCalls, 1)
        XCTAssertEqual(alignedProviders, ["openai", "codexbar.relay"])

        // 根级 model_provider 变化（如清空第三方服务恢复内置 openai）时，应触发对齐钩子。
        let retiredTOML = Data(
            """
            model_provider = "codexbar.retired"

            [model_providers."codexbar.retired"]
            name = "Retired"
            experimental_bearer_token = "third-party-fixture-key"
            """.utf8
        )
        let validOAuth = Data(
            #"{"auth_mode":"chatgpt","OPENAI_API_KEY":null,"tokens":{"access_token":"access-valid","refresh_token":"refresh-valid","id_token":"id-valid","account_id":"openai-valid"}}"#.utf8
        )
        try CodexPaths.writeSecureFile(retiredTOML, to: CodexPaths.configTomlURL)
        try CodexPaths.writeSecureFile(validOAuth, to: CodexPaths.authURL)

        try service.synchronizeProviderDefinitions(config: CodexBarConfig())
        XCTAssertEqual(alignedProviders, ["openai", "codexbar.relay", "openai"])
    }

    private func compatibleProvider(id: String, wire: CodexBarWireAPI) -> CodexBarProvider {
        let account = CodexBarProviderAccount(id: "account-\(id)", kind: .apiKey, label: id, apiKey: "fixture-key-\(id)")
        return CodexBarProvider(
            id: id, kind: .openAICompatible, label: id,
            baseURL: "https://\(id).invalid/v1", wireAPI: wire,
            defaultModel: "old-model", selectedModelID: "\(id)-model",
            activeAccountId: account.id, accounts: [account]
        )
    }

    private enum SyncFailure: Error, Equatable {
        case configWriteFailed
    }
}
