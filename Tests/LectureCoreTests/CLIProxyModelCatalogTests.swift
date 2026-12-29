import XCTest
@testable import LectureCore

final class CLIProxyModelCatalogTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".test-workspaces/CLIProxyModels-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testProxyResponseParsingKeepsClaudeModelsOnly() throws {
        let payload: [String: Any] = ["data": [
            ["id": "claude-opus-5-6", "display_name": "Claude Opus 5.6", "owned_by": "anthropic"],
            ["id": "gpt-6.3-astra", "display_name": "GPT-6.3-Astra", "owned_by": "openai"],
            ["id": "claude-fable-5-dd-los-3.6-tpg", "display_name": "GPT-6.3-Astra", "owned_by": "openai"],
            ["id": "claude-fable-5-2", "display_name": "Claude Fable 5.2"],
            ["id": "claude-opus-5-6", "display_name": "Duplicate"]
        ]]
        let data = try JSONSerialization.data(withJSONObject: payload)
        XCTAssertEqual(try CLIProxyModelCatalog.parse(data), [
            ClaudeProxyModel(id: "claude-opus-5-6", displayName: "Claude Opus 5.6"),
            ClaudeProxyModel(id: "claude-fable-5-2", displayName: "Claude Fable 5.2")
        ])
        XCTAssertThrowsError(try CLIProxyModelCatalog.parse(Data("{}".utf8)))
    }

    func testProxyCatalogMergesBundledMetadataAndNewCurrentModels() {
        let proxy = [
            ClaudeProxyModel(id: "claude-opus-5-6", displayName: "Claude Opus 5.6"),
            ClaudeProxyModel(id: "claude-fable-5-2", displayName: "Claude Fable 5.2"),
            ClaudeProxyModel(id: "claude-3-5-haiku-20241022", displayName: "Claude 3.5 Haiku"),
            ClaudeProxyModel(id: "claude-opus-5-5", displayName: "Claude Opus 5.5"),
            ClaudeProxyModel(id: "claude-mythos-5-3", displayName: "Claude Mythos 5.3")
        ]
        let catalog = ClaudeModel.catalog(version: "2.1.354", proxy: proxy)
        XCTAssertEqual(catalog.map(\.id), ["claude-fable-5-2", "claude-opus-5-6", "claude-opus-5-5", "claude-mythos-5-3"])
        XCTAssertFalse(catalog.contains { $0.id == "claude-sonnet-5-6" })
        XCTAssertEqual(catalog.filter(\.isDefault).map(\.id), ["claude-opus-5-6"])
        XCTAssertEqual(catalog.first { $0.id == "claude-fable-5-2" }?.supportsFastMode, true)
        let unknown = catalog.first { $0.id == "claude-mythos-5-3" }
        XCTAssertEqual(unknown?.name, "Claude Mythos 5.3")
        XCTAssertEqual(unknown?.reasoning, ["low", "medium", "high", "xhigh", "max"])
        XCTAssertEqual(unknown?.defaultReasoningEffort, "medium")
        XCTAssertEqual(unknown?.supportsFastMode, false)
        XCTAssertEqual(unknown?.isDefault, false)

        let onlyLegacy = ClaudeModel.catalog(version: "2.1.354", proxy: [ClaudeProxyModel(id: "claude-3-5-haiku-20241022")])
        XCTAssertTrue(onlyLegacy.contains { $0.id == "claude-sonnet-5-6" }, "An unmappable proxy list falls back to the bundled catalog")
        let noDefault = ClaudeModel.catalog(version: "2.1.354", proxy: [ClaudeProxyModel(id: "claude-opus-5-5")])
        XCTAssertEqual(noDefault.map(\.id), ["claude-opus-5-5"])
        XCTAssertEqual(noDefault.first?.isDefault, true)

        // Proxy availability does not bypass the CLI minimum for known models.
        let oldCLI = ClaudeModel.catalog(version: "2.1.300", proxy: proxy)
        XCTAssertFalse(oldCLI.contains { $0.id == "claude-fable-5-2" })
        XCTAssertTrue(oldCLI.contains { $0.id == "claude-opus-5-6" })
        XCTAssertTrue(oldCLI.contains { $0.id == "claude-mythos-5-3" })
    }

    func testWrapperDiscoveryUsesOnlyLocalClientKey() throws {
        let root = try temporaryDirectory()
        let directory = root.appendingPathComponent("CLIProxyAPI")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let key = directory.appendingPathComponent("client-key")
        try "invented-key\n".write(to: key, atomically: true, encoding: .utf8)
        let wrapper = directory.appendingPathComponent("claude-proxy")
        let script = """
        #!/bin/sh
        export ANTHROPIC_BASE_URL='http://127.0.0.1:8317'
        ANTHROPIC_AUTH_TOKEN="$(cat '\(key.path)')"
        exec '/unused/claude' "$@"
        """
        try script.write(to: wrapper, atomically: true, encoding: .utf8)
        var configuration = AIProviderConfiguration(provider: .claudeCode, executablePath: wrapper.path)
        let connection = try XCTUnwrap(CLIProxyModelCatalog.connection(configuration))
        XCTAssertEqual(connection.baseURL.absoluteString, "http://127.0.0.1:8317")
        XCTAssertEqual(connection.token, "invented-key")

        // A remote base URL is refused even when a wrapper script names one.
        let remote = script.replacingOccurrences(of: "127.0.0.1:8317", with: "remote.example.com:8317")
        try remote.write(to: wrapper, atomically: true, encoding: .utf8)
        XCTAssertNil(CLIProxyModelCatalog.connection(configuration))

        // A plain Claude executable is not treated as CLIProxy.
        configuration.executablePath = "/usr/local/bin/claude"
        XCTAssertNil(CLIProxyModelCatalog.connection(configuration))

        // Without a readable key, proxy discovery is skipped.
        try FileManager.default.removeItem(at: key)
        try script.write(to: wrapper, atomically: true, encoding: .utf8)
        configuration.executablePath = wrapper.path
        XCTAssertNil(CLIProxyModelCatalog.connection(configuration))
    }

    func testLiveLocalCLIProxyCatalogWhenEnabled() async throws {
        guard ProcessInfo.processInfo.environment["NOTES_LIVE_CLIPROXY_MODELS"] == "1" else { throw XCTSkip("Explicit local CLIProxyAPI model catalog test") }
        let wrapper = ProcessInfo.processInfo.environment["NOTES_CLIPROXY_CLAUDE_WRAPPER"]
            ?? NSHomeDirectory() + "/Library/Application Support/CLIProxyAPI/claude-proxy"
        let configuration = AIProviderConfiguration(provider: .claudeCode, executablePath: wrapper)
        let fetched = try await CLIProxyModelCatalog.fetchClaudeModels(configuration)
        let proxy = try XCTUnwrap(fetched)
        let ids = Set(proxy.map(\.id))
        XCTAssertTrue(ids.contains("claude-opus-5-6"))
        XCTAssertTrue(ids.contains("claude-fable-5-2"))
        let catalog = ClaudeModel.catalog(version: "2.1.354", proxy: proxy)
        XCTAssertTrue(catalog.contains { $0.id == "claude-opus-5-6" })
        XCTAssertTrue(catalog.contains { $0.id == "claude-fable-5-2" })
        XCTAssertFalse(catalog.contains { $0.id.contains("2024") || $0.id.contains("2025") })
        XCTAssertFalse(catalog.contains { $0.id.hasPrefix("claude-fable-5-dd-") })
    }

    func testLiveClaudeTransportModelsThroughProxyWhenEnabled() async throws {
        guard ProcessInfo.processInfo.environment["NOTES_LIVE_CLIPROXY_MODELS"] == "1" else { throw XCTSkip("Explicit local CLIProxyAPI model catalog test") }
        let wrapper = ProcessInfo.processInfo.environment["NOTES_CLIPROXY_CLAUDE_WRAPPER"]
            ?? NSHomeDirectory() + "/Library/Application Support/CLIProxyAPI/claude-proxy"
        let root = try temporaryDirectory()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("copied-course"), withIntermediateDirectories: true)
        let workspace = try SafeWorkspace(root: root, originalRoot: root.appendingPathComponent("original"))
        let store = LocalMediaStore(workspace: workspace)
        let configuration = AIProviderConfiguration(provider: .claudeCode, executablePath: wrapper)
        let models = try await NotesProviderTransport(store: store).models(configuration)
        let ids = Set(models.map(\.id))
        XCTAssertTrue(ids.contains("claude-opus-5-6"))
        XCTAssertTrue(ids.contains("claude-fable-5-2"))
        XCTAssertFalse(ids.contains("claude-3-5-haiku-20241022"))
        XCTAssertFalse(ids.contains("claude-sonnet-5-6"), "CLIProxy does not currently serve Sonnet 5.6")
    }
}
