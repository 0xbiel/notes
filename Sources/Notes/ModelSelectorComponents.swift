import SwiftUI
import AppKit
import LectureCore

/// Colors for the model selector and reasoning detail surfaces, tuned for both
/// appearances while keeping the dark reference look as the primary design.
struct ModelSelectorPalette {
    let dark: Bool
    let accent: Color
    let accentLight: Color
    let accentNS: NSColor
    let accentLightNS: NSColor
    let cacheKey: String

    init(_ scheme: ColorScheme, accent stored: String = "") {
        dark = scheme == .dark
        let base = NSColor(NotebookAccent.color(stored)).usingColorSpace(.sRGB) ?? NSColor.systemBlue
        let light = base.blended(withFraction: dark ? 0.12 : 0.08, of: .white) ?? base
        accentNS = base
        accentLightNS = light
        accent = Color(nsColor: base)
        accentLight = Color(nsColor: light)
        cacheKey = String(format: "%d-%.3f-%.3f-%.3f", dark ? 1 : 0, base.redComponent, base.greenComponent, base.blueComponent)
    }

    var popover: Color { dark ? Color(red: 0.082, green: 0.082, blue: 0.090) : Color(red: 0.925, green: 0.925, blue: 0.940) }
    var card: Color { dark ? Color(red: 0.129, green: 0.129, blue: 0.138) : .white }
    var border: Color { dark ? Color.white.opacity(0.09) : Color.black.opacity(0.10) }
    var separator: Color { dark ? Color.white.opacity(0.07) : Color.black.opacity(0.08) }
    var hover: Color { dark ? Color.white.opacity(0.055) : Color.black.opacity(0.045) }
    var selected: Color { dark ? Color.white.opacity(0.085) : Color.black.opacity(0.065) }
    var primary: Color { dark ? Color.white.opacity(0.94) : Color.black.opacity(0.88) }
    var secondary: Color { dark ? Color.white.opacity(0.50) : Color.black.opacity(0.52) }
    var tertiary: Color { dark ? Color.white.opacity(0.32) : Color.black.opacity(0.34) }
    var field: Color { dark ? Color.white.opacity(0.045) : Color.black.opacity(0.035) }
    var button: Color { dark ? Color.white.opacity(0.085) : Color.black.opacity(0.06) }
    var track: Color { dark ? Color.white.opacity(0.10) : Color.black.opacity(0.09) }
    var freeGreen: Color { Color(red: 0.27, green: 0.82, blue: 0.46) }
    var freeBackground: Color { freeGreen.opacity(dark ? 0.14 : 0.12) }
}

enum ModelSelectorMetrics {
    static let popoverRadius: CGFloat = 12
    static let cardRadius: CGFloat = 12
}

enum ReasoningLevelText {
    static func stops(_ levels: [String]) -> [String] {
        var seen = Set<String>()
        return levels.filter { $0 != "auto" && seen.insert($0).inserted }
    }

    static func defaultLevel(levels: [String], preferred: String? = nil) -> String? {
        let stops = stops(levels)
        if let preferred, stops.contains(preferred) { return preferred }
        return stops.first
    }

    static func label(_ level: String, language: String) -> String {
        if language == "en" { return level == "xhigh" ? "Extra High" : level.capitalized }
        return ["none": "Ninguno", "minimal": "Mínimo", "low": "Bajo", "medium": "Medio", "high": "Alto", "xhigh": "Extra alto", "max": "Máximo", "ultra": "Ultra"][level] ?? level.capitalized
    }
}

enum ModelPricingInfo {
    static func rate(for modelID: String, rates: [String: ProviderModelRate]) -> ProviderModelRate? {
        ProviderUsagePricing.rate(for: modelID, rates: rates)
    }
    static func rate(for model: AIProviderModel, rates: [String: ProviderModelRate]) -> ProviderModelRate? {
        model.usageRate ?? rate(for: model.id, rates: rates)
    }

    /// The OpenCode provider routes only through OpenRouter's zero-price router;
    /// any model priced at zero in the rate table is free as well.
    static func isFree(provider: NotesAIProvider, rate: ProviderModelRate?) -> Bool {
        provider == .openCode || (rate.map { $0.input == 0 && $0.output == 0 } ?? false)
    }

    static func price(_ value: Double) -> String {
        let rounded = value.rounded()
        if abs(value - rounded) < 0.0001 { return "$" + String(Int(rounded)) }
        if value < 1 { return String(format: "$%.2f", value) }
        let formatted = String(format: "%.2f", value)
            .replacingOccurrences(of: #"0+$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\.$"#, with: "", options: .regularExpression)
        return "$" + formatted
    }

    static func pair(_ rate: ProviderModelRate) -> String {
        price(rate.input) + " / " + price(rate.output)
    }
}

/// Ordered Bayer thresholds and deterministic grain shared by the dithered
/// slider fill and the model-name backdrop. Both render on a fixed grid so
/// the pattern stays crisp at 1x and 2x without animation or timers.
enum BayerDither {
    static let matrix: [Int] = [0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5]

    static func threshold(_ x: Int, _ y: Int) -> Double {
        Double(matrix[(y & 3) * 4 + (x & 3)] + 1) / 17.0
    }

    static func grain(_ x: Int, _ y: Int, seed: Int) -> Double {
        var hash = UInt32(truncatingIfNeeded: x &* 374_761_393) &+ UInt32(truncatingIfNeeded: y &* 668_265_263) &+ UInt32(truncatingIfNeeded: seed &* 2_246_822_519)
        hash = (hash ^ (hash >> 13)) &* 1_274_126_177
        hash ^= hash >> 16
        return Double(hash & 0xFFFF) / 65_535.0
    }
}

@MainActor
final class DitherImageCache {
    static let shared = DitherImageCache()
    private let cache = NSCache<NSString, DitherImageBox>()

    private init() { cache.countLimit = 128 }

    func image(key: String, render: () -> CGImage?) -> CGImage? {
        if let cached = cache.object(forKey: key as NSString) { return cached.image }
        guard let image = render() else { return nil }
        cache.setObject(DitherImageBox(image), forKey: key as NSString)
        return image
    }
}

private final class DitherImageBox {
    let image: CGImage
    init(_ image: CGImage) { self.image = image }
}

/// Draws the dither pattern once into a bitmap that SwiftUI can blit cheaply;
/// the header has no gradient wash, only pixels over the card background.
enum DitherRenderer {
    private static func makeContext(size: CGSize, scale: CGFloat) -> (CGContext, CGFloat)? {
        let pixelWidth = max(1, Int((size.width * scale).rounded()))
        let pixelHeight = max(1, Int((size.height * scale).rounded()))
        guard let context = CGContext(data: nil, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.clear(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        context.translateBy(x: 0, y: CGFloat(pixelHeight))
        context.scaleBy(x: scale, y: -scale)
        return (context, scale)
    }

    static func header(size: CGSize, palette: ModelSelectorPalette, scale: CGFloat) -> CGImage? {
        guard let (context, _) = makeContext(size: size, scale: scale) else { return nil }
        let cell: CGFloat = 2
        let columns = Int(ceil(size.width / cell))
        let rows = Int(ceil(size.height / cell))
        let accent = palette.accentNS.cgColor
        let light = palette.accentLightNS.cgColor
        for row in 0..<rows {
            let v = (CGFloat(row) + 0.5) * cell / max(1, size.height)
            for column in 0..<columns {
                let u = (CGFloat(column) + 0.5) * cell / max(1, size.width)
                let grain = BayerDither.grain(column, row, seed: 11)
                let radial = 1 - min(1, hypot((1 - u) * 0.9, v * 1.15))
                let linear = u * 0.55 + (1 - v) * 0.45
                var density = linear * 0.82 + radial * 0.46 - 0.16
                density += (grain - 0.5) * 0.18
                density = min(1, max(0, density))
                guard density > 0 else { continue }
                let threshold = BayerDither.threshold(column, row) * 0.72 + grain * 0.28
                guard density > threshold else { continue }
                let opacity = (0.30 + density * 0.44) * (palette.dark ? 1 : 0.78)
                context.setAlpha(opacity)
                context.setFillColor(grain > 0.72 ? light : accent)
                context.fill(CGRect(x: CGFloat(column) * cell + 0.25, y: CGFloat(row) * cell + 0.25, width: cell - 0.5, height: cell - 0.5))
            }
        }
        return context.makeImage()
    }

    static func sliderFill(size: CGSize, palette: ModelSelectorPalette, scale: CGFloat) -> CGImage? {
        guard let (context, _) = makeContext(size: size, scale: scale) else { return nil }
        context.setAlpha(1)
        context.setFillColor(palette.accentNS.cgColor)
        context.fill(CGRect(origin: .zero, size: size))
        let cell: CGFloat = 2
        let columns = Int(ceil(size.width / cell))
        let rows = Int(ceil(size.height / cell))
        let light = palette.accentLightNS.cgColor
        let white = NSColor.white.cgColor
        for row in 0..<rows {
            let v = (CGFloat(row) + 0.5) * cell / max(1, size.height)
            for column in 0..<columns {
                let u = (CGFloat(column) + 0.5) * cell / max(1, size.width)
                let grain = BayerDither.grain(column, row, seed: 23)
                var density = pow(u, 1.35) * 0.80 + 0.10 + sin(v * .pi) * 0.06
                density += (grain - 0.5) * 0.26
                density = min(1, max(0, density))
                let threshold = BayerDither.threshold(column, row) * 0.68 + grain * 0.32
                guard density > threshold else { continue }
                let opacity = (0.14 + density * 0.46) * (palette.dark ? 1 : 0.82)
                context.setAlpha(opacity)
                context.setFillColor(grain > 0.68 ? white : light)
                context.fill(CGRect(x: CGFloat(column) * cell + 0.25, y: CGFloat(row) * cell + 0.25, width: cell - 0.5, height: cell - 0.5))
            }
        }
        return context.makeImage()
    }
}

struct DitherBackdrop: View {
    let palette: ModelSelectorPalette
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let width = max(1, Int(size.width.rounded()))
            let height = max(1, Int(size.height.rounded()))
            let renderSize = CGSize(width: width, height: height)
            if size.width > 0, size.height > 0,
               let image = DitherImageCache.shared.image(key: "header-\(palette.cacheKey)-\(width)x\(height)-\(displayScale)", render: {
                   DitherRenderer.header(size: renderSize, palette: palette, scale: displayScale)
               }) {
                Image(decorative: image, scale: displayScale)
                    .resizable()
                    .interpolation(.none)
                    .frame(width: size.width, height: size.height)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct DitherSliderFill: View {
    let palette: ModelSelectorPalette
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let width = max(1, Int(size.width.rounded()))
            let height = max(1, Int(size.height.rounded()))
            let renderSize = CGSize(width: width, height: height)
            if size.width > 0, size.height > 0,
               let image = DitherImageCache.shared.image(key: "fill-\(palette.cacheKey)-\(width)x\(height)-\(displayScale)", render: {
                   DitherRenderer.sliderFill(size: renderSize, palette: palette, scale: displayScale)
               }) {
                Image(decorative: image, scale: displayScale)
                    .resizable()
                    .interpolation(.none)
                    .frame(width: size.width, height: size.height)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Blue pixel-dithered fill, tick marks, a white rounded thumb and drag/keyboard
/// control over the model's real reasoning levels, defaulting to its catalog default.
struct ReasoningSlider: View {
    let levels: [String]
    @Binding var selection: String
    let language: String
    let palette: ModelSelectorPalette

    @State private var dragPosition: CGFloat?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let thumbWidth: CGFloat = 16
    private let thumbHeight: CGFloat = 24
    private let trackHeight: CGFloat = 28
    private let margin: CGFloat = 2

    private var stops: [String] { ReasoningLevelText.stops(levels) }
    private var selectedIndex: Int { stops.firstIndex(of: selection) ?? 0 }
    private var shownIndex: Int { min(stops.count - 1, max(0, Int((dragPosition ?? CGFloat(selectedIndex)).rounded()))) }
    private var position: CGFloat { dragPosition ?? CGFloat(selectedIndex) }
    private var title: String { language == "en" ? "Reasoning" : "Razonamiento" }

    var body: some View {
        GeometryReader { geometry in
            let trackShape = RoundedRectangle(cornerRadius: 5, style: .continuous)
            let thumbShape = RoundedRectangle(cornerRadius: 4, style: .continuous)
            let travel = max(1, geometry.size.width - thumbWidth - margin * 2)
            let step = travel / CGFloat(max(1, stops.count - 1))
            let fillWidth = min(geometry.size.width, margin + thumbWidth + position * step + margin)
            ZStack(alignment: .leading) {
                trackShape
                    .fill(palette.track)
                    .overlay(trackShape.strokeBorder(palette.border, lineWidth: 1))
                    .frame(height: trackHeight)
                ForEach(Array(stops.enumerated()), id: \.element) { index, level in
                    Capsule().fill(palette.secondary.opacity(0.55))
                        .frame(width: 1, height: 7)
                        .offset(x: margin + thumbWidth / 2 + CGFloat(index) * step - 0.5)
                        .help(ReasoningLevelText.label(level, language: language))
                        .accessibilityHidden(true)
                }
                DitherSliderFill(palette: palette)
                    .frame(width: fillWidth, height: trackHeight)
                    .clipShape(trackShape)
                thumbShape
                    .fill(Color.white)
                    .frame(width: thumbWidth, height: thumbHeight)
                    .offset(x: margin + position * step)
            }
            .frame(width: geometry.size.width, height: trackHeight)
            .contentShape(Rectangle())
            .animation(dragPosition == nil && !reduceMotion ? .spring(response: 0.25, dampingFraction: 0.8) : nil, value: position)
            .highPriorityGesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    dragPosition = min(CGFloat(stops.count - 1), max(0, (value.location.x - margin - thumbWidth / 2) / step))
                }
                .onEnded { _ in
                    selection = stops[shownIndex]
                    dragPosition = nil
                })
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityValue(ReasoningLevelText.label(stops[shownIndex], language: language))
            .accessibilityIdentifier("reasoning.slider")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: selection = stops[min(stops.count - 1, selectedIndex + 1)]
                case .decrement: selection = stops[max(0, selectedIndex - 1)]
                @unknown default: break
                }
            }
            .focusable()
            .focusEffectDisabled()
            .onMoveCommand { direction in
                if direction == .right { selection = stops[min(stops.count - 1, selectedIndex + 1)] }
                if direction == .left { selection = stops[max(0, selectedIndex - 1)] }
            }
        }
        .frame(height: trackHeight)
    }
}

struct FreeModelBadge: View {
    let palette: ModelSelectorPalette
    let language: String

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "gift").font(.system(size: 9.5, weight: .semibold))
            Text(language == "en" ? "Free" : "Gratis").font(.system(size: 10.5, weight: .medium))
        }
        .foregroundStyle(palette.freeGreen)
        .padding(.horizontal, 7).padding(.vertical, 2.5)
        .background(palette.freeBackground, in: Capsule())
        .overlay(Capsule().strokeBorder(palette.freeGreen.opacity(0.35), lineWidth: 1))
        .accessibilityLabel(language == "en" ? "Free" : "Gratis")
    }
}

struct ModelSelectorSwitch: View {
    let isOn: Bool
    let palette: ModelSelectorPalette
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(isOn ? palette.accent : palette.track)
                    .frame(width: 28, height: 16)
                    .overlay(Capsule().strokeBorder(palette.border, lineWidth: 1))
                Circle()
                    .fill(Color.white)
                    .frame(width: 12, height: 12)
                    .padding(2)
            }
            .frame(width: 28, height: 16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Shared detail card used by the model selector's right pane and the
/// standalone reasoning selector. Only rows backed by real model data appear.
struct ModelDetailCard: View {
    let provider: NotesAIProvider?
    let modelName: String
    let reasoningLevels: [String]
    let rate: ProviderModelRate?
    let isFree: Bool
    @Binding var reasoning: String
    var fastMode: Binding<Bool>? = nil
    var favorite: Bool? = nil
    var onToggleFavorite: (() -> Void)? = nil
    var accent: String? = nil
    var defaultReasoning: String? = nil

    @AppStorage("notes.language") private var language = "es"
    @AppStorage("notes.accent") private var appAccent = ""
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var palette: ModelSelectorPalette { .init(colorScheme, accent: appAccent) }
    private func text(_ es: String, _ en: String) -> String { language == "en" ? en : es }
    private var stops: [String] { ReasoningLevelText.stops(reasoningLevels) }
    private var currentLevel: String {
        if stops.contains(reasoning) { return reasoning }
        if let defaultReasoning, stops.contains(defaultReasoning) { return defaultReasoning }
        return stops.first ?? reasoning
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            VStack(alignment: .leading, spacing: 0) {
                info
                if !stops.isEmpty {
                    Divider().overlay(palette.separator).padding(.vertical, 14)
                    HStack {
                        Text(text("Razonamiento", "Reasoning")).font(.system(size: 12.5)).foregroundStyle(palette.secondary)
                        Spacer()
                        Text(ReasoningLevelText.label(currentLevel, language: language))
                            .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(palette.primary)
                            .contentTransition(.numericText())
                    }
                    ReasoningSlider(levels: reasoningLevels, selection: Binding(get: { currentLevel }, set: { reasoning = $0 }), language: language, palette: palette)
                        .padding(.top, 10)
                }
                if let fastMode {
                    HStack(spacing: 8) {
                        Image(systemName: "speedometer").font(.system(size: 12)).foregroundStyle(palette.secondary)
                        Text(text("Modo rápido", "Fast mode")).font(.system(size: 12.5)).foregroundStyle(palette.primary)
                        Spacer()
                        ModelSelectorSwitch(isOn: fastMode.wrappedValue, palette: palette) { fastMode.wrappedValue.toggle() }
                            .accessibilityLabel(text("Modo rápido", "Fast mode"))
                            .accessibilityValue(fastMode.wrappedValue ? "On" : "Off")
                            .accessibilityAddTraits(fastMode.wrappedValue ? .isSelected : [])
                            .accessibilityIdentifier("reasoning.fast")
                    }
                    .padding(.top, 12)
                }
            }
            .padding(.horizontal, 14).padding(.top, 2).padding(.bottom, 14)
            Spacer(minLength: 0)
            if let favorite, let onToggleFavorite {
                Divider().overlay(palette.separator)
                Button(action: onToggleFavorite) {
                    HStack(spacing: 7) {
                        Image(systemName: favorite ? "checkmark" : "plus").font(.system(size: 12, weight: .semibold))
                        Text(favorite ? text("Quitar de favoritos", "Remove from favorites") : text("Añadir a favoritos", "Add to favorites"))
                            .font(.system(size: 13, weight: .medium))
                    }
                    .foregroundStyle(palette.primary)
                    .frame(maxWidth: .infinity).frame(height: 36)
                    .background(palette.button, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 10).padding(.vertical, 10)
                .accessibilityLabel(favorite ? text("Quitar de favoritos", "Remove from favorites") : text("Añadir a favoritos", "Add to favorites"))
                .accessibilityIdentifier("model.detail.favorite")
            }
        }
    }

    private var header: some View {
        ZStack(alignment: .leading) {
            DitherBackdrop(palette: palette)
            HStack(spacing: 8) {
                if let provider {
                    ProviderLogo(provider: provider, size: 16, accent: accent)
                }
                Text(modelName).font(.system(size: 14.5, weight: .semibold)).foregroundStyle(palette.primary).lineLimit(1)
                Spacer(minLength: 4)
                if isFree { FreeModelBadge(palette: palette, language: language) }
            }
            .padding(.horizontal, 14)
        }
        .frame(height: 64)
        .clipped()
    }

    @ViewBuilder private var info: some View {
        VStack(spacing: 10) {
            if isFree {
                infoRow(text("Precio", "Price"), value: text("Gratis", "Free"), valueColor: palette.freeGreen)
            } else if let rate {
                infoRow(text("Entrada por 1M", "Input per 1M"), value: ModelPricingInfo.price(rate.input))
                infoRow(text("Salida por 1M", "Output per 1M"), value: ModelPricingInfo.price(rate.output))
            }
        }
        .padding(.top, 12)
    }

    private func infoRow(_ title: String, value: String, valueColor: Color? = nil) -> some View {
        HStack {
            Text(title).font(.system(size: 12.5)).foregroundStyle(palette.secondary)
            Spacer()
            Text(value).font(.system(size: 12.5, weight: .medium)).foregroundStyle(valueColor ?? palette.primary).monospacedDigit()
        }
    }
}

