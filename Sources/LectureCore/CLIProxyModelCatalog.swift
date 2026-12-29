import Foundation

/// Reads Claude's model list from a local CLIProxyAPI proxy when Palladium is
/// configured with its managed `claude-proxy` launcher. Only the local client
/// key is read (in memory, never stored or logged) and sent to a loopback URL;
/// OAuth auth files and management credentials are never touched.
public enum CLIProxyModelCatalog {
    struct Connection: Sendable, Equatable {
        let baseURL: URL
        let token: String
    }

    /// True only for the managed launcher used to run Claude through the local
    /// CLIProxyAPI service, not for a plain `claude` executable.
    public static func isClaudeProxyLauncher(_ executablePath: String) -> Bool {
        let wrapper = URL(fileURLWithPath: executablePath)
        return wrapper.pathComponents.contains("CLIProxyAPI") && wrapper.lastPathComponent == "claude-proxy"
    }

    static func connection(_ configuration: AIProviderConfiguration) -> Connection? {
        guard configuration.provider == .claudeCode else { return nil }
        guard isClaudeProxyLauncher(configuration.executablePath) else { return nil }
        let wrapper = URL(fileURLWithPath: configuration.executablePath)
        let script = (try? String(contentsOf: wrapper, encoding: .utf8)) ?? ""
        let base = baseURL(from: script) ?? URL(string: "http://127.0.0.1:8317")!
        guard let scheme = base.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = base.host?.lowercased(), ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host),
              base.user == nil, base.password == nil, base.query == nil, base.fragment == nil else { return nil }
        let keyURL = tokenPath(from: script) ?? wrapper.deletingLastPathComponent().appendingPathComponent("client-key")
        guard let raw = try? String(contentsOf: keyURL, encoding: .utf8) else { return nil }
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, token.count <= 4096, !token.contains(where: \.isNewline) else { return nil }
        return Connection(baseURL: base, token: token)
    }

    static func baseURL(from script: String) -> URL? {
        let pattern = #"ANTHROPIC_BASE_URL=['"]?([^'"\s]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: script, range: NSRange(script.startIndex..., in: script)),
              let range = Range(match.range(at: 1), in: script) else { return nil }
        return URL(string: String(script[range]))
    }

    static func tokenPath(from script: String) -> URL? {
        let patterns = [
            #"ANTHROPIC_AUTH_TOKEN=.*?(?:cat|<)\s+['"]([^'"]+)['"]"#,
            #"ANTHROPIC_AUTH_TOKEN=.*?(?:cat|<)\s+([^'"\s)]+)"#
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: script, range: NSRange(script.startIndex..., in: script)),
                  let range = Range(match.range(at: 1), in: script) else { continue }
            return URL(fileURLWithPath: String(script[range]))
        }
        return nil
    }

    public static func fetchClaudeModels(_ configuration: AIProviderConfiguration, session: URLSession? = nil) async throws -> [ClaudeProxyModel]? {
        guard let connection = connection(configuration) else { return nil }
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 5
        settings.timeoutIntervalForResource = 8
        settings.httpShouldSetCookies = false
        settings.urlCache = nil
        let client = session ?? URLSession(configuration: settings)
        defer { if session == nil { client.finishTasksAndInvalidate() } }
        var request = URLRequest(url: connection.baseURL.appendingPathComponent("v1/models"))
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(connection.token, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        // Never follow a redirect: the local client key must only be sent to
        // the validated loopback origin, never to a redirected destination.
        let (data, response) = try await client.data(for: request, delegate: CLIProxyNoRedirects())
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 2_000_000 else {
            throw MediaError.invalid("CLIProxyAPI no devolvió el catálogo de modelos.")
        }
        return try parse(data)
    }

    static func parse(_ data: Data) throws -> [ClaudeProxyModel] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = object["data"] as? [[String: Any]] else {
            throw MediaError.invalid("Catálogo de CLIProxyAPI inválido.")
        }
        var result: [ClaudeProxyModel] = []
        var seen = Set<String>()
        for row in rows {
            guard let id = row["id"] as? String, !id.isEmpty else { continue }
            let owner = (row["owned_by"] as? String)?.lowercased()
            // CLIProxy cloaks OpenAI models under claude-fable-5-dd-* IDs while
            // reporting owned_by "openai"; only Anthropic's own models belong here.
            guard owner == "anthropic" || (owner == nil && id.hasPrefix("claude-")) else { continue }
            guard seen.insert(id).inserted else { continue }
            result.append(.init(id: id, displayName: row["display_name"] as? String))
        }
        return result
    }
}

/// Refuses every HTTP redirect for the CLIProxy model list request so the
/// local client key cannot be forwarded outside the validated loopback server.
private final class CLIProxyNoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
