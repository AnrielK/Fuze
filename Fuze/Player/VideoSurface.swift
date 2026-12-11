import SwiftUI
import UIKit
import QuartzCore

/// MoltenVK občas nastaví drawableSize na 1×1, což způsobuje blikání.
/// Viz https://github.com/mpv-player/mpv/pull/13651
final class MetalLayer: CAMetalLayer {
    override var drawableSize: CGSize {
        get { super.drawableSize }
        set {
            if newValue.width > 1 && newValue.height > 1 { super.drawableSize = newValue }
        }
    }

    // EDR se smí přepínat jen na hlavním vlákně.
    override var wantsExtendedDynamicRangeContent: Bool {
        get { super.wantsExtendedDynamicRangeContent }
        set {
            if Thread.isMainThread {
                super.wantsExtendedDynamicRangeContent = newValue
            } else {
                DispatchQueue.main.async { self.wantsExtendedDynamicRangeContent = newValue }
            }
        }
    }
}

/// Metal vrstva je **podvrstva**, ne vrstva view: mpv do ní sahá ze svého vlákna a jde ji vyměnit
/// za novou (po návratu z PiP se na starou výstup znovu nenahodí).
final class MetalView: UIView {
    private(set) var metalLayer = MetalLayer()
    var onReady: ((CAMetalLayer) -> Void)?
    var onResize: (() -> Void)?
    private var lastSize = CGSize.zero
    private var resizeTask: Task<Void, Never>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        configure(metalLayer)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
    }

    private func configure(_ metal: CAMetalLayer) {
        metal.isOpaque = true
        metal.backgroundColor = UIColor.black.cgColor
        layer.addSublayer(metal)
        applyGeometry(to: metal)
    }

    private func applyGeometry(to metal: CAMetalLayer) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metal.frame = bounds
        metal.contentsScale = window?.screen.nativeScale ?? traitCollection.displayScale
        if bounds.width > 1, bounds.height > 1 {
            metal.drawableSize = CGSize(width: bounds.width * metal.contentsScale,
                                        height: bounds.height * metal.contentsScale)
        }
        CATransaction.commit()
    }

    /// Vymění vrstvu za novou se stejnou velikostí.
    func freshLayer() -> CAMetalLayer {
        metalLayer.removeFromSuperlayer()
        metalLayer = MetalLayer()
        configure(metalLayer)
        lastSize = metalLayer.drawableSize
        return metalLayer
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 1, bounds.height > 1 else { return }
        let metal = metalLayer
        applyGeometry(to: metal)
        let size = metal.drawableSize
        if let ready = onReady {
            onReady = nil
            lastSize = size
            ready(metal)
        } else if size != lastSize {
            lastSize = size
            // mpv si velikost přečte jen při nastavení výstupu, po otočení se proto musí obnovit.
            resizeTask?.cancel()
            resizeTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(120))
                // Na pozadí iOS mění rozměry kvůli snímkům obrazovky; tam se obraz nezapíná.
                guard !Task.isCancelled, let self, UIApplication.shared.applicationState != .background else { return }
                self.metalLayer.drawableSize = self.lastSize
                self.onResize?()
            }
        }
    }
}

/// Pod Metal vrstvou je vrstva pro obraz v obraze: pořád v okně a se snímkem, aby okno PiP
/// mohl při odchodu na plochu otevřít sám systém (jako v iOS-SCC). Metal ji zakrývá.
final class PlayerContainerView: UIView {
    let metal = MetalView()
    let cover = UIImageView()
    /// Snímek pod vrstvou PiP: překryje černo, než vrstva po návratu z PiP zase ukáže obraz.
    let underlay = CALayer()
    private let pipLayer: CALayer
    var onWindow: (() -> Void)?
    var onLayout: (() -> Void)?

    init(pipLayer: CALayer) {
        self.pipLayer = pipLayer
        super.init(frame: .zero)
        backgroundColor = .black
        metal.backgroundColor = .black
        // Pod obrazem mpv; vidět je, jen když je Metal schovaný (PiP, obraz z paměti).
        underlay.contentsGravity = .resizeAspect
        underlay.isHidden = true
        layer.addSublayer(underlay)
        layer.addSublayer(pipLayer)
        addSubview(metal)
        cover.backgroundColor = .black
        cover.contentMode = .scaleAspectFit
        cover.isHidden = true
        addSubview(cover)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        metal.frame = bounds
        // Obraz do šířky jen po výřez displeje (stejně jako vrstva videa v PiPController).
        let video = bounds.inset(by: UIEdgeInsets(top: 0, left: safeAreaInsets.left, bottom: 0, right: safeAreaInsets.right))
        cover.frame = video
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        underlay.frame = video
        CATransaction.commit()
        // Rám vrstvy videa určuje PiPController.
        if let onLayout { onLayout() } else { pipLayer.frame = bounds }
    }

    /// Schová vrstvy, které do obrazu přidal systém (zástupný nápis „This video is playing
    /// in picture in picture“ během PiP); vrací jejich třídy pro diagnostiku.
    /// Vlastní jsou jen vrstva PiP, Metal a kryt; titulky AVFoundation jdou do snímku, ne do podvrstvy.
    /// Schovávají se jen vrstvy přibylé po startu PiP: AVSampleBufferDisplayLayer může mít
    /// vlastní vnitřní podvrstvy s obrazem, ty zůstanou. Hledá se v celém stromu vrstev okna.
    private var baseline: Set<ObjectIdentifier> = []

    private static func descendants(of root: CALayer) -> [CALayer] {
        var result: [CALayer] = []
        var stack = [root]
        while let next = stack.popLast() {
            result.append(next)
            stack.append(contentsOf: next.sublayers ?? [])
        }
        return result
    }

    /// Vrstvy systému, které jsme při návratu z PiP schovali. AVKit je může použít znovu
    /// (další PiP, automatické spuštění), takže se po návratu zase zviditelní.
    private var hiddenByUs: [Weak<CALayer>] = []

    func restoreHiddenLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for item in hiddenByUs { item.value?.isHidden = false }
        CATransaction.commit()
        hiddenByUs = []
    }

    /// Zapamatuje si vrstvy okna těsně před startem PiP.
    func markBaseline() {
        let root = window?.layer ?? layer
        baseline = Set(Self.descendants(of: root).map(ObjectIdentifier.init))
    }

    /// Nově přibylé vrstvy: uvnitř obrazu (vrstva PiP, kontejner mimo Metal a kryt) se schovají,
    /// mimo něj se jen vypíšou, pokud podle jména patří k PiP / AVKitu.
    func hideForeignLayers() -> [String] {
        var found: [String] = []
        let own = Set(Self.descendants(of: metal.layer).map(ObjectIdentifier.init)
                      + Self.descendants(of: cover.layer).map(ObjectIdentifier.init))
        let inside = Set(Self.descendants(of: layer).map(ObjectIdentifier.init))
        for sub in Self.descendants(of: window?.layer ?? layer) {
            let id = ObjectIdentifier(sub)
            guard !baseline.contains(id), !own.contains(id), sub !== layer, sub !== pipLayer, !sub.isHidden else { continue }
            let name = String(describing: type(of: sub)) + (sub.delegate.map { "/" + String(describing: type(of: $0)) } ?? "")
            if inside.contains(id) {
                found.append("uvnitř:" + name)
                sub.isHidden = true
                hiddenByUs.append(Weak(sub))
            } else if ["PictureInPicture", "Placeholder", "PiP", "AV", "PG"].contains(where: { name.contains($0) }) {
                found.append("mimo:" + name)
            }
        }
        return found
    }

    /// Po návratu z PiP systém nechá obraz v přehrávači „naběhnout“ z černé (animace průhlednosti
    /// na vrstvě PiP / jejích podvrstvách): obraz pak problikne tmou. Animace se zruší, obraz je hned vidět.
    /// Vrací, co se našlo (diagnostika).
    func removeFadeAnimations() -> [String] {
        var found: [String] = []
        func isFade(_ layer: CALayer, _ key: String) -> Bool {
            let path = (layer.animation(forKey: key) as? CAPropertyAnimation)?.keyPath ?? key
            return path.contains("opacity") || key.contains("opacity") || key.lowercased().contains("fade")
                || path == "hidden" || path == "backgroundColor"
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Zástupce systému (černé pozadí s nápisem) musí zůstat schovaný: AVKit ho při předání
        // obrazu zase ukazuje a nechává pomalu mizet přes video – to je to „naběhnutí z tmy“.
        for item in hiddenByUs {
            guard let placeholder = item.value else { continue }
            if !placeholder.isHidden { found.append("zástupce znovu vidět:\(type(of: placeholder))") }
            placeholder.removeAllAnimations()
            placeholder.isHidden = true
        }
        let placeholders = Set(hiddenByUs.compactMap { $0.value }.map(ObjectIdentifier.init))
        // Obraz videa (vrstva PiP a její vnitřní vrstvy) a cesta k oknu: jen animace průhlednosti.
        var chain: [CALayer] = Self.descendants(of: pipLayer).filter { !placeholders.contains(ObjectIdentifier($0)) }
        var ancestor: CALayer? = layer
        while let current = ancestor { chain.append(current); ancestor = current.superlayer }
        for sub in chain where !sub.isHidden {
            for key in sub.animationKeys() ?? [] where isFade(sub, key) {
                found.append("\(type(of: sub)):" + key)
                sub.removeAnimation(forKey: key)
            }
        }
        if pipLayer.opacity < 1 {
            found.append("opacity \(pipLayer.opacity)")
            pipLayer.opacity = 1
        }
        CATransaction.commit()
        return found
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { onWindow?() }
    }
}

struct VideoSurface: UIViewRepresentable {
    let player: MPVPlayer

    func makeUIView(context: Context) -> PlayerContainerView {
        let view = PlayerContainerView(pipLayer: player.pip.layer)
        view.metal.onReady = { player.attach($0) }
        view.metal.onResize = { player.reconfigureVideo() }
        player.layerFactory = { [weak view] in view?.metal.freshLayer() ?? MetalLayer() }
        view.onWindow = { player.pip.prepare() }
        view.onLayout = { player.pip.layoutLayer() }
        player.pip.setInlineHidden = { [weak view] hidden in view?.metal.isHidden = hidden }
        player.pip.showCover = { [weak view] image in
            guard let view else { return }
            // Během prolnutí (hideCover) se jen vymění obrázek, prolnutí se nepřeruší.
            if view.cover.alpha < 1, !view.cover.isHidden, let image { view.cover.image = image; return }
            view.cover.layer.removeAllAnimations()
            view.cover.alpha = 1
            if let image { view.cover.image = image } else if view.cover.isHidden { view.cover.image = nil }
            view.cover.isHidden = false
        }
        player.pip.hidePlaceholder = { [weak view] in view?.hideForeignLayers() ?? [] }
        player.pip.markLayers = { [weak view] in view?.markBaseline() }
        player.pip.removeFade = { [weak view] in view?.removeFadeAnimations() ?? [] }
        player.pip.restoreLayers = { [weak view] in view?.restoreHiddenLayers() }
        player.pip.showUnderlay = { [weak view] image in
            guard let view else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            view.underlay.contents = image?.cgImage
            view.underlay.isHidden = image == nil
            CATransaction.commit()
        }
        player.pip.hideCover = { [weak view] in
            guard let view, !view.cover.isHidden else { return }
            // Krátké prolnutí: kryt nezmizí skokem (žádné probliknutí snímku).
            UIView.animate(withDuration: 0.15, animations: { view.cover.alpha = 0 }) { finished in
                guard finished else { return }
                view.cover.isHidden = true
                view.cover.image = nil
                view.cover.alpha = 1
            }
        }
        return view
    }

    func updateUIView(_ uiView: PlayerContainerView, context: Context) {}
}

private final class Weak<T: AnyObject> {
    weak var value: T?
    init(_ value: T) { self.value = value }
}
