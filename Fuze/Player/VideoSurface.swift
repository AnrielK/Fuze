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
                try? await Task.sleep(for: .milliseconds(350))
                // Na pozadí iOS mění rozměry kvůli snímkům obrazovky; tam se obraz nezapíná.
                guard !Task.isCancelled, let self, UIApplication.shared.applicationState != .background else { return }
                metal.drawableSize = self.lastSize
                self.onResize?()
            }
        }
    }
}

struct VideoSurface: UIViewRepresentable {
    let player: MPVPlayer

    func makeUIView(context: Context) -> MetalView {
        let view = MetalView()
        view.backgroundColor = .black
        view.onReady = { player.attach($0) }
        view.onResize = { player.reconfigureVideo() }
        return view
    }

    func updateUIView(_ uiView: MetalView, context: Context) {}
}
