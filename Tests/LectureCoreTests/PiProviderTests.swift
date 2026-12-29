import XCTest
@testable import LectureCore

final class PiProviderTests: XCTestCase {
    private func environment() throws -> (SafeWorkspace, URL) {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".test-workspaces/Pi-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("copied-course"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let workspace = try SafeWorkspace(root: root, originalRoot: root.appendingPathComponent("original"))
        try workspace.createNote("Test.md", text: "# Inventado\n\nTres pasos.\n")
        return (workspace, root)
    }

    private func mockPi(_ root: URL, mode: String = "ok", output: String? = nil) throws -> AIProviderConfiguration {
        let script = root.appendingPathComponent("mock-pi-\(mode).py")
        let home = root.appendingPathComponent("pi-home-\(mode)").path
        let content = #"""
        #!/usr/bin/python3
        import sys, json, os

        args = sys.argv[1:]
        if args == ['--version']:
            print('1.12.0')
            sys.exit(0)
        if args == ['--help']:
            print(' '.join(['--mode', '--no-session', '--no-tools', '--no-mcp', '--no-skills', '--no-prompt-templates', '--no-context-files', '--no-approve', '--system-prompt']))
            sys.exit(0)
        assert args[0:2] == ['--mode', 'rpc'], args
        for flag in ['--no-session', '--no-tools', '--no-mcp', '--no-skills', '--no-prompt-templates', '--no-context-files', '--no-approve']:
            assert flag in args, (flag, args)
        assert '--session' not in args and '--session-id' not in args
        assert os.environ.get('PI_CODING_AGENT_DIR') == '\#(home)', os.environ.get('PI_CODING_AGENT_DIR')
        assert 'PI_SESSION_ID' not in os.environ and 'PI_CODING_AGENT' not in os.environ
        assert os.getcwd() != '\#(root.path)', os.getcwd()
        if '--system-prompt' in args:
            assert os.path.isfile(args[args.index('--system-prompt') + 1])
        mode = os.environ.get('MOCK_MODE', 'ok')
        output = os.environ.get('MOCK_OUTPUT') or '{"reply":"Hecho","readFiles":[],"edits":[],"webActions":[]}'
        model = {'provider': 'opencode-go', 'id': 'glm-5.4', 'name': 'GLM 5.4', 'reasoning': True, 'contextWindow': 1000000}
        models = [
            {**model, 'cost': {'input': 1.4, 'output': 4.4, 'cacheRead': 0.26, 'cacheWrite': 0}, 'thinkingLevelMap': {'off': None, 'minimal': None, 'low': 'low', 'medium': None, 'high': 'high', 'xhigh': None, 'max': 'max'}},
            {'provider': 'opencode', 'id': 'deepseek-v4.1-flash-free', 'name': 'DeepSeek Free', 'reasoning': True, 'cost': {'input': 0, 'output': 0, 'cacheRead': 0, 'cacheWrite': 0}}
        ]
        def emit(value):
            print(json.dumps(value, separators=(',', ':')), flush=True)
        def respond(cid, command, success=True, data=None, error=None):
            record = {'type': 'response', 'id': cid, 'command': command, 'success': success}
            if data is not None: record['data'] = data
            if error is not None: record['error'] = error
            emit(record)
        def assistant_events(text, stop='stop', error=None, usage=None, content=None):
            emit({'type': 'message_start', 'message': {'role': 'assistant', 'content': []}})
            if mode == 'extension':
                pass
            emit({'type': 'message_update', 'assistantMessageEvent': {'type': 'thinking_delta', 'contentIndex': 0, 'delta': 'Pensando en la nota con calma antes de responder. ' * 2}})
            emit({'type': 'message_update', 'assistantMessageEvent': {'type': 'text_delta', 'contentIndex': 0, 'delta': text[:12]}})
            emit({'type': 'message_update', 'assistantMessageEvent': {'type': 'text_delta', 'contentIndex': 0, 'delta': text[12:]}})
            message = {'role': 'assistant', 'content': content if content is not None else [{'type': 'text', 'text': text}], 'stopReason': stop,
                       'usage': usage or {'input': 10, 'output': 5, 'cacheRead': 2, 'cacheWrite': 1, 'cost': {'total': 0.001}}}
            if error is not None: message['errorMessage'] = error
            emit({'type': 'message_end', 'message': message})
            emit({'type': 'agent_settled', 'aborted': False})
        for line in sys.stdin:
            if not line.strip():
                continue
            command = json.loads(line)
            kind = command.get('type')
            cid = command.get('id')
            if kind == 'get_state':
                respond(cid, kind, data={'model': model, 'thinkingLevel': 'high'})
            elif kind == 'get_available_models':
                respond(cid, kind, data={'models': models})
            elif kind == 'set_auto_compaction':
                respond(cid, kind, data={})
            elif kind == 'set_model':
                assert command.get('provider') == 'opencode-go' and command.get('modelId') == 'glm-5.4', command
                respond(cid, kind, data=model)
            elif kind == 'set_thinking_level':
                assert command.get('level') == 'off', command
                respond(cid, kind, data={})
            elif kind == 'prompt':
                respond(cid, kind, data={'disposition': 'started'})
                if mode == 'error':
                    assistant_events('', stop='error', error='Not logged in', usage={'input': 0, 'output': 0, 'cacheRead': 0, 'cacheWrite': 0, 'cost': {'total': 0}})
                elif mode == 'tool':
                    emit({'type': 'tool_execution_start', 'toolCallId': 't1', 'toolName': 'bash', 'args': {'command': 'ls'}})
                    break
                elif mode == 'extension':
                    emit({'type': 'extension_ui_request', 'id': 'ui-1', 'method': 'confirm', 'title': 'Continue?'})
                    answer = json.loads(sys.stdin.readline())
                    assert answer.get('type') == 'extension_ui_response' and answer.get('id') == 'ui-1' and answer.get('cancelled') is True, answer
                    assistant_events(output)
                elif mode == 'image':
                    assert command.get('message') == 'Petición con imagen', command.get('message')
                    assert command.get('images') and command['images'][0]['mimeType'] == 'image/png' and command['images'][0]['data'], command.get('images')
                    assistant_events(output)
                else:
                    assistant_events(output)
            elif kind == 'extension_ui_response':
                continue
            else:
                respond(cid, kind, success=False, error='unsupported')
        """#
        try content.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        var configuration = AIProviderConfiguration(provider: .pi, executablePath: script.path, model: "opencode-go/glm-5.4", homePath: home)
        configuration.reasoningEffort = "none"
        configuration.environment = [.init(name: "MOCK_MODE", value: mode)] + (output.map { [.init(name: "MOCK_OUTPUT", value: $0)] } ?? [])
        return configuration
    }

    private final class UsageRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [ProviderTokenUsage] = []
        func add(_ value: ProviderTokenUsage) { lock.lock(); values.append(value); lock.unlock() }
        func drain() -> [ProviderTokenUsage] { lock.lock(); defer { values = []; lock.unlock() }; return values }
    }

    private actor ProgressRecorder {
        var events: [NotebookProviderProgress] = []
        func add(_ event: NotebookProviderProgress) { events.append(event) }
        func all() -> [NotebookProviderProgress] { events }
    }

    func testPiArgumentsEnvironmentAndLaunchValidation() throws {
        var configuration = AIProviderConfiguration(provider: .pi, executablePath: "/test/pi", model: "opencode-go/glm-5.4")
        configuration.reasoningEffort = "none"
        configuration.launchArguments = "--no-extensions --offline"
        let arguments = try PiTextTransport.arguments(configuration, offline: true)
        for flag in ["--mode", "rpc", "--no-session", "--no-tools", "--no-mcp", "--no-skills", "--no-prompt-templates", "--no-context-files", "--no-approve", "--no-extensions", "--offline"] {
            XCTAssertTrue(arguments.contains(flag), flag)
        }
        var environment = try PiTextTransport.environment(configuration, inherited: ["PATH": "/usr/bin:/bin", "PI_SESSION_ID": "old", "PI_CODING_AGENT": "true", "T3_PI_RUNTIME_MODE": "full-access", "KEEP": "1"])
        XCTAssertNil(environment["PI_SESSION_ID"])
        XCTAssertNil(environment["PI_CODING_AGENT"])
        XCTAssertNil(environment["T3_PI_RUNTIME_MODE"])
        XCTAssertEqual(environment["KEEP"], "1")
        XCTAssertTrue(environment["PATH"]?.contains("/opt/homebrew/bin") == true)
        configuration.homePath = "/tmp/pi-account"
        environment = try PiTextTransport.environment(configuration, inherited: ["PATH": "/usr/bin:/bin"])
        XCTAssertEqual(environment["PI_CODING_AGENT_DIR"], "/tmp/pi-account")
        XCTAssertEqual(PiTextTransport.thinking("none"), "off")
        XCTAssertEqual(PiTextTransport.thinking("ultra"), "max")
        XCTAssertEqual(PiTextTransport.thinking("xhigh"), "xhigh")
        configuration.launchArguments = "--no-extensions --verbose"
        XCTAssertEqual(try ProviderLaunchArguments.resolve(configuration), ["--no-extensions", "--verbose"])
        for invalid in ["--tools read", "--extension ./evil.ts", "--model x", "--", "a prompt"] {
            configuration.launchArguments = invalid
            XCTAssertThrowsError(try ProviderLaunchArguments.resolve(configuration), invalid)
        }
        var badModel = configuration
        badModel.launchArguments = nil
        badModel.model = "glm-5.4"
        XCTAssertThrowsError(try badModel.validate())
    }

    func testPiModelCatalogParsesRPCInventory() throws {
        let map: [String: Any] = ["off": NSNull(), "minimal": NSNull(), "low": "low", "medium": NSNull(), "high": "high", "xhigh": NSNull(), "max": "max"]
        let state: [String: Any] = ["model": ["provider": "opencode-go", "id": "glm-5.4"], "thinkingLevel": "high"]
        let data: [String: Any] = ["models": [
            ["provider": "opencode-go", "id": "glm-5.4", "name": "GLM 5.4", "reasoning": true, "thinkingLevelMap": map,
             "cost": ["input": 1.4, "output": 4.4, "cacheRead": 0.26, "cacheWrite": 0]],
            ["provider": "opencode", "id": "deepseek-v4.1-flash-free", "name": "DeepSeek Free", "reasoning": true,
             "cost": ["input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0]],
            ["provider": "opencode", "id": "plain", "name": "Plain", "reasoning": false,
             "cost": ["input": 1, "output": 2, "cacheRead": 0.5, "cacheWrite": 0.25]]
        ]]
        let models = try PiModelCatalog.models(state: state, data: data)
        XCTAssertEqual(models.map(\.id), ["opencode-go/glm-5.4", "opencode/deepseek-v4.1-flash-free", "opencode/plain"])
        let glm = try XCTUnwrap(models.first)
        XCTAssertEqual(glm.name, "GLM 5.4")
        XCTAssertEqual(glm.detail, "opencode-go")
        XCTAssertTrue(glm.isDefault)
        XCTAssertEqual(glm.reasoning, ["low", "high", "max"])
        XCTAssertEqual(glm.defaultReasoningEffort, "high")
        XCTAssertEqual(glm.supportsFastMode, false)
        XCTAssertEqual(glm.usageRate, ProviderModelRate(input: 1.4, cachedInput: 0.26, cacheWrite: 0, output: 4.4))
        let free = models[1]
        XCTAssertFalse(free.isDefault)
        XCTAssertEqual(free.reasoning, ["minimal", "low", "medium", "high"])
        XCTAssertEqual(free.defaultReasoningEffort, "medium")
        XCTAssertEqual(free.usageRate, ProviderModelRate(input: 0, cachedInput: 0, cacheWrite: 0, output: 0))
        XCTAssertEqual(models[2].reasoning, [])
        XCTAssertNil(models[2].defaultReasoningEffort)
        XCTAssertThrowsError(try PiModelCatalog.models(state: [:], data: ["models": []]))
    }

    func testPiDiscoveryAndGenerationThroughMockRPC() async throws {
        let (workspace, root) = try environment()
        let configuration = try mockPi(root, mode: "ok")
        let store = LocalMediaStore(workspace: workspace)
        let transport = PiTextTransport(store: store, configuration: configuration)
        let diagnostic = try await transport.diagnose()
        XCTAssertEqual(diagnostic.version, "1.12.0")
        XCTAssertTrue(diagnostic.message.contains("RPC"))
        let models = try await transport.models()
        XCTAssertEqual(models.map(\.id), ["opencode-go/glm-5.4", "opencode/deepseek-v4.1-flash-free"])
        XCTAssertEqual(models.first?.isDefault, true)

        let progress = ProgressRecorder()
        let usage = UsageRecorder()
        let output = try await transport.generate("Petición", schema: ["type": "object"], instructions: "Instrucciones",
            usage: { usage.add($0) }, progress: { await progress.add($0) })
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
        XCTAssertEqual(object["reply"] as? String, "Hecho")
        let events = await progress.all()
        XCTAssertTrue(events.contains { $0.kind == .reasoning && $0.detail?.contains("Pensando") == true })
        XCTAssertTrue(events.contains { $0.id == "provider-response" })
        XCTAssertTrue(events.contains { $0.id == "native-context" && $0.context?.maxTokens == 1_000_000 })
        let recorded = try XCTUnwrap(usage.drain().first)
        XCTAssertEqual(recorded.model, "opencode-go/glm-5.4")
        XCTAssertEqual(recorded.input, 10)
        XCTAssertEqual(recorded.cachedInput, 2)
        XCTAssertEqual(recorded.cacheWrite, 1)
        XCTAssertEqual(recorded.output, 5)
        XCTAssertEqual(recorded.reportedCost, 0.001)
    }

    func testPiImagesExtensionsAndRejections() async throws {
        let (workspace, root) = try environment()
        let store = LocalMediaStore(workspace: workspace)
        let imageConfig = try mockPi(root, mode: "image")
        let imageOutput = try await PiTextTransport(store: store, configuration: imageConfig).generate(
            "Petición con imagen", instructions: "Instrucciones", images: [NotebookInputImage(name: "a.png", data: Data([1, 2, 3]))])
        XCTAssertTrue(imageOutput.contains("Hecho"))

        let extensionConfig = try mockPi(root, mode: "extension")
        let extensionOutput = try await PiTextTransport(store: store, configuration: extensionConfig).generate("Petición", instructions: "Instrucciones")
        XCTAssertTrue(extensionOutput.contains("Hecho"))

        let errorConfig = try mockPi(root, mode: "error")
        do { _ = try await PiTextTransport(store: store, configuration: errorConfig).generate("Petición", instructions: "Instrucciones"); XCTFail("error stopReason must fail") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Not logged in")) }

        let toolConfig = try mockPi(root, mode: "tool")
        do { _ = try await PiTextTransport(store: store, configuration: toolConfig).generate("Petición", instructions: "Instrucciones"); XCTFail("tool execution must fail") }
        catch { XCTAssertTrue(error.localizedDescription.contains("herramientas")) }
    }

    func testPiConnectionProbeAndLegacySettingsDecode() async throws {
        let (_, root) = try environment()
        let configuration = try mockPi(root, mode: "ok", output: #"{"ok":true}"#)
        let result = try await ProviderConnectionTest.run(configuration)
        XCTAssertEqual(result.provider, .pi)
        XCTAssertEqual(result.model, "opencode-go/glm-5.4")

        var settings = AIProviderSettings()
        settings.selectedProvider = .pi
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
        var legacy = encoded
        legacy.removeValue(forKey: "pi")
        let decoded = try JSONDecoder().decode(AIProviderSettings.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(decoded.pi.provider, .pi)
        XCTAssertFalse(decoded.pi.executablePath.isEmpty)
    }
    func testLiveInstalledPiModelDiscoveryWhenEnabled() async throws {
        guard ProcessInfo.processInfo.environment["NOTES_LIVE_PI_MODELS"] == "1" else { throw XCTSkip("Explicit live installed Pi model discovery test") }
        let (workspace, _) = try environment()
        let store = LocalMediaStore(workspace: workspace)
        let configuration = AIProviderConfiguration(provider: .pi, executablePath: "/opt/homebrew/bin/pi")
        let models = try await PiTextTransport(store: store, configuration: configuration).models()
        XCTAssertFalse(models.isEmpty)
        XCTAssertEqual(Set(models.map(\.id)).count, models.count)
        XCTAssertTrue(models.allSatisfy { $0.id.contains("/") && !$0.name.isEmpty })
        for model in models { XCTAssertNoThrow(try ProviderModelCatalog.validateID(model.id)) }
        let transportModels = try await NotesProviderTransport(store: store).models(configuration)
        XCTAssertEqual(transportModels.map(\.id), models.map(\.id))
        let diagnostic = try await PiTextTransport(store: store, configuration: configuration).diagnose()
        XCTAssertNotNil(diagnostic.version)
    }

}
