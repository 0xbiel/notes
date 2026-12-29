import Foundation
import Darwin

/// Parses Pi's RPC model inventory into Palladium's catalog entries.
enum PiModelCatalog {
    static let selectableThinking = ["minimal", "low", "medium", "high", "xhigh", "max"]

    static func thinkingLevels(for model: [String: Any]) -> [String] {
        guard model["reasoning"] as? Bool == true else { return [] }
        let map = model["thinkingLevelMap"] as? [String: Any]
        return selectableThinking.filter { level in
            guard let map else { return level != "xhigh" && level != "max" }
            let value = map[level]
            if value is NSNull { return false }
            if level == "xhigh" || level == "max" { return value != nil }
            return true
        }
    }

    /// Pi clamps an unset thinking level by moving upward then downward from medium.
    static func defaultThinkingLevel(for levels: [String]) -> String? {
        guard !levels.isEmpty else { return nil }
        let preferred = "medium"
        if levels.contains(preferred) { return preferred }
        guard let start = selectableThinking.firstIndex(of: preferred) else { return levels.first }
        for level in selectableThinking[start...] where levels.contains(level) { return level }
        for level in selectableThinking[..<start].reversed() where levels.contains(level) { return level }
        return levels.first
    }

    private static func nonnegative(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        return double.isFinite && double >= 0 ? double : nil
    }

    static func rate(for model: [String: Any]) -> ProviderModelRate? {
        guard let cost = model["cost"] as? [String: Any] else { return nil }
        let input = nonnegative(cost["input"]) ?? 0
        let output = nonnegative(cost["output"]) ?? 0
        let cacheRead = nonnegative(cost["cacheRead"]) ?? 0
        let cacheWrite = nonnegative(cost["cacheWrite"]) ?? 0
        return ProviderModelRate(input: input, cachedInput: cacheRead, cacheWrite: cacheWrite, output: output)
    }

    static func models(state: [String: Any], data: [String: Any]) throws -> [AIProviderModel] {
        guard let rows = data["models"] as? [[String: Any]] else { throw MediaError.invalid("Catálogo de Pi inválido.") }
        let current = state["model"] as? [String: Any]
        let currentProvider = current?["provider"] as? String
        let currentID = current?["id"] as? String
        var seen = Set<String>()
        var result: [AIProviderModel] = []
        for row in rows {
            guard let id = row["id"] as? String, !id.isEmpty,
                  let provider = row["provider"] as? String, !provider.isEmpty else { continue }
            let slug = provider + "/" + id
            guard seen.insert(slug).inserted else { continue }
            let rawName = (row["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let levels = thinkingLevels(for: row)
            var entry = AIProviderModel(id: slug, name: rawName.isEmpty ? slug : rawName, detail: provider,
                                        isDefault: currentProvider == provider && currentID == id,
                                        reasoning: levels, supportsFastMode: false)
            entry.defaultReasoningEffort = defaultThinkingLevel(for: levels)
            entry.usageRate = rate(for: row)
            result.append(entry)
        }
        guard !result.isEmpty else {
            throw MediaError.invalid("Pi no tiene modelos disponibles. Inicia sesión con `pi` o revisa sus credenciales.")
        }
        if !result.contains(where: \.isDefault) { result[0].isDefault = true }
        return result
    }
}

/// One JSONL RPC process for Pi. Commands are correlated by id; extension UI
/// prompts are always declined and no stderr/protocol data is exposed to notes.
final class PiRPCConnection: @unchecked Sendable {
    let executablePath: String
    let arguments: [String]
    let environment: [String: String]
    let directory: URL
    let timeout: TimeInterval
    let process = Process()
    private let input = Pipe()
    private let stdout = Pipe()
    private var buffer = Data()
    private var requestID = 0
    private let lock = NSLock()
    private let terminated = DispatchSemaphore(value: 0)
    private var started = false
    private var cancelled = false
    private var timedOut = false
    private var timer: DispatchSourceTimer?

    init(executablePath: String, arguments: [String], environment: [String: String], directory: URL, timeout: TimeInterval) {
        self.executablePath = executablePath
        self.arguments = arguments
        self.environment = environment
        self.directory = directory
        self.timeout = timeout
    }

    func start() throws {
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = environment
        process.standardInput = input
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [terminated] _ in terminated.signal() }
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { throw CancellationError() }
        do { try process.run() } catch { throw MediaError.invalid("No se pudo iniciar Pi: \(error.localizedDescription)") }
        started = true
        let source = DispatchSource.makeTimerSource(queue: .global())
        source.schedule(deadline: .now() + timeout)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.timedOut = true
            self.lock.unlock()
            self.process.stopProviderHelper()
        }
        source.resume()
        timer = source
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
        try? input.fileHandleForWriting.close()
        process.stopProviderHelper()
    }

    func close() {
        timer?.cancel()
        timer = nil
        try? input.fileHandleForWriting.close()
        if started {
            if terminated.wait(timeout: .now() + 0.8) == .timedOut {
                lock.lock(); cancelled = true; lock.unlock()
                process.stopProviderHelper()
                _ = terminated.wait(timeout: .now() + 1)
            }
        }
        try? stdout.fileHandleForReading.close()
    }

    private func checkStopped() throws {
        lock.lock()
        let stopped = cancelled, expired = timedOut
        lock.unlock()
        if expired { throw MediaError.invalid("Pi agotó el tiempo de espera; reintenta explícitamente.") }
        if stopped { throw CancellationError() }
    }

    private func write(_ value: [String: Any]) throws {
        try checkStopped()
        var data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        data.append(10)
        do {
            try input.fileHandleForWriting.write(contentsOf: data)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            try checkStopped()
            throw MediaError.invalid("No se pudo enviar el comando a Pi.")
        }
    }

    func send(_ command: [String: Any]) throws -> String {
        requestID += 1
        let identifier = "palladium-\(requestID)"
        var value = command
        value["id"] = identifier
        try write(value)
        return identifier
    }

    func request(_ command: [String: Any]) throws -> [String: Any] {
        let identifier = try send(command)
        while true {
            let event = try readEvent()
            if try respondToExtensionUI(event) { continue }
            guard event["type"] as? String == "response", event["id"] as? String == identifier else {
                if event["type"] as? String == "tool_execution_start" || event["type"] as? String == "tool_execution_update" || event["type"] as? String == "tool_execution_end" {
                    throw MediaError.invalid("Pi intentó usar herramientas; respuesta rechazada.")
                }
                continue
            }
            guard event["success"] as? Bool == true else {
                throw MediaError.invalid("Pi: " + Self.errorMessage(event["error"]))
            }
            return event["data"] as? [String: Any] ?? [:]
        }
    }

    /// Returns true when the event was an extension UI request and was answered.
    func respondToExtensionUI(_ event: [String: Any]) throws -> Bool {
        guard event["type"] as? String == "extension_ui_request" else { return false }
        if let id = event["id"] {
            _ = try? write(["type": "extension_ui_response", "id": id, "cancelled": true])
        }
        return true
    }

    static func errorMessage(_ value: Any?) -> String {
        let text: String
        if let string = value as? String { text = string }
        else if let object = value as? [String: Any], let message = object["message"] as? String { text = message }
        else { text = "La operación no se completó." }
        return String(text.prefix(500))
    }

    func readEvent() throws -> [String: Any] {
        while true {
            if let newline = buffer.firstIndex(of: 10) {
                var line = buffer[..<newline]
                buffer.removeSubrange(...newline)
                if line.last == 13 { line = line.dropLast() }
                if line.isEmpty { continue }
                // stdout is reserved for JSONL; ignore an unexpected non-JSON line.
                if let event = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] { return event }
                continue
            }
            if buffer.count > 16_000_000 { throw MediaError.invalid("Salida de Pi demasiado grande.") }
            var storage = [UInt8](repeating: 0, count: 16_384)
            let count = Darwin.read(stdout.fileHandleForReading.fileDescriptor, &storage, storage.count)
            if count < 0, errno == EINTR { continue }
            if count <= 0 {
                try checkStopped()
                throw MediaError.invalid("Pi cerró la conexión o no pudo iniciar la sesión. Revisa la instalación y el inicio de sesión.")
            }
            buffer.append(Data(storage.prefix(count)))
        }
    }
}

struct PiStreamDecoder {
    let model: String
    let contextWindow: Int?
    private(set) var output = ""
    private(set) var usage: ProviderTokenUsage?
    private(set) var context: NotebookNativeContext?
    private(set) var finished = false
    private var failure: String?
    private var response = NotebookResponseStream()
    private var thinking: [Int: String] = [:]
    private var reportedThinking: [Int: Int] = [:]
    private var streamsText = false

    init(model: String, contextWindow: Int?) {
        self.model = model
        self.contextWindow = contextWindow
    }

    private static func count(_ value: Any?) -> Int {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return 0 }
        return max(0, number.intValue)
    }

    mutating func accept(_ event: [String: Any], yield: (NotebookProviderProgress) -> Void) throws {
        guard let type = event["type"] as? String else { return }
        switch type {
        case "agent_start":
            yield(.init(id: "provider-start", title: "Pensando…", kind: .reasoning))
        case "message_start":
            if let message = event["message"] as? [String: Any], message["role"] as? String == "assistant" { streamsText = false }
        case "message_update":
            guard let update = event["assistantMessageEvent"] as? [String: Any], let kind = update["type"] as? String else { return }
            let index = update["contentIndex"] as? Int ?? 0
            switch kind {
            case "thinking_start":
                thinking[index] = ""
                reportedThinking[index] = 0
            case "thinking_delta":
                let text = String(((thinking[index] ?? "") + (update["delta"] as? String ?? "")).prefix(12_000))
                thinking[index] = text
                if text.count - (reportedThinking[index] ?? 0) >= 60 {
                    reportedThinking[index] = text.count
                    yield(.init(id: "thought-\(index)", title: "Pensando…", detail: text, kind: .reasoning))
                }
            case "thinking_end":
                let text = String((update["content"] as? String ?? thinking[index] ?? "").prefix(12_000))
                if text.count > (reportedThinking[index] ?? 0), !text.isEmpty {
                    reportedThinking[index] = text.count
                    yield(.init(id: "thought-\(index)", title: "Pensando…", detail: text, kind: .reasoning))
                }
                thinking[index] = nil
            case "text_start":
                response = NotebookResponseStream()
                streamsText = false
            case "text_delta":
                let delta = update["delta"] as? String ?? ""
                if let progress = response.accept(delta) { yield(progress) }
                else if !streamsText {
                    streamsText = true
                    yield(.init(id: "provider-response", title: "Redactando respuesta…"))
                }
            case "text_end":
                break
            case "toolcall_start", "toolcall_delta", "toolcall_end":
                throw MediaError.invalid("Pi intentó usar herramientas; respuesta rechazada.")
            case "error":
                if let reason = update["reason"] as? String, !reason.isEmpty { failure = String(reason.prefix(500)) }
            default:
                break
            }
        case "tool_execution_start", "tool_execution_update", "tool_execution_end":
            throw MediaError.invalid("Pi intentó usar herramientas; respuesta rechazada.")
        case "message_end":
            guard let message = event["message"] as? [String: Any], message["role"] as? String == "assistant" else { return }
            let stop = message["stopReason"] as? String ?? ""
            if stop == "error" {
                failure = String((message["errorMessage"] as? String ?? "Pi no pudo completar la respuesta.").prefix(500))
                return
            }
            if stop == "aborted" { throw MediaError.invalid("Pi detuvo la respuesta antes de terminar.") }
            if stop == "length" { throw MediaError.invalid("La respuesta de Pi excedió el límite de salida; revisa la petición sin aplicar cambios.") }
            if stop == "toolUse" { throw MediaError.invalid("Pi intentó usar herramientas; respuesta rechazada.") }
            guard stop == "stop" || stop == "endTurn" || stop.isEmpty else {
                throw MediaError.invalid("Pi terminó con un estado no admitido (\(stop.prefix(40))); respuesta rechazada.")
            }
            var text = ""
            if let blocks = message["content"] as? [[String: Any]] {
                for block in blocks {
                    switch block["type"] as? String {
                    case "text": text += block["text"] as? String ?? ""
                    case "thinking": break
                    case "toolCall": throw MediaError.invalid("Pi intentó usar herramientas; respuesta rechazada.")
                    default: break
                    }
                }
            } else if let value = message["content"] as? String {
                text = value
            }
            output = text
            failure = nil
            if let raw = message["usage"] as? [String: Any] {
                let input = Self.count(raw["input"])
                let cached = Self.count(raw["cacheRead"])
                let write = Self.count(raw["cacheWrite"])
                let outputTokens = Self.count(raw["output"])
                let cost = (raw["cost"] as? [String: Any]).flatMap { ($0["total"] as? NSNumber)?.doubleValue }
                let value = ProviderTokenUsage(model: model, input: input, cachedInput: cached, cacheWrite: write, output: outputTokens, reportedCost: cost)
                usage = value
                let used = value.input + value.cachedInput + value.cacheWrite + value.output
                if used > 0 {
                    let context = NotebookNativeContext(usedTokens: used, maxTokens: contextWindow, model: model)
                    self.context = context
                    yield(.init(id: "native-context", title: "", context: context))
                }
            }
        case "agent_settled":
            if event["aborted"] as? Bool == true { throw MediaError.invalid("Pi detuvo la respuesta antes de terminar.") }
            finished = true
            if let failure { throw MediaError.invalid("Pi: " + failure) }
            guard !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw MediaError.invalid("Pi no devolvió una respuesta completa.")
            }
            yield(.init(id: "provider-finished", title: "Comprobando respuesta…", context: context))
        default:
            break
        }
    }
}

public struct PiTextTransport: Sendable {
    let store: LocalMediaStore
    let configuration: AIProviderConfiguration
    var secret: ProviderEnvironment.SecretReader = { try ProviderSecrets.read($0, $1) }

    static let requiredFlags = ["--mode", "--no-session", "--no-tools", "--no-mcp", "--no-skills", "--no-prompt-templates", "--no-context-files", "--no-approve", "--system-prompt"]

    static func version(from output: String) -> String? {
        output.split(whereSeparator: { $0.isWhitespace }).map(String.init).first {
            $0.range(of: #"^\d+\.\d+\.\d+"#, options: .regularExpression) != nil
        }
    }

    static func thinking(_ effort: String) -> String {
        switch effort {
        case "none", "off": return "off"
        case "ultra": return "max"
        default: return effort
        }
    }

    static func environment(_ configuration: AIProviderConfiguration, inherited: [String: String] = ProcessInfo.processInfo.environment,
                            secret: ProviderEnvironment.SecretReader = { try ProviderSecrets.read($0, $1) }) throws -> [String: String] {
        var environment = inherited
        var paths = (environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        let home = FileManager.default.homeDirectoryForCurrentUser
        var candidates = ["/opt/homebrew/bin", "/usr/local/bin", home.appendingPathComponent(".local/bin").path, home.appendingPathComponent(".bun/bin").path]
        let opt = URL(fileURLWithPath: "/opt/homebrew/opt", isDirectory: true)
        if let entries = try? FileManager.default.contentsOfDirectory(at: opt, includingPropertiesForKeys: nil) {
            for entry in entries where entry.lastPathComponent == "node" || entry.lastPathComponent.hasPrefix("node@") {
                candidates.append(entry.appendingPathComponent("bin").path)
            }
        }
        for path in candidates where !paths.contains(path) { paths.append(path) }
        environment["PATH"] = paths.joined(separator: ":")
        for name in Array(environment.keys) where name.hasPrefix("PI_") || name.hasPrefix("T3_PI_") || name.hasPrefix("T3CODE_") {
            environment.removeValue(forKey: name)
        }
        try ProviderEnvironment.apply(configuration, to: &environment, secret: secret)
        if !configuration.homePath.isEmpty { environment["PI_CODING_AGENT_DIR"] = configuration.homePath }
        return environment
    }

    /// Arguments Palladium controls on every Pi invocation; the caller's own
    /// launch options have already been restricted by ProviderLaunchArguments.
    static func arguments(_ configuration: AIProviderConfiguration, offline: Bool = false) throws -> [String] {
        var arguments = ["--mode", "rpc", "--no-session", "--no-tools", "--no-mcp", "--no-skills", "--no-prompt-templates", "--no-context-files", "--no-approve"]
        arguments += try ProviderLaunchArguments.resolve(configuration)
        if offline, !arguments.contains("--offline") { arguments.append("--offline") }
        return arguments
    }

    static func systemPrompt(_ instructions: String, schema: [String: Any]?) -> String {
        var text = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if let schema, !schema.isEmpty, JSONSerialization.isValidJSONObject(schema),
           let data = try? JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys]),
           let json = String(data: data, encoding: .utf8) {
            text += (text.isEmpty ? "" : "\n\n") + "Return only one JSON value matching this schema; do not include prose or markdown fences.\n" + json
        }
        return text
    }

    private func runSimple(_ arguments: [String], timeout: TimeInterval) async throws -> String {
        let directory = try NotesProviderTransport(store: store).temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let command = NotesProcess(timeoutInterval: timeout)
        command.process.executableURL = URL(fileURLWithPath: configuration.executablePath)
        command.process.arguments = arguments
        command.process.currentDirectoryURL = directory
        command.process.environment = try Self.environment(configuration, secret: secret)
        command.process.standardInput = FileHandle.nullDevice
        return try await withTaskCancellationHandler {
            String(decoding: try await Task.detached { try command.run() }.value, as: UTF8.self)
        } onCancel: { command.cancel() }
    }

    private func requireExecutable() throws {
        guard FileManager.default.isExecutableFile(atPath: configuration.executablePath) else {
            throw MediaError.invalid("No se encuentra el ejecutable de Pi. Selecciona una instalación existente; Palladium no instala proveedores.")
        }
    }

    public func diagnose() async throws -> AIProviderDiagnostic {
        try configuration.validate()
        try requireExecutable()
        let versionOutput = try await runSimple(["--version"], timeout: ProviderRequestLimits.diagnostic)
        guard let version = Self.version(from: versionOutput) else {
            throw MediaError.invalid("El ejecutable no identifica una instalación de Pi.")
        }
        let help = try await runSimple(["--help"], timeout: ProviderRequestLimits.diagnostic)
        guard Self.requiredFlags.allSatisfy(help.contains) else {
            throw MediaError.invalid("Pi no ofrece el transporte RPC aislado requerido. Actualiza Pi en Preferencias.")
        }
        return .init(message: "Pi \(version) · RPC JSON disponible · no comprueba login ni envía texto", version: version)
    }

    public func models() async throws -> [AIProviderModel] {
        try configuration.validate()
        try requireExecutable()
        let directory = try NotesProviderTransport(store: store).temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let connection = PiRPCConnection(executablePath: configuration.executablePath,
                                         arguments: try Self.arguments(configuration, offline: true),
                                         environment: try Self.environment(configuration, secret: secret),
                                         directory: directory, timeout: ProviderRequestLimits.diagnostic)
        return try await withTaskCancellationHandler {
            try await Task.detached {
                defer { connection.close() }
                try connection.start()
                let data = try connection.request(["type": "get_available_models"])
                var state = try connection.request(["type": "get_state"])
                // Some user extensions register their models asynchronously at
                // startup; re-read the active model after the inventory request
                // so the default marker matches the real account default.
                if Self.currentModel(state) == nil {
                    state = try connection.request(["type": "get_state"])
                }
                return try PiModelCatalog.models(state: state, data: data)
            }.value
        } onCancel: { connection.cancel() }
    }

    static func contextWindow(_ model: [String: Any]?) -> Int? {
        guard let value = model?["contextWindow"] as? NSNumber else { return nil }
        let count = value.intValue
        return count > 0 ? count : nil
    }

    static func currentModel(_ state: [String: Any]) -> (provider: String, id: String)? {
        guard let model = state["model"] as? [String: Any],
              let provider = model["provider"] as? String, provider != "unknown",
              let id = model["id"] as? String, id != "unknown" else { return nil }
        return (provider, id)
    }

    static func modelName(_ state: [String: Any], fallback: String) -> String {
        guard let current = currentModel(state) else { return fallback }
        return current.provider + "/" + current.id
    }

    public func send(_ batch: AIBatch, checked: @escaping @Sendable () async -> Void = {}) async throws -> AIBatch {
        let prompt = String(decoding: try OpenRouterHarness.payload(batch), as: UTF8.self)
        let text = try await generate(prompt, schema: NotesProviderTransport.responseSchema, instructions: OpenRouterHarness.systemPrompt, checked: checked)
        var result = batch
        result.decisions = try OpenRouterHarness.decodeResponse(text, for: batch)
        result.stage = .ready; result.error = nil; result.reportedCost = nil
        return result
    }

    public func generate(_ prompt: String, schema: [String: Any] = [:], instructions: String = "", images: [NotebookInputImage] = [],
                         checked: @escaping @Sendable () async -> Void = {},
                         usage: @escaping @Sendable (ProviderTokenUsage) -> Void = { _ in },
                         progress: @escaping @Sendable (NotebookProviderProgress) async -> Void = { _ in }) async throws -> String {
        try configuration.validateSending()
        try requireExecutable()
        let directory = try NotesProviderTransport(store: store).temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var arguments = try Self.arguments(configuration)
        let promptText = Self.systemPrompt(instructions, schema: schema)
        if !promptText.isEmpty {
            let file = directory.appendingPathComponent("instructions.txt")
            try Data(promptText.utf8).write(to: file, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            arguments += ["--system-prompt", file.path]
        }
        let connection = PiRPCConnection(executablePath: configuration.executablePath,
                                         arguments: arguments,
                                         environment: try Self.environment(configuration, secret: secret),
                                         directory: directory, timeout: ProviderRequestLimits.generation)
        let events = AsyncStream<NotebookProviderProgress>.makeStream()
        return try await withTaskCancellationHandler {
            let worker = Task.detached {
                defer { connection.close(); events.continuation.finish() }
                try connection.start()
                _ = try? connection.request(["type": "set_auto_compaction", "enabled": false])
                if configuration.model != "default" {
                    let parts = configuration.model.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                    guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
                        throw MediaError.invalid("El modelo de Pi debe usar el formato proveedor/modelo.")
                    }
                    _ = try connection.request(["type": "set_model", "provider": parts[0], "modelId": parts[1]])
                }
                if let effort = configuration.reasoningEffort {
                    _ = try connection.request(["type": "set_thinking_level", "level": Self.thinking(effort)])
                }
                let state = try connection.request(["type": "get_state"])
                let model = Self.modelName(state, fallback: configuration.model)
                var decoder = PiStreamDecoder(model: model, contextWindow: Self.contextWindow(state["model"] as? [String: Any]))
                await checked()
                var command: [String: Any] = ["type": "prompt", "message": prompt]
                if !images.isEmpty {
                    command["images"] = images.map { ["type": "image", "data": $0.data.base64EncodedString(), "mimeType": "image/png"] }
                }
                let promptID = try connection.send(command)
                var acknowledged = false
                while !decoder.finished {
                    let event = try connection.readEvent()
                    if try connection.respondToExtensionUI(event) { continue }
                    if event["type"] as? String == "response", event["id"] as? String == promptID {
                        guard event["success"] as? Bool == true else {
                            throw MediaError.invalid("Pi: " + PiRPCConnection.errorMessage(event["error"]))
                        }
                        acknowledged = true
                        if let data = event["data"] as? [String: Any], data["disposition"] as? String == "handled" {
                            throw MediaError.invalid("Pi no procesó la petición como un mensaje normal.")
                        }
                        continue
                    }
                    try decoder.accept(event) { events.continuation.yield($0) }
                }
                guard acknowledged || decoder.finished else {
                    throw MediaError.invalid("Pi no confirmó la petición.")
                }
                try Task.checkCancellation()
                if let value = decoder.usage { usage(value) }
                let text = decoder.output.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.hasPrefix("```"), text.hasSuffix("```"), let first = text.firstIndex(of: "\n") {
                    return String(text[text.index(after: first)...].dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                return text
            }
            for await update in events.stream { await progress(update) }
            return try await worker.value
        } onCancel: { connection.cancel() }
    }
}
