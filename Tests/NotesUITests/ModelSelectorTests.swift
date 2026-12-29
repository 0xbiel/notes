import XCTest
import SwiftUI
import LectureCore
@testable import Notes

final class ModelSelectorTests: XCTestCase {
    private static let wide = ["low", "medium", "high", "xhigh", "max"]

    private func makeModel(_ id: String, _ name: String, reasoning: [String] = [], fast: Bool? = nil, defaultEffort: String? = nil, isDefault: Bool = false) -> AIProviderModel {
        var value = AIProviderModel(id: id, name: name, isDefault: isDefault, reasoning: reasoning, supportsFastMode: fast)
        value.defaultReasoningEffort = defaultEffort
        return value
    }

    @MainActor private func environment() throws -> (Workbench, URL) {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".test-workspaces/ModelSelector-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("copied-course"), withIntermediateDirectories: true)
        try Data("# Inicio\n\nNota inventada.\n".utf8).write(to: root.appendingPathComponent("copied-course/Inicio.md"))
        try JSONSerialization.data(withJSONObject: ["originalRoot": root.appendingPathComponent("original").path]).write(to: root.appendingPathComponent("original-hashes.json"))
        let model = Workbench(workspaceRoot: root)
        XCTAssertNil(model.errorText)
        return (model, root)
    }

    @MainActor private func populatedPreferences(_ workbench: Workbench) throws -> (ProviderPreferencesModel, AIController) {
        let claude = [
            makeModel("claude-fable-5-1", "Claude Fable 5.1", reasoning: Self.wide, fast: false, defaultEffort: "medium", isDefault: true),
            makeModel("claude-opus-5-5", "Claude Opus 5.5", reasoning: Self.wide, fast: true, defaultEffort: "medium"),
            makeModel("claude-sonnet-5-5", "Claude Sonnet 5.5", reasoning: Self.wide, fast: false, defaultEffort: "high")
        ]
        let codex = [
            makeModel("gpt-6.2-sol", "GPT-6.2-Sol", reasoning: Self.wide + ["ultra"], fast: true, defaultEffort: "low", isDefault: true),
            makeModel("gpt-6.2-astra", "GPT-6.2-Astra", reasoning: Self.wide + ["ultra"], fast: true, defaultEffort: "low")
        ]
        let openCode = [makeModel("openrouter/openrouter/free", "OpenRouter Free", isDefault: true)]
        let ai = try AIController(workspace: XCTUnwrap(workbench.workspace), editor: XCTUnwrap(workbench.editor), catalogFetch: { configuration in
            switch configuration.provider {
            case .claudeCode: return claude
            case .codexCLI: return codex
            case .openCode: return openCode
            case .antigravity, .pi: return []
            }
        })
        let preferences = ProviderPreferencesModel(ai: ai)
        preferences.draft.selectedProvider = .claudeCode
        preferences.draft.claudeCode.model = "claude-opus-5-5"
        preferences.draft.claudeCode.accountSendingAllowed = true
        preferences.draft.codexCLI.accountSendingAllowed = true
        preferences.draft.openCode.accountSendingAllowed = true
        preferences.draft.antigravity.accountSendingAllowed = false
        preferences.draft.selected.reasoningEffort = "medium"
        preferences.draft.selected.fastMode = false
        var claudeOptions = AIProviderModelPreferences()
        claudeOptions.favorites = ["claude-opus-5-5"]
        var codexOptions = AIProviderModelPreferences()
        codexOptions.favorites = ["gpt-6.2-sol"]
        preferences.draft.modelPreferences = ["claudeCode": claudeOptions, "codexCLI": codexOptions]
        return (preferences, ai)
    }

    @MainActor private func seedCatalogs(_ preferences: ProviderPreferencesModel, _ ai: AIController) async throws {
        for provider in [NotesAIProvider.claudeCode, .codexCLI, .openCode] {
            _ = try await ai.modelCatalogs.refresh(preferences.draft.configuration(for: provider), force: true)
        }
        XCTAssertEqual(preferences.models(for: .claudeCode).count, 3)
        XCTAssertEqual(preferences.models(for: .codexCLI).count, 2)
        XCTAssertEqual(preferences.models(for: .openCode).count, 1)
    }

    @MainActor func testPricingAndReasoningLabelsUseRealModelData() {
        let rate = ProviderModelRate(input: 4, output: 20)
        XCTAssertEqual(ModelPricingInfo.pair(rate), "$4 / $20")
        XCTAssertEqual(ModelPricingInfo.price(0.75), "$0.75")
        XCTAssertEqual(ModelPricingInfo.price(0.1), "$0.10")
        XCTAssertEqual(ModelPricingInfo.price(3.75), "$3.75")
        XCTAssertEqual(ModelPricingInfo.price(10), "$10")
        XCTAssertTrue(ModelPricingInfo.isFree(provider: .openCode, rate: nil))
        XCTAssertTrue(ModelPricingInfo.isFree(provider: .claudeCode, rate: ProviderModelRate(input: 0, output: 0)))
        XCTAssertFalse(ModelPricingInfo.isFree(provider: .claudeCode, rate: rate))
        XCTAssertFalse(ModelPricingInfo.isFree(provider: .claudeCode, rate: nil))
        XCTAssertEqual(ReasoningLevelText.stops(["low", "medium", "high"]), ["low", "medium", "high"])
        XCTAssertEqual(ReasoningLevelText.stops(["auto", "low", "low"]), ["low"])
        XCTAssertEqual(ReasoningLevelText.defaultLevel(levels: ["low", "medium", "high"], preferred: "medium"), "medium")
        XCTAssertEqual(ReasoningLevelText.defaultLevel(levels: ["low", "medium", "high"], preferred: "max"), "low")
        XCTAssertEqual(ReasoningLevelText.label("medium", language: "en"), "Medium")
        XCTAssertEqual(ReasoningLevelText.label("xhigh", language: "en"), "Extra High")
        XCTAssertEqual(ReasoningLevelText.label("medium", language: "es"), "Medio")
    }

    @MainActor func testFavoritesReasoningAndFastModeFollowRealCapabilities() async throws {
        let (model, root) = try environment()
        defer { model.media?.shutdown(); model.ai?.stop(); try? FileManager.default.removeItem(at: root) }
        let (preferences, ai) = try populatedPreferences(model)
        defer { ai.stop() }
        try await seedCatalogs(preferences, ai)

        XCTAssertEqual(preferences.selectedModel?.id, "claude-opus-5-5")
        XCTAssertNotNil(preferences.reasoningModel)
        XCTAssertNotNil(preferences.fastModeSelection)
        XCTAssertEqual(ModelPricingInfo.rate(for: "claude-opus-5-5", rates: preferences.usageRates), ProviderModelRate(input: 4, cachedInput: 0.2, cacheWrite: 5, output: 20))
        XCTAssertNil(ModelPricingInfo.rate(for: "openrouter/openrouter/free", rates: preferences.usageRates))

        preferences.favorite("claude-opus-5-5", provider: .claudeCode)
        XCTAssertEqual(preferences.draft.modelPreferences?["claudeCode"]?.favorites, [])
        preferences.favorite("claude-sonnet-5-5", provider: .claudeCode)
        XCTAssertEqual(preferences.draft.modelPreferences?["claudeCode"]?.favorites, ["claude-sonnet-5-5"])

        preferences.draft.selected.reasoningEffort = "high"
        preferences.draft.selected.fastMode = true
        XCTAssertEqual(preferences.reasoningSelection.wrappedValue, "high")
        XCTAssertEqual(preferences.fastModeSelection?.wrappedValue, true)
        preferences.reasoningSelection.wrappedValue = "auto"
        XCTAssertNil(preferences.draft.selected.reasoningEffort)
        preferences.reasoningSelection.wrappedValue = "low"
        XCTAssertEqual(preferences.draft.selected.reasoningEffort, "low")

        preferences.selectModel("claude-fable-5-1")
        XCTAssertEqual(preferences.draft.selected.model, "claude-fable-5-1")
        XCTAssertNil(preferences.draft.selected.reasoningEffort)
        XCTAssertEqual(preferences.reasoningSelection.wrappedValue, "medium")
        preferences.reasoningSelection.wrappedValue = "medium"
        XCTAssertNil(preferences.draft.selected.reasoningEffort)
        preferences.reasoningSelection.wrappedValue = "high"
        XCTAssertEqual(preferences.draft.selected.reasoningEffort, "high")
        XCTAssertEqual(preferences.draft.selected.fastMode, false)
        XCTAssertNil(preferences.fastModeSelection)
        XCTAssertNotNil(preferences.reasoningModel)
    }

    @MainActor func testReselectingTheActiveModelPreservesChoicesAndMissingFavoritesLeaveNoRanksGap() async throws {
        let (model, root) = try environment()
        defer { model.media?.shutdown(); model.ai?.stop(); try? FileManager.default.removeItem(at: root) }
        let (preferences, ai) = try populatedPreferences(model)
        defer { ai.stop() }
        try await seedCatalogs(preferences, ai)

        preferences.draft.selected.reasoningEffort = "high"
        preferences.draft.selected.fastMode = true
        preferences.selectModel("claude-opus-5-5", provider: .claudeCode)
        XCTAssertEqual(preferences.draft.selected.reasoningEffort, "high")
        XCTAssertEqual(preferences.draft.selected.fastMode, true)
        preferences.selectModel("claude-sonnet-5-5", provider: .claudeCode)
        XCTAssertEqual(preferences.draft.selected.model, "claude-sonnet-5-5")
        XCTAssertNil(preferences.draft.selected.reasoningEffort)
        XCTAssertEqual(preferences.draft.selected.fastMode, false)

        var claudeOptions = AIProviderModelPreferences()
        claudeOptions.favorites = ["removed-model", "claude-opus-5-5", "claude-sonnet-5-5"]
        preferences.draft.modelPreferences?["claudeCode"] = claudeOptions
        let selector = AIModelSelectorPopover(preferences: preferences, onSelect: {}, manageProviders: {})
        let ranks = selector.entries.filter(\.favorite).compactMap(\.rank).sorted()
        XCTAssertEqual(ranks, [1, 2, 3])
        let claudeRanks = selector.entries.filter { $0.provider == .claudeCode && $0.favorite }.compactMap(\.rank).sorted()
        XCTAssertEqual(claudeRanks, [2, 3])

        preferences.draft.selectedProvider = .claudeCode
        preferences.draft.claudeCode.executablePath = "/Users/example/Library/Application Support/CLIProxyAPI/claude-proxy"
        XCTAssertEqual(preferences.catalogRefreshInterval, ProviderCatalogStore.proxyRefreshInterval)
        preferences.draft.claudeCode.executablePath = "/usr/local/bin/claude"
        XCTAssertEqual(preferences.catalogRefreshInterval, ProviderCatalogStore.refreshInterval)
    }

    /// Set NOTES_MODEL_SELECTOR_SCREENSHOT to a directory to keep the renders.
    @MainActor func testModelSelectorPopoverRendersInBothAppearances() async throws {
        let (model, root) = try environment()
        defer { model.media?.shutdown(); model.ai?.stop(); try? FileManager.default.removeItem(at: root) }
        let (preferences, ai) = try populatedPreferences(model)
        defer { ai.stop() }
        try await seedCatalogs(preferences, ai)
        let output = ProcessInfo.processInfo.environment["NOTES_MODEL_SELECTOR_SCREENSHOT"].map { URL(fileURLWithPath: $0) }
        let previousLanguage = UserDefaults.standard.string(forKey: "notes.language")
        UserDefaults.standard.set("en", forKey: "notes.language")
        defer { UserDefaults.standard.set(previousLanguage, forKey: "notes.language") }
        for dark in [true, false] {
            let host = NSHostingView(rootView: AIModelSelectorPopover(preferences: preferences, onSelect: {}, manageProviders: {})
                .environment(\.colorScheme, dark ? .dark : .light)
                .environment(\.locale, Locale(identifier: "en_US")))
            host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let size = host.fittingSize
            XCTAssertEqual(size.width, 666, accuracy: 2)
            XCTAssertEqual(size.height, 376, accuracy: 2)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            if let output {
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent(dark ? "model-selector-dark.png" : "model-selector-light.png"))
            }
        }
        preferences.draft.selected.reasoningEffort = "high"
        preferences.draft.selected.fastMode = true
        for dark in [true, false] {
            let host = NSHostingView(rootView: AIModelSelector(preferences: preferences, manageProviders: {})
                .environment(\.colorScheme, dark ? .dark : .light)
                .padding(8)
                .background(ModelSelectorPalette(dark ? .dark : .light).popover))
            host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.width, 100)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            if let output {
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent(dark ? "model-button-dark.png" : "model-button-light.png"))
            }
        }
    }
}
