import SwiftUI
import LectureCore

/// Shows the model's supported reasoning levels; an unset effort follows the catalog default.
struct AIReasoningSelector: View {
    let levels: [String]
    var modelName: String? = nil
    var modelID: String? = nil
    var modelRate: ProviderModelRate? = nil
    var provider: NotesAIProvider? = nil
    var providerAccent: String? = nil
    var rates: [String: ProviderModelRate] = ProviderUsagePricing.builtIn
    var defaultReasoning: String? = nil
    var fastMode: Binding<Bool>? = nil
    @Binding var selection: String

    @State private var presented = false
    @AppStorage("notes.language") private var language = "es"
    @AppStorage("notes.accent") private var accent = ""
    @Environment(\.colorScheme) private var colorScheme

    private var color: Color { NotebookAccent.color(accent) }
    private var fast: Bool { fastMode?.wrappedValue == true }
    private var title: String { language == "en" ? "Reasoning" : "Razonamiento" }
    private var palette: ModelSelectorPalette { .init(colorScheme, accent: accent) }
    private var rate: ProviderModelRate? {
        if let modelRate { return modelRate }
        guard let modelID else { return nil }
        return ModelPricingInfo.rate(for: modelID, rates: rates)
    }
    private var isFree: Bool {
        guard let provider else { return false }
        return ModelPricingInfo.isFree(provider: provider, rate: rate)
    }

    var body: some View {
        Button { presented.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: fast ? "bolt.fill" : "brain").foregroundStyle(color)
                Text(ReasoningLevelText.label(selection, language: language))
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
            }.font(.callout).padding(.horizontal, 9).frame(height: 34)
                .modifier(NotebookSolidControlSurface())
        }.buttonStyle(.plain).accessibilityLabel(title)
            .accessibilityValue(ReasoningLevelText.label(selection, language: language) + (fast ? " · Fast" : ""))
            .background(TransparentPopoverPresenter(isPresented: $presented) {
                ModelDetailCard(
                    provider: provider,
                    modelName: modelName ?? title,
                    reasoningLevels: levels,
                    rate: rate,
                    isFree: isFree,
                    reasoning: $selection,
                    fastMode: fastMode,
                    accent: providerAccent,
                    defaultReasoning: defaultReasoning
                )
                .frame(width: 292)
                .background(palette.card, in: RoundedRectangle(cornerRadius: ModelSelectorMetrics.cardRadius, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: ModelSelectorMetrics.cardRadius, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
                .shadow(color: .black.opacity(palette.dark ? 0.45 : 0.16), radius: 22, y: 10)
                .onExitCommand { presented = false }
            })
    }
}
