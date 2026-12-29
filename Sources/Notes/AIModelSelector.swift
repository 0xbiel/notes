import SwiftUI
import LectureCore

struct AIModelSelector: View {
    @ObservedObject var preferences: ProviderPreferencesModel
    let manageProviders: () -> Void
    @State private var isPresented = false
    @AppStorage("notes.language") private var language = "es"
    @AppStorage("notes.accent") private var accent = ""

    private var reasoningLabel: String? {
        guard let model = preferences.reasoningModel else { return nil }
        let level: String?
        if let effort = preferences.draft.selected.reasoningEffort, ReasoningLevelText.stops(model.reasoning).contains(effort) {
            level = effort
        } else {
            level = ReasoningLevelText.defaultLevel(levels: model.reasoning, preferred: model.defaultReasoningEffort)
        }
        return level.map { ReasoningLevelText.label($0, language: language) }
    }

    private var fastActive: Bool { preferences.fastModeSelection?.wrappedValue == true }

    var body: some View {
        Button { isPresented.toggle() } label: {
            HStack(spacing: 7) {
                ProviderLogo(provider: preferences.draft.selectedProvider, size: 17, accent: preferences.draft.selected.accentColor)
                Text(preferences.selectedModel?.name ?? preferences.draft.selected.model).lineLimit(1)
                if let reasoningLabel {
                    Text(reasoningLabel).foregroundStyle(.secondary).lineLimit(1)
                }
                if fastActive {
                    Image(systemName: "bolt.fill").font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(NotebookAccent.color(accent))
                        .accessibilityLabel(language == "en" ? "Fast mode on" : "Modo rápido activado")
                }
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
            }.font(.callout).padding(.horizontal, 10).frame(height: 34)
                .modifier(NotebookSolidControlSurface())
        }.buttonStyle(.plain).accessibilityIdentifier("general.ai.model")
            .accessibilityLabel(language == "en" ? "Choose model and reasoning" : "Elegir modelo y razonamiento")
            .accessibilityValue([preferences.selectedModel?.name ?? preferences.draft.selected.model, reasoningLabel, fastActive ? (language == "en" ? "Fast mode" : "Modo rápido") : nil].compactMap { $0 }.joined(separator: ", "))
            .background(TransparentPopoverPresenter(isPresented: $isPresented) {
                AIModelSelectorPopover(preferences: preferences, onSelect: { isPresented = false }, manageProviders: {
                    isPresented = false; manageProviders()
                })
            })
    }
}

struct AIModelSelectorPopover: View {
    @ObservedObject var preferences: ProviderPreferencesModel
    let onSelect: () -> Void
    let manageProviders: () -> Void

    @State private var query = ""
    @State private var flat = false
    @State private var highlightedID: String?
    @State private var highlightedRow: String?
    @StateObject private var rail = ModelListRailModel()
    @State private var scrollTarget: NotesAIProvider?
    @State private var keyboardScrollTarget: String?
    @FocusState private var searchFocused: Bool
    @AppStorage("notes.language") private var language = "es"
    @AppStorage("notes.accent") private var accent = ""
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Picker order; every provider added to the app appears here.
    private static let providers: [NotesAIProvider] = [.codexCLI, .claudeCode, .openCode, .antigravity, .pi]

    private var palette: ModelSelectorPalette { .init(colorScheme, accent: accent) }
    private func text(_ es: String, _ en: String) -> String { language == "en" ? en : es }
    private func providerName(_ value: NotesAIProvider) -> String {
        let configuration = preferences.draft.configuration(for: value)
        return value == .openCode && configuration.name == value.shortName ? "OpenCode · OpenRouter" : configuration.name
    }
    private func accent(_ value: NotesAIProvider) -> String? { preferences.draft.configuration(for: value).accentColor }

    private var allowedProviders: [NotesAIProvider] {
        Self.providers.filter { preferences.draft.configuration(for: $0).accountSendingAllowed }
    }

    var entries: [SelectorEntry] {
        let rates = preferences.usageRates
        let available = allowedProviders.flatMap { provider -> [SelectorEntry] in
            let options = preferences.draft.modelPreferences?[provider.rawValue] ?? .init()
            return preferences.models(for: provider).filter { !options.hidden.contains($0.id) }.map { model in
                let rate = ModelPricingInfo.rate(for: model, rates: rates)
                return SelectorEntry(
                    provider: provider,
                    model: model,
                    favorite: options.favorites.contains(model.id),
                    rank: nil,
                    rate: rate,
                    isFree: ModelPricingInfo.isFree(provider: provider, rate: rate)
                )
            }
        }
        // Number only favorites that are actually listed, so a removed model
        // leaves no gaps in the displayed ranks and Cmd+1…9 shortcuts.
        let availableIDs = Set(available.map(\.id))
        var favoriteRank: [String: Int] = [:]
        var rank = 0
        for provider in allowedProviders {
            let options = preferences.draft.modelPreferences?[provider.rawValue] ?? .init()
            for identifier in options.favorites {
                let id = provider.rawValue + "." + identifier
                if availableIDs.contains(id), favoriteRank[id] == nil { rank += 1; favoriteRank[id] = rank }
            }
        }
        return available.map { entry in
            guard let rank = favoriteRank[entry.id] else { return entry }
            return SelectorEntry(provider: entry.provider, model: entry.model, favorite: entry.favorite,
                                 rank: rank, rate: entry.rate, isFree: entry.isFree)
        }
    }

    private var filtered: [SelectorEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return entries }
        return entries.filter { ($0.model.name + " " + $0.model.id + " " + providerName($0.provider)).localizedCaseInsensitiveContains(trimmed) }
    }

    private var favorites: [SelectorEntry] {
        filtered.filter(\.favorite).sorted { ($0.rank ?? .max) < ($1.rank ?? .max) }
    }

    private var featured: [SelectorEntry] {
        filtered.filter(\.isFree)
    }

    private var flatEntries: [SelectorEntry] {
        filtered.sorted { $0.model.name.localizedStandardCompare($1.model.name) == .orderedAscending }
    }

    private var providerSections: [(provider: NotesAIProvider, entries: [SelectorEntry])] {
        allowedProviders.compactMap { provider in
            let list = filtered.filter { $0.provider == provider }
            return list.isEmpty ? nil : (provider, list)
        }
    }

    /// Rows in the order they appear, used for keyboard navigation and the
    /// default highlight. Duplicates between Favorites/Featured and provider
    /// sections collapse to the first occurrence.
    private var navigationEntries: [SelectorEntry] {
        if flat { return flatEntries }
        var seen = Set<String>()
        var result: [SelectorEntry] = []
        for entry in favorites + featured + providerSections.flatMap(\.entries) where seen.insert(entry.id).inserted {
            result.append(entry)
        }
        return result
    }

    private var highlightedEntry: SelectorEntry? {
        let list = navigationEntries
        if let highlightedID, let match = list.first(where: { $0.id == highlightedID }) { return match }
        if let selected = list.first(where: { $0.id == selectedEntryID }) { return selected }
        return list.first
    }

    private var selectedEntryID: String {
        preferences.draft.selectedProvider.rawValue + "." + preferences.draft.selected.model
    }

    private func isSelected(_ entry: SelectorEntry) -> Bool {
        preferences.draft.selectedProvider == entry.provider && preferences.draft.selected.model == entry.model.id
    }

    private func firstRowKey(for id: String) -> String? {
        if favorites.contains(where: { $0.id == id }) { return "favorites." + id }
        if featured.contains(where: { $0.id == id }) { return "featured." + id }
        if flat {
            return flatEntries.contains(where: { $0.id == id }) ? "flat." + id : nil
        }
        if let section = providerSections.first(where: { $0.entries.contains(where: { $0.id == id }) }) {
            return "provider." + section.provider.rawValue + "." + id
        }
        return nil
    }

    private func rowExists(_ key: String?) -> Bool {
        guard let key else { return false }
        if key.hasPrefix("favorites.") { return favorites.contains { "favorites." + $0.id == key } }
        if key.hasPrefix("featured.") { return featured.contains { "featured." + $0.id == key } }
        if key.hasPrefix("flat.") { return flatEntries.contains { "flat." + $0.id == key } }
        return providerSections.contains { section in
            section.entries.contains { "provider." + section.provider.rawValue + "." + $0.id == key }
        }
    }

    private func setHighlight(_ id: String?, row: String? = nil) {
        highlightedID = id
        highlightedRow = row ?? id.flatMap(firstRowKey(for:))
    }

    private func levelText(for entry: SelectorEntry) -> String? {
        let levels = entry.provider.supportsReasoning ? entry.model.reasoning : []
        if isSelected(entry), let effort = preferences.draft.selected.reasoningEffort, ReasoningLevelText.stops(levels).contains(effort) {
            return ReasoningLevelText.label(effort, language: language)
        }
        guard let fallback = ReasoningLevelText.defaultLevel(levels: levels, preferred: entry.model.defaultReasoningEffort) else { return nil }
        return ReasoningLevelText.label(fallback, language: language)
    }

    private var railAvailable: Bool { !flat && providerSections.count > 1 }

    var body: some View {
        HStack(spacing: 8) {
            if railAvailable {
                providerRail
            }
            cardSurface(leftPane.frame(width: 320, height: 376))
            cardSurface(rightPane.frame(width: 292, height: 376))
        }
        .background(NotebookAccentCaret()).tint(NotebookAccent.color(accent))
        .background {
            ForEach(Array(favorites.prefix(9).enumerated()), id: \.element.id) { index, entry in
                Button("") { choose(entry) }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                    .hidden()
            }
        }
        .onAppear {
            rail.configure(providers: providerSections.map(\.provider), flat: flat)
            let initial = filtered.contains { $0.id == selectedEntryID } ? selectedEntryID : navigationEntries.first?.id
            setHighlight(initial)
            searchFocused = true
        }
        .onChange(of: providerSections.map(\.provider)) { _, providers in
            rail.configure(providers: providers, flat: flat)
        }
        .onChange(of: query) { _, _ in
            rail.configure(providers: providerSections.map(\.provider), flat: flat)
            if let highlightedID, filtered.contains(where: { $0.id == highlightedID }) {
                highlightedRow = firstRowKey(for: highlightedID)
                return
            }
            setHighlight(filtered.contains { $0.id == selectedEntryID } ? selectedEntryID : navigationEntries.first?.id)
        }
        .onChange(of: flat) { _, value in
            rail.configure(providers: providerSections.map(\.provider), flat: value)
            if let highlightedID, navigationEntries.contains(where: { $0.id == highlightedID }) {
                highlightedRow = firstRowKey(for: highlightedID)
            }
        }
        .onChange(of: navigationEntries.map(\.id)) { _, ids in
            if let highlightedID, ids.contains(highlightedID) {
                if highlightedRow == nil || !rowExists(highlightedRow) { highlightedRow = firstRowKey(for: highlightedID) }
                return
            }
            setHighlight(ids.contains(selectedEntryID) ? selectedEntryID : ids.first)
        }
        .task { await preferences.loadCatalogs() }
    }

    private var providerRail: some View {
        let active = rail.activeProvider
        let shape = RoundedRectangle(cornerRadius: ModelSelectorMetrics.cardRadius, style: .continuous)
        return ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 4) {
                ForEach(providerSections.map(\.provider)) { provider in
                    Button {
                        scrollTarget = provider
                    } label: {
                        ProviderLogo(provider: provider, size: 17, accent: accent(provider))
                            .frame(width: 28, height: 28)
                            .background(active == provider ? palette.selected : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(alignment: .leading) {
                                if active == provider {
                                    Capsule().fill(palette.accent).frame(width: 2, height: 14).offset(x: -5)
                                }
                            }
                            .frame(width: 34, height: 30)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(providerName(provider))
                    .accessibilityLabel(providerName(provider))
                    .accessibilityIdentifier("general.ai.filter." + provider.rawValue)
                    .accessibilityAddTraits(active == provider ? .isSelected : [])
                }
            }
            .padding(.vertical, 8)
            .frame(width: 38)
        }
        .frame(width: 38, height: 376)
        .background(palette.card)
        .clipShape(shape)
        .overlay(shape.strokeBorder(palette.border, lineWidth: 1))
        .shadow(color: .black.opacity(palette.dark ? 0.38 : 0.14), radius: 18, y: 8)
        .opacity(rail.showsRail ? 1 : 0)
        .offset(x: rail.showsRail ? 0 : -6)
        .allowsHitTesting(rail.showsRail)
        .accessibilityHidden(!rail.showsRail)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: rail.showsRail)
    }

    private func cardSurface<Content: View>(_ content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: ModelSelectorMetrics.cardRadius, style: .continuous)
        return content
            .background(palette.card)
            .clipShape(shape)
            .overlay(shape.strokeBorder(palette.border, lineWidth: 1))
            .shadow(color: .black.opacity(palette.dark ? 0.38 : 0.14), radius: 18, y: 8)
    }

    private var leftPane: some View {
        VStack(spacing: 0) {
            searchRow
            Rectangle().fill(palette.separator).frame(height: 1)
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                Color.clear.frame(height: 0).id("model-list-top")
                if !favorites.isEmpty {
                    sectionHeader(text("Favoritos", "Favorites"))
                    ForEach(favorites) { entry in
                        modelRow(entry, rowID: "favorites." + entry.id, showsPricing: false, showsCheck: false, showsRank: true, showsLevel: true)
                            .id("favorites." + entry.id)
                    }
                    sectionDivider
                }
                if !featured.isEmpty {
                    sectionHeader(text("Destacados", "Featured"))
                    ForEach(featured) { entry in
                        modelRow(entry, rowID: "featured." + entry.id, showsPricing: false)
                            .id("featured." + entry.id)
                    }
                    sectionDivider
                }
                if flat {
                    if !flatEntries.isEmpty {
                        if favorites.isEmpty && featured.isEmpty {
                            sectionHeader(text("Todos los modelos", "All models"))
                        }
                        ForEach(flatEntries) { entry in
                            modelRow(entry, rowID: "flat." + entry.id).id("flat." + entry.id)
                        }
                    }
                } else {
                    ForEach(providerSections, id: \.provider) { section in
                        HStack(spacing: 7) {
                            ProviderLogo(provider: section.provider, size: 15, accent: accent(section.provider))
                            Text(providerName(section.provider))
                                .font(.system(size: 12, weight: .semibold)).foregroundStyle(palette.secondary).lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 16).padding(.top, 11).padding(.bottom, 4)
                        .background(ProviderHeaderAnchor(provider: section.provider, rail: rail))
                        .id(section.provider.rawValue)
                        .accessibilityIdentifier("general.ai.section." + section.provider.rawValue)
                        ForEach(section.entries) { entry in
                            modelRow(entry, rowID: "provider." + entry.provider.rawValue + "." + entry.id).id("provider." + entry.provider.rawValue + "." + entry.id)
                        }
                    }
                }
                if filtered.isEmpty {
                    Text(query.isEmpty
                        ? text("No hay modelos. Actualiza el catálogo en Proveedores.", "No models found. Refresh the catalog in Providers.")
                        : text("No hay modelos coincidentes.", "No matching models."))
                        .font(.system(size: 12)).foregroundStyle(palette.secondary)
                        .multilineTextAlignment(.center).padding(24).frame(maxWidth: .infinity)
                }
                Color.clear.frame(height: 8)
            }
                .background(ScrollMetricsObserver(rail: rail))
                }
                .onChange(of: scrollTarget) { _, target in
                    guard let target else { return }
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                        proxy.scrollTo(target.rawValue, anchor: .top)
                    }
                    scrollTarget = nil
                }
                .onChange(of: query) { _, _ in
                    proxy.scrollTo("model-list-top", anchor: .top)
                }
                .onChange(of: flat) { _, _ in
                    proxy.scrollTo("model-list-top", anchor: .top)
                }
                .onChange(of: keyboardScrollTarget) { _, target in
                    guard let target else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
                        proxy.scrollTo(target, anchor: .center)
                    }
                    keyboardScrollTarget = nil
                }
            }
        }
    }

    private var searchRow: some View {
        HStack(spacing: 8) {
            TextField("", text: $query, prompt: Text(text("Buscar modelos", "Search models")).foregroundStyle(palette.secondary))
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .foregroundStyle(palette.primary)
                .focused($searchFocused)
                .accessibilityIdentifier("general.ai.search")
                .onSubmit { selectHighlighted() }
                .onKeyPress(.downArrow) { moveHighlight(1); return .handled }
                .onKeyPress(.upArrow) { moveHighlight(-1); return .handled }
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(palette.secondary)
                }.buttonStyle(.plain)
                    .accessibilityLabel(text("Limpiar búsqueda", "Clear search"))
            }
            groupingMenu
        }
        .padding(.horizontal, 14).frame(height: 44)
    }

    private var groupingMenu: some View {
        Menu {
            Button { flat = false } label: {
                if flat { Text(text("Por proveedor", "By provider")) }
                else { Label(text("Por proveedor", "By provider"), systemImage: "checkmark") }
            }
            Button { flat = true } label: {
                if flat { Label(text("Todos los modelos", "All models"), systemImage: "checkmark") }
                else { Text(text("Todos los modelos", "All models")) }
            }
            Divider()
            Button(action: manageProviders) {
                Label(text("Gestionar proveedores…", "Manage providers…"), systemImage: "gearshape")
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "square.3.layers.3d").font(.system(size: 11))
                Text(flat ? text("Todos", "All models") : text("Por proveedor", "By provider"))
                    .font(.system(size: 12, weight: .medium)).lineLimit(1)
            }.foregroundStyle(palette.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .tint(palette.secondary)
        .accessibilityLabel(text("Agrupar modelos", "Group models"))
        .accessibilityValue(flat ? text("Todos", "All models") : text("Por proveedor", "By provider"))
        .accessibilityIdentifier("general.ai.grouping")
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 12, weight: .medium)).foregroundStyle(palette.secondary)
            .padding(.horizontal, 16).padding(.top, 11).padding(.bottom, 5)
    }

    private var sectionDivider: some View {
        Rectangle().fill(palette.separator).frame(height: 1).padding(.horizontal, 12).padding(.vertical, 5)
    }

    private func modelRow(_ entry: SelectorEntry, rowID: String, showsPricing: Bool = true, showsCheck: Bool = true, showsRank: Bool = false, showsLevel: Bool = false) -> some View {
        let selected = isSelected(entry)
        let highlighted = highlightedRow == rowID
        return Button { choose(entry) } label: {
            HStack(spacing: 9) {
                ProviderLogo(provider: entry.provider, size: 17, accent: accent(entry.provider))
                Text(entry.model.name)
                    .font(.system(size: 13.5, weight: .medium)).foregroundStyle(palette.primary).lineLimit(1)
                if showsLevel, let level = levelText(for: entry) {
                    Text(level).font(.system(size: 12.5)).foregroundStyle(palette.secondary).lineLimit(1)
                }
                if entry.isFree { FreeModelBadge(palette: palette, language: language) }
                Spacer(minLength: 6)
                if showsRank, let rank = entry.rank {
                    Text("\(rank)").font(.system(size: 12.5)).foregroundStyle(palette.secondary).monospacedDigit()
                }
                if showsPricing, let pricing = entry.pricing {
                    Text(pricing).font(.system(size: 12.5)).foregroundStyle(palette.secondary).monospacedDigit().lineLimit(1)
                }
                if showsCheck, selected {
                    Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(palette.primary)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(highlighted ? palette.hover : Color.clear,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in if hovering { setHighlight(entry.id, row: rowID) } }
        .accessibilityIdentifier("general.ai.choose." + entry.id)
        .accessibilityLabel(entry.model.name + (entry.isFree ? ", " + text("gratis", "free") : ""))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(entry.model.detail)
    }

    @ViewBuilder private var rightPane: some View {
        if let entry = highlightedEntry {
            detail(for: entry)
        } else {
            VStack(spacing: 8) {
                Image(systemName: "cpu").font(.system(size: 22)).foregroundStyle(palette.tertiary)
                Text(text("Elige un modelo", "Choose a model")).font(.system(size: 12.5)).foregroundStyle(palette.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func detail(for entry: SelectorEntry) -> some View {
        let selected = isSelected(entry)
        let levels = entry.provider.supportsReasoning ? entry.model.reasoning : []
        let defaultLevel = ReasoningLevelText.defaultLevel(levels: levels, preferred: entry.model.defaultReasoningEffort)
        let effort = Binding<String>(
            get: {
                if selected, let chosen = preferences.draft.selected.reasoningEffort, ReasoningLevelText.stops(levels).contains(chosen) {
                    return chosen
                }
                return defaultLevel ?? ""
            },
            set: { value in
                activateIfNeeded(entry)
                preferences.draft.selected.reasoningEffort = (value.isEmpty || value == defaultLevel) ? nil : value
            })
        let fast: Binding<Bool>? = entry.provider.supportsReasoning && entry.model.supportsFastMode == true
            ? Binding(
                get: { selected ? preferences.draft.selected.fastMode == true : false },
                set: { value in
                    activateIfNeeded(entry)
                    preferences.draft.selected.fastMode = value
                })
            : nil
        return ModelDetailCard(
            provider: entry.provider,
            modelName: entry.model.name,
            reasoningLevels: levels,
            rate: entry.rate,
            isFree: entry.isFree,
            reasoning: effort,
            fastMode: fast,
            favorite: entry.favorite,
            onToggleFavorite: { preferences.favorite(entry.model.id, provider: entry.provider) },
            accent: accent(entry.provider),
            defaultReasoning: entry.model.defaultReasoningEffort
        )
    }

    private func activateIfNeeded(_ entry: SelectorEntry) {
        preferences.selectModel(entry.model.id, provider: entry.provider)
    }

    private func choose(_ entry: SelectorEntry) {
        preferences.selectModel(entry.model.id, provider: entry.provider)
        onSelect()
    }

    private func selectHighlighted() {
        if let entry = highlightedEntry { choose(entry) }
    }

    private func moveHighlight(_ delta: Int) {
        let list = navigationEntries
        guard !list.isEmpty else { return }
        let current = highlightedEntry.flatMap { entry in list.firstIndex { $0.id == entry.id } } ?? 0
        let next = min(list.count - 1, max(0, current + delta))
        let id = list[next].id
        let row = firstRowKey(for: id)
        setHighlight(id, row: row)
        keyboardScrollTarget = row
    }
}

struct SelectorEntry: Identifiable {
    let provider: NotesAIProvider
    let model: AIProviderModel
    let favorite: Bool
    let rank: Int?
    let rate: ProviderModelRate?
    let isFree: Bool
    var id: String { provider.rawValue + "." + model.id }
    var pricing: String? { isFree ? nil : rate.map(ModelPricingInfo.pair) }
}


@MainActor
final class ModelListRailModel: ObservableObject {
    @Published private(set) var showsRail = false
    @Published private(set) var activeProvider: NotesAIProvider?
    private weak var scrollView: NSScrollView?
    private var headerViews: [NotesAIProvider: NSView] = [:]
    private var headerOffsets: [NotesAIProvider: CGFloat] = [:]
    private var providers: [NotesAIProvider] = []
    private var flat = false

    func configure(providers: [NotesAIProvider], flat: Bool) {
        guard providers != self.providers || flat != self.flat else { return }
        if providers != self.providers { headerOffsets.removeAll() }
        self.providers = providers
        self.flat = flat
        refreshVisibleHeaders()
        recompute()
    }

    func attach(_ scroll: NSScrollView) {
        guard scroll !== scrollView else { return }
        scrollView = scroll
        recompute()
    }

    func register(_ view: NSView, for provider: NotesAIProvider) {
        headerViews[provider] = view
        refreshVisibleHeaders()
        recompute()
    }

    func scrollChanged() {
        refreshVisibleHeaders()
        recompute()
    }

    private func refreshVisibleHeaders() {
        guard let scrollView, let documentView = scrollView.documentView, let window = scrollView.window else { return }
        for (provider, header) in headerViews where header.window === window {
            let rect = header.convert(header.bounds, to: documentView)
            headerOffsets[provider] = documentView.isFlipped ? rect.minY : documentView.bounds.height - rect.maxY
        }
    }

    private func recompute() {
        let available = !flat && providers.count > 1
        var top: CGFloat = 0
        var viewportHeight: CGFloat = 344
        if let scrollView, let documentView = scrollView.documentView {
            let visible = scrollView.documentVisibleRect
            top = max(0, documentView.isFlipped ? visible.minY : documentView.bounds.height - visible.maxY)
            viewportHeight = visible.height
        }
        let visible = available && top > 12
        if visible != showsRail { showsRail = visible }
        var next: NotesAIProvider?
        if available {
            if scrollView != nil {
                let center = top + viewportHeight / 2
                let passed = providers.compactMap { provider -> (NotesAIProvider, CGFloat)? in
                    guard let offset = headerOffsets[provider] else { return nil }
                    return (provider, offset)
                }.filter { $0.1 <= center }
                next = passed.max(by: { $0.1 < $1.1 })?.0 ?? providers.first
            } else {
                next = providers.first
            }
        }
        if next != activeProvider { activeProvider = next }
    }
}

private struct ScrollMetricsObserver: NSViewRepresentable {
    let rail: ModelListRailModel

    func makeNSView(context: Context) -> ScrollMetricsView {
        let view = ScrollMetricsView()
        view.rail = rail
        return view
    }

    func updateNSView(_ nsView: ScrollMetricsView, context: Context) {
        nsView.rail = rail
    }
}

final class ScrollMetricsView: NSView {
    weak var rail: ModelListRailModel?
    private weak var observedScrollView: NSScrollView?

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        attach()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        attach()
    }

    private func attach() {
        var candidate: NSView? = superview
        while let view = candidate {
            if let scroll = view as? NSScrollView {
                if scroll !== observedScrollView { observe(scroll) }
                return
            }
            candidate = view.superview
        }
    }

    private func observe(_ scroll: NSScrollView) {
        NotificationCenter.default.removeObserver(self)
        observedScrollView = scroll
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(metricsChanged), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(metricsChanged), name: NSView.frameDidChangeNotification, object: scroll.contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(metricsChanged), name: NSView.frameDidChangeNotification, object: scroll)
        rail?.attach(scroll)
        DispatchQueue.main.async { [weak self] in self?.report() }
    }

    @objc private func metricsChanged() { report() }

    private func report() {
        guard observedScrollView != nil else { return }
        rail?.scrollChanged()
    }
}

private struct ProviderHeaderAnchor: NSViewRepresentable {
    let provider: NotesAIProvider
    let rail: ModelListRailModel

    func makeNSView(context: Context) -> ProviderHeaderAnchorView {
        let view = ProviderHeaderAnchorView()
        view.provider = provider
        view.rail = rail
        return view
    }

    func updateNSView(_ nsView: ProviderHeaderAnchorView, context: Context) {
        nsView.provider = provider
        nsView.rail = rail
        nsView.registerIfNeeded()
    }
}

final class ProviderHeaderAnchorView: NSView {
    weak var rail: ModelListRailModel?
    var provider: NotesAIProvider = .codexCLI

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        registerIfNeeded()
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        registerIfNeeded()
    }

    func registerIfNeeded() {
        guard window != nil else { return }
        rail?.register(self, for: provider)
    }
}

