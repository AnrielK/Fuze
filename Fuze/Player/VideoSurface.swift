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

final class MetalView: UIView {
    override class var layerClass: AnyClass { MetalLayer.self }
    var onReady: ((CAMetalLayer) -> Void)?
    var onResize: (() -> Void)?
    private var lastSize = CGSize.zero
    private var resizeTask: Task<Void, Never>?

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let metal = layer as? CAMetalLayer, bounds.width > 1, bounds.height > 1 else { return }
        metal.contentsScale = window?.screen.nativeScale ?? traitCollection.displayScale
        metal.drawableSize = CGSize(width: bounds.width * metal.contentsScale,
                                    height: bounds.height * metal.contentsScale)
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
                metal.drawableSize = self.lastSize
                self.onResize?()
            }
        }
    }
}

/// Pod Metal vrstvou je schovaná vrstva pro obraz v obraze, systém ji potřebuje mít v okně.
final class PlayerContainerView: UIView {
    let metal = MetalView()
    private let pipLayer: CALayer
    var onWindow: (() -> Void)?
    var onLayout: (() -> Void)?

    init(pipLayer: CALayer) {
        self.pipLayer = pipLayer
        super.init(frame: .zero)
        backgroundColor = .black
        metal.backgroundColor = .black
        addSubview(metal)
        // Nad obrazem mpv: bez snímků je průhledná, při spouštění PiP v ní běží náhled.
        layer.addSublayer(pipLayer)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        metal.frame = bounds
        // Rám vrstvy pro PiP určuje PiPController podle poměru stran videa.
        if let onLayout { onLayout() } else { pipLayer.frame = bounds }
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
        view.onWindow = { player.pip.prepare() }
        view.onLayout = { player.pip.layoutLayer() }
        player.pip.setInlineHidden = { [weak view] hidden in view?.metal.isHidden = hidden }
        return view
    }

    func updateUIView(_ uiView: PlayerContainerView, context: Context) {}
}
