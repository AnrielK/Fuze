import SwiftUI
import Observation

/// Styl karty plakátu (Nastavení → Vzhled → Styl karty plakátu): šířka, rohy, orientace,
/// popisky a efekt hloubky. Každá číselná hodnota má předvolby i vlastní hodnotu z posuvníku.
@MainActor
@Observable
final class PosterStyle {
    static let shared = PosterStyle()

    struct Preset: Identifiable {
        let title: String
        let value: Double
        var id: String { title }
    }

    enum Coverage: String, CaseIterable, Identifiable {
        case top, half, full
        var id: String { rawValue }
        var title: String {
            switch self {
            case .top: "Jen horní"
            case .half: "Polovina"
            case .full: "Celý obrys"
            }
        }
        /// Kam až světlo hrany sahá (0–1 výšky karty).
        var reach: Double {
            switch self {
            case .top: 0.3
            case .half: 0.55
            case .full: 1
            }
        }
    }

    static let widthRange: ClosedRange<Double> = 90...200
    static let cornerRange: ClosedRange<Double> = 0...40
    static let glowRange: ClosedRange<Double> = 0...0.7
    static let sheenRange: ClosedRange<Double> = 0...0.4

    static let widthPresets = [Preset(title: "Kompaktní", value: 96), Preset(title: "Hustý", value: 108),
                               Preset(title: "Standardní", value: 125), Preset(title: "Vyvážený", value: 136),
                               Preset(title: "Komfortní", value: 150), Preset(title: "Velký", value: 170)]
    static let cornerPresets = [Preset(title: "Ostrý", value: 0), Preset(title: "Decentní", value: 5),
                                Preset(title: "Klasický", value: 14), Preset(title: "Zaoblený", value: 22),
                                Preset(title: "Pilulka", value: 34)]
    static let glowPresets = [Preset(title: "Decentní", value: 0.18), Preset(title: "Vyvážený", value: 0.32),
                              Preset(title: "Výrazný", value: 0.5)]
    static let sheenPresets = [Preset(title: "Vypnuto", value: 0), Preset(title: "Jemný", value: 0.12),
                               Preset(title: "Výrazný", value: 0.24)]

    private static let defaults: [String: Any] = [
        "posterWidth": 125.0, "posterCorner": 14.0, "posterLandscape": false, "posterHideLabels": false,
        "posterDepth": false, "posterGlow": 0.18, "posterSheen": 0.12, "posterCoverage": Coverage.top.rawValue,
    ]

    var width: Double { didSet { save("posterWidth", width) } }
    var corner: Double { didSet { save("posterCorner", corner) } }
    var landscape: Bool { didSet { save("posterLandscape", landscape) } }
    var hideLabels: Bool { didSet { save("posterHideLabels", hideLabels) } }
    var depth: Bool { didSet { save("posterDepth", depth) } }
    var glow: Double { didSet { save("posterGlow", glow) } }
    var sheen: Double { didSet { save("posterSheen", sheen) } }
    var coverage: Coverage { didSet { save("posterCoverage", coverage.rawValue) } }

    private init() {
        let store = UserDefaults.standard
        store.register(defaults: Self.defaults)
        width = store.double(forKey: "posterWidth")
        corner = store.double(forKey: "posterCorner")
        landscape = store.bool(forKey: "posterLandscape")
        hideLabels = store.bool(forKey: "posterHideLabels")
        depth = store.bool(forKey: "posterDepth")
        glow = store.double(forKey: "posterGlow")
        sheen = store.double(forKey: "posterSheen")
        coverage = Coverage(rawValue: store.string(forKey: "posterCoverage") ?? "") ?? .top
    }

    private func save(_ key: String, _ value: Any) { UserDefaults.standard.set(value, forKey: key) }

    /// Šířka karty v řadě; na šířku je karta širší, aby obrázek nebyl drobný.
    var cardWidth: CGFloat { CGFloat(width) * (landscape ? 1.6 : 1) }
    var aspect: CGFloat { landscape ? 16 / 9 : 2 / 3 }

    /// Poloměr rohů jiných karet (široké, hero…) ve stejném poměru jako plakát (výchozí 14 pt).
    func scaled(_ base: CGFloat) -> CGFloat { base * CGFloat(corner) / 14 }

    func reset() {
        width = 125; corner = 14; landscape = false; hideLabels = false
        depth = false; glow = 0.18; sheen = 0.12; coverage = .top
    }
}

/// Světlo u hrany a horní lesk přes obrázek karty (efekt hloubky).
struct PosterDepthOverlay: View {
    let corner: CGFloat
    @State private var style = PosterStyle.shared

    var body: some View {
        if style.depth {
            ZStack {
                LinearGradient(stops: [.init(color: .white.opacity(style.sheen), location: 0),
                                       .init(color: .clear, location: 0.45)],
                               startPoint: .top, endPoint: .bottom)
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .strokeBorder(
                        LinearGradient(stops: [.init(color: .white.opacity(style.glow), location: 0),
                                               .init(color: .white.opacity(style.coverage == .full ? style.glow * 0.6 : 0),
                                                     location: style.coverage.reach)],
                                       startPoint: .top, endPoint: .bottom),
                        lineWidth: 1.2)
            }
            .allowsHitTesting(false)
        }
    }
}

// MARK: - Nastavení

/// Nastavení → Vzhled → Styl karty plakátu: živý náhled, předvolby a vlastní hodnoty posuvníkem.
struct PosterStyleSettingsView: View {
    @State private var style = PosterStyle.shared

    private let sample = MetaPreview(id: "preview", type: "movie", name: "Ukázkový film", poster: nil,
                                     releaseInfo: "2024")

    var body: some View {
        @Bindable var style = style
        Form {
            Section("Živý náhled") {
                HStack(alignment: .top, spacing: 20) {
                    PosterCard(item: sample)
                    VStack(alignment: .leading, spacing: 4) {
                        value("Šířka", "\(Int(style.cardWidth.rounded())) pt")
                        value("Poloměr rohů", "\(Int(style.corner.rounded())) pt")
                        value("Výška", "\(Int((style.cardWidth / style.aspect).rounded())) pt")
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 8)
                .animation(.snappy(duration: 0.25), value: style.width)
                .animation(.snappy(duration: 0.25), value: style.landscape)
            }

            PresetSlider(title: "Šířka", value: $style.width, range: PosterStyle.widthRange, step: 1,
                         presets: PosterStyle.widthPresets) { "\(Int($0)) pt" }
            PresetSlider(title: "Poloměr rohů", value: $style.corner, range: PosterStyle.cornerRange, step: 1,
                         presets: PosterStyle.cornerPresets) { "\(Int($0)) pt" }

            Section {
                Toggle("Plakáty na šířku", isOn: $style.landscape)
                Toggle("Skrýt štítky", isOn: $style.hideLabels)
            } footer: {
                Text("Na šířku se místo plakátu bere pozadí (backdrop). Skrytí štítků nechá jen obrázky bez názvu a roku.")
            }

            Section {
                Toggle("Zapnout efekt hloubky", isOn: $style.depth.animation(.snappy(duration: 0.2)))
                if style.depth {
                    Picker("Rozsah hrany", selection: $style.coverage) {
                        ForEach(PosterStyle.Coverage.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
            } header: {
                Text("Efekt hloubky")
            } footer: {
                Text("Přidá kartám prosvětlenou hranu a jemný lesk.")
            }
            if style.depth {
                PresetSlider(title: "Světlo u hrany", value: $style.glow, range: PosterStyle.glowRange, step: 0.01,
                             presets: PosterStyle.glowPresets) { "\(Int(($0 * 100).rounded())) %" }
                PresetSlider(title: "Horní lesk", value: $style.sheen, range: PosterStyle.sheenRange, step: 0.01,
                             presets: PosterStyle.sheenPresets) { "\(Int(($0 * 100).rounded())) %" }
            }

            Section {
                Button("Obnovit výchozí", role: .destructive) {
                    withAnimation(.snappy(duration: 0.25)) { style.reset() }
                }
            }
        }
        .navigationTitle("Styl karty plakátu")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func value(_ name: String, _ text: String) -> some View {
        HStack(spacing: 6) {
            Text(name).foregroundStyle(.secondary)
            Text(text).fontWeight(.semibold).monospacedDigit()
        }
        .font(.subheadline)
    }
}

/// Sekce s předvolbami (kapsle) a posuvníkem pro vlastní hodnotu.
/// Když hodnota nesedí na žádnou předvolbu, svítí „Vlastní“.
private struct PresetSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let presets: [PosterStyle.Preset]
    let format: (Double) -> String

    private var matched: PosterStyle.Preset? { presets.first { abs($0.value - value) < step / 2 } }

    var body: some View {
        Section {
            ChipFlow(spacing: 8) {
                ForEach(presets) { preset in
                    chip(preset.title, selected: matched?.id == preset.id) {
                        withAnimation(.snappy(duration: 0.2)) { value = preset.value }
                    }
                }
                chip("Vlastní", selected: matched == nil) {}
                    .allowsHitTesting(false)
            }
            .padding(.vertical, 4)
            HStack(spacing: 12) {
                Slider(value: $value, in: range, step: step)
                    .tint(.white)
                Text(format(value))
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                    .frame(minWidth: 52, alignment: .trailing)
            }
        } header: {
            Text(title)
        }
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .foregroundStyle(selected ? .black : .secondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(selected ? AnyShapeStyle(.white) : AnyShapeStyle(.white.opacity(0.06)), in: .capsule)
                .overlay(Capsule().strokeBorder(.white.opacity(selected ? 0 : 0.18), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }
}

/// Jednoduché zalamování kapslí do řádků.
private struct ChipFlow: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { x = 0; y += line + spacing; line = 0 }
            x += size.width + spacing
            line = max(line, size.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: min(widest, width), height: y + line)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, line: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX { x = bounds.minX; y += line + spacing; line = 0 }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            line = max(line, size.height)
        }
    }
}
