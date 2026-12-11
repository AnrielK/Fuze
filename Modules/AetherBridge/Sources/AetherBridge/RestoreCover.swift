import UIKit
import AVFoundation
import CoreImage
@_implementationOnly import AetherEngine

/// Obraz enginu a nad ním kryt, který při návratu z PiP drží aktuální snímek,
/// dokud systém nepředá živé video zpět do aplikace (jinak tam na chvíli probleskne černo).
final class AetherSurfaceView: UIView {
    let video: UIView
    let cover = UIImageView()

    init(video: UIView) {
        self.video = video
        super.init(frame: .zero)
        backgroundColor = .black
        addSubview(video)
        cover.contentMode = .scaleAspectFit
        cover.backgroundColor = .clear
        cover.isHidden = true
        cover.isUserInteractionEnabled = false
        addSubview(cover)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) není podporován") }

    /// Jako přehrávač Fuze (mpv): do šířky jen po výřez displeje (Dynamic Island), výška celá,
    /// poměr stran drží engine (vepíše obraz, nic neořízne).
    override func layoutSubviews() {
        super.layoutSubviews()
        let frame = bounds.inset(by: UIEdgeInsets(top: 0, left: safeAreaInsets.left,
                                                  bottom: 0, right: safeAreaInsets.right))
        video.frame = frame
        cover.frame = frame
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
    }

    func show(_ image: UIImage) {
        // Během prolínání jen vyměnit obrázek, animaci nepřerušovat.
        if !cover.isHidden, cover.alpha < 1 { cover.image = image; return }
        cover.layer.removeAllAnimations()
        cover.alpha = 1
        cover.image = image
        cover.isHidden = false
    }

    func hide(animated: Bool) {
        guard !cover.isHidden else { return }
        guard animated else { reset(); return }
        UIView.animate(withDuration: 0.15, animations: { self.cover.alpha = 0 }) { finished in
            if finished { self.reset() }
        }
    }

    private func reset() {
        cover.layer.removeAllAnimations()
        cover.isHidden = true
        cover.image = nil
        cover.alpha = 1
    }
}

extension AetherHost {
    private static let ciContext = CIContext(options: [.cacheIntermediates: false])
    /// Na pozadí GPU používat nesmí: převod snímku pak jde přes procesor.
    private static let cpuContext = CIContext(options: [.cacheIntermediates: false, .useSoftwareRenderer: true])

    /// Začátek návratu z PiP: kryt se průběžně obnovuje aktuálním snímkem. Na nativní cestě
    /// (AVPlayer) se snímky čtou z přidaného výstupu; než dá první, systém chvíli počká.
    func startCover(then completion: @escaping (Bool) -> Void) {
        liveCover?.cancel()
        coverGeneration += 1
        coverFrames = 0
        restoredFromBackground = UIApplication.shared.applicationState != .active
        attachCoverOutput()
        let native = coverOutput != nil
        coverCompletion = completion
        let started = ContinuousClock.now
        liveCover = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                if let image = self.currentFrame() {
                    self.surface?.show(image)
                    self.coverFrames += 1
                }
                // Okno PiP se pustí, až je kryt připravený (nativní výstup potřebuje chvilku).
                if self.coverCompletion != nil, self.coverFrames > 0 || !native
                    || ContinuousClock.now - started > .milliseconds(400) {
                    self.releaseCoverCompletion()
                }
                try? await Task.sleep(for: .milliseconds(16))
            }
            self?.releaseCoverCompletion()
        }
    }

    /// Po předání obrazu kryt chvíli drží (snímky se dál obnovují) a pak se prolne do živého videa.
    func finishCover() {
        let generation = coverGeneration
        let fromBackground = restoredFromBackground
        Task { [weak self] in
            if UIApplication.shared.applicationState != .active {
                for await _ in NotificationCenter.default.notifications(named: UIApplication.didBecomeActiveNotification) {
                    break
                }
            }
            try? await Task.sleep(for: .milliseconds(fromBackground ? 350 : 150))
            guard let self, self.coverGeneration == generation else { return }
            self.surface?.hide(animated: true)
            try? await Task.sleep(for: .milliseconds(160))
            guard self.coverGeneration == generation else { return }
            self.cancelCover(hide: false)
            self.coverInfo = "Kryt při návratu: \(self.coverFrames) snímků"
                + (fromBackground ? ", z plochy" : "") + " (\(self.routeName))"
        }
    }

    /// Systém čeká na pokyn k návratu; pustit ho právě jednou.
    private func releaseCoverCompletion() {
        let completion = coverCompletion
        coverCompletion = nil
        completion?(true)
    }

    func cancelCover(hide: Bool = true) {
        coverGeneration += 1
        releaseCoverCompletion()
        liveCover?.cancel()
        liveCover = nil
        if let output = coverOutput { coverItem?.remove(output) }
        coverOutput = nil
        coverItem = nil
        if hide { surface?.hide(animated: false) }
    }

    private func attachCoverOutput() {
        if let output = coverOutput { coverItem?.remove(output) }
        coverOutput = nil
        coverItem = nil
        guard engine?.softwarePiPSource == nil,
              let item = engine?.nativePlayerLayer?.player?.currentItem else { return }
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        item.add(output)
        coverOutput = output
        coverItem = item
    }

    /// Snímek, který je teď v obraze: softwarová cesta přímo z vrstvy, nativní z výstupu přehrávače.
    private func currentFrame() -> UIImage? {
        let buffer: CVPixelBuffer?
        if let layer = engine?.softwarePiPSource?.layer {
            buffer = layer.sampleBufferRenderer.displayedPixelBuffer()
        } else if let output = coverOutput {
            let time = output.itemTime(forHostTime: CACurrentMediaTime())
            buffer = output.hasNewPixelBuffer(forItemTime: time)
                ? output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) : nil
        } else {
            buffer = nil
        }
        guard let buffer else { return nil }
        let image = CIImage(cvPixelBuffer: buffer)
        let context = UIApplication.shared.applicationState == .active ? Self.ciContext : Self.cpuContext
        guard let cgImage = context.createCGImage(image, from: image.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
