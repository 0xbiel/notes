import Foundation

/// Claude Code has no model-list command, so the catalog is bundled. Adapted
/// from T3 Code's model manifest: a model appears once the installed CLI
/// reaches its minimum version. When Claude runs through CLIProxyAPI, the
/// proxy's `/v1/models` list is merged in so new models appear without an app
/// update.
public struct ClaudeProxyModel: Sendable, Equatable {
    public let id: String
    public let displayName: String?

    public init(id: String, displayName: String? = nil) {
        self.id = id
        self.displayName = displayName
    }
}

public struct ClaudeModel: Sendable {
    public let id: String
    public let name: String
    public var legacy = false
    public var minimumVersion: String? = nil
    public var efforts: [String] = []
    public var defaultEffort: String? = nil
    public var fastMode = false
    /// Effort names the CLI spells differently for this model.
    public var effortMap: [String: String] = [:]
    public var apiSuffix = ""

    public static let defaultID = "claude-opus-5-6"
    private static let wide = ["low", "medium", "high", "xhigh", "max"]
    private static let narrow = ["low", "medium", "high", "max"]
    public static let all: [ClaudeModel] = [
        .init(id: "claude-fable-5-2", name: "Claude Fable 5.2", minimumVersion: "2.1.321", efforts: wide, defaultEffort: "medium", fastMode: true),
        .init(id: "claude-opus-5-6", name: "Claude Opus 5.6", efforts: wide, defaultEffort: "medium"),
        .init(id: "claude-sonnet-5-6", name: "Claude Sonnet 5.6", efforts: wide, defaultEffort: "medium"),
        .init(id: "claude-fable-5-1", name: "Claude Fable 5.1", legacy: true, minimumVersion: "2.1.257", efforts: wide, defaultEffort: "medium"),
        .init(id: "claude-opus-5-5", name: "Claude Opus 5.5", minimumVersion: "2.1.280", efforts: wide, defaultEffort: "medium", fastMode: true),
        .init(id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5", minimumVersion: "2.1.284", efforts: wide, defaultEffort: "high"),
        .init(id: "claude-haiku-5-5", name: "Claude Haiku 5.5", minimumVersion: "2.1.293", efforts: wide, defaultEffort: "medium"),
        .init(id: "claude-fable-5", name: "Claude Fable 5", legacy: true, minimumVersion: "2.1.169", efforts: wide, defaultEffort: "medium"),
        .init(id: "claude-opus-5", name: "Claude Opus 5", legacy: true, minimumVersion: "2.1.219", efforts: wide, defaultEffort: "high", fastMode: true),
        .init(id: "claude-opus-4-8", name: "Claude Opus 4.8", legacy: true, minimumVersion: "2.1.154", efforts: wide, defaultEffort: "high", fastMode: true),
        .init(id: "claude-opus-4-7", name: "Claude Opus 4.7", legacy: true, minimumVersion: "2.1.111", efforts: wide, defaultEffort: "xhigh", fastMode: true, effortMap: ["xhigh": "max"]),
        .init(id: "claude-opus-4-6", name: "Claude Opus 4.6", legacy: true, efforts: narrow, defaultEffort: "high", fastMode: true, apiSuffix: "[1m]"),
        .init(id: "claude-opus-4-5", name: "Claude Opus 4.5", legacy: true, efforts: narrow, defaultEffort: "high", fastMode: true),
        .init(id: "claude-sonnet-5", name: "Claude Sonnet 5", legacy: true, efforts: wide, defaultEffort: "high"),
        .init(id: "claude-sonnet-4-6", name: "Claude Sonnet 4.6", legacy: true, efforts: narrow, defaultEffort: "high", effortMap: ["max": "high"]),
        .init(id: "claude-haiku-4-5", name: "Claude Haiku 4.5", legacy: true)
    ]

    public static func supported(by version: String?) -> [ClaudeModel] {
        all.filter { model in
            guard let minimum = model.minimumVersion else { return true }
            guard let version else { return false }
            return version.compare(minimum, options: .numeric) != .orderedAscending
        }
    }

    public static func catalog(version: String?) -> [AIProviderModel] {
        supported(by: version).map(entry(for:))
    }

    static func entry(for model: ClaudeModel) -> AIProviderModel {
        var entry = AIProviderModel(id: model.id, name: model.name, detail: model.legacy ? "Legacy" : "", isDefault: model.id == defaultID, reasoning: model.efforts, supportsFastMode: model.fastMode)
        entry.defaultReasoningEffort = model.defaultEffort
        return entry
    }

    /// Uses the proxy's served Claude list as availability, enriching known
    /// models with bundled metadata. Proxy-only current models get a display
    /// name and the standard Claude levels until their profile is bundled.
    public static func catalog(version: String?, proxy: [ClaudeProxyModel]?) -> [AIProviderModel] {
        guard let proxy, !proxy.isEmpty else { return catalog(version: version) }
        let served = Set(proxy.map(\.id))
        let compatible = Set(supported(by: version).map(\.id))
        var result = all.filter { served.contains($0.id) && compatible.contains($0.id) }.map(entry(for:))
        let known = Set(all.map(\.id))
        for model in proxy where !known.contains(model.id) && !isLegacyAlias(model.id) {
            var entry = AIProviderModel(id: model.id, name: model.displayName ?? displayName(for: model.id), detail: "", isDefault: false, reasoning: wide, supportsFastMode: false)
            entry.defaultReasoningEffort = "medium"
            result.append(entry)
        }
        guard !result.isEmpty else { return catalog(version: version) }
        if !result.contains(where: \.isDefault) { result[0].isDefault = true }
        return result
    }

    static func isLegacyAlias(_ identifier: String) -> Bool {
        identifier.range(of: #"-\d{8}$"#, options: .regularExpression) != nil
            || identifier.hasPrefix("claude-3-") || identifier.hasPrefix("claude-2")
    }

    static func displayName(for identifier: String) -> String {
        let parts = identifier.split(separator: "-").map(String.init)
        guard parts.count >= 2, parts[0].lowercased() == "claude" else { return identifier }
        let family = parts[1].capitalized
        let rest = parts.dropFirst(2)
        return rest.isEmpty ? "Claude " + family : "Claude " + family + " " + rest.joined(separator: ".")
    }

    /// The `--model` and `--effort` values for a configured selection. Custom
    /// and router models pass through unchanged.
    public static func selection(_ configuration: AIProviderConfiguration) -> (model: String?, effort: String?) {
        let known = all.first { $0.id == configuration.model }
        let effort = configuration.reasoningEffort.map { known?.effortMap[$0] ?? $0 }
        if configuration.model == "default" { return (nil, effort) }
        return (configuration.model + (known?.apiSuffix ?? ""), effort)
    }

    /// `claude --version` prints "2.1.296 (Claude Code)".
    public static func version(from output: String) -> String? {
        output.split(whereSeparator: { $0.isWhitespace }).map(String.init).first { $0.range(of: #"^\d+\.\d+\.\d+"#, options: .regularExpression) != nil }
    }
}
