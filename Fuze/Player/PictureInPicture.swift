import AVKit
import CoreMedia
import CoreImage
import CoreVideo
import UIKit
import Libmpv

/// Softwarové kreslení libmpv do `AVSampleBufferDisplayLayer`, se kterou umí pracovat systémové PiP.
/// Kreslí se v malém rozlišení, protože PiP okno je malé a vše počítá procesor.
final class SampleBufferRenderer: @unchecked Sendable {
    let layer: AVSampleBufferDisplayLayer

    private let queue = DispatchQueue(label: "com.anrielk.fuze.pip-render", qos: .userInteractive)
    private let lock = NSLock()
    private var context: OpaquePointer?
    private var videoSize = CGSize(width: 16, height: 9)
    private var pool: CVPixelBufferPool?
    private var poolSize = (width: 0, height: 0)
    private var format: CMVideoFormatDescription?
    private var rendered = 0
    private var last: CVPixelBuffer?
    private static let imageContext = CIContext()

    /// Snímek jako obrázek (kryt při návratu z PiP).
    static func image(from buffer: CVPixelBuffer) -> UIImage? {
        guard let image = imageContext.createCGImage(CIImage(cvPixelBuffer: buffer),
                                                     from: CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(buffer),
                                                                  height: CVPixelBufferGetHeight(buffer))) else { return nil }
        return UIImage(cgImage: image)
    }

    /// Poslední snímek z PiP jako obrázek; drží se na displeji, dokud Metal nenaběhne.
    func lastFrameImage() -> UIImage? {
        lock.lock()
        let buffer = last
        lock.unlock()
        guard let buffer,
              let image = Self.imageContext.createCGImage(CIImage(cvPixelBuffer: buffer),
                                                          from: CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(buffer),
                                                                       height: CVPixelBufferGetHeight(buffer)))
        else { return nil }
        return UIImage(cgImage: image)
    }
    private var enabled = false
    /// Největší velikost snímku: 960×540 pro samotné PiP, větší, když se z paměti kreslí i obraz v přehrávači.
    private var maxSize = CGSize(width: 960, height: 540)

    func setMaxSize(_ size: CGSize) {
        lock.lock()
        maxSize = size
        lock.unlock()
    }

    /// Mimo PiP se do vrstvy nic neposílá, aby nad obrazem nezůstal starý snímek.
    func setEnabled(_ value: Bool) {
        lock.lock()
        enabled = value
        lock.unlock()
    }

    /// Počet už vykreslených snímků; PiP se spouští až s obrazem.
    var frameCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return rendered
    }

    init(layer: AVSampleBufferDisplayLayer) {
        self.layer = layer
    }

    /// Připravený snímek z mezipaměti: okno PiP má hned co ukázat, živé snímky přijdou po něm.
    func enqueueStill(_ buffer: CVPixelBuffer) {
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format)
        guard let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer, formatDescription: format,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed { renderer.flush() }
        renderer.enqueue(sample)
        lock.lock()
        rendered += 1
        last = buffer
        lock.unlock()
    }

    func resetFrameCount() {
        lock.lock()
        rendered = 0
        lock.unlock()
    }

    func setVideoSize(width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        lock.lock()
        videoSize = CGSize(width: width, height: height)
        lock.unlock()
    }

    /// Volá se po `mpv_initialize` a před `loadfile`.
    func attach(_ mpv: OpaquePointer) -> Bool {
        var created: OpaquePointer?
        let result = "sw".withCString { api -> Int32 in
            var params = [
                mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: UnsafeMutableRawPointer(mutating: api)),
                mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil),
            ]
            return mpv_render_context_create(&created, mpv, &params)
        }
        guard result >= 0, let created else { return false }
        queue.sync { context = created }
        mpv_render_context_set_update_callback(created, { raw in
            guard let raw else { return }
            Unmanaged<SampleBufferRenderer>.fromOpaque(raw).takeUnretainedValue().scheduleRender()
        }, Unmanaged.passUnretained(self).toOpaque())
        return true
    }

    /// Musí proběhnout před zničením jádra mpv. Další snímky se už nekreslí.
    func detach() {
        queue.sync {
            if let context { mpv_render_context_free(context) }
            context = nil
        }
    }

    private func scheduleRender() {
        queue.async { self.render() }
    }

    private func targetSize() -> (width: Int, height: Int) {
        lock.lock()
        let size = videoSize
        let limit = maxSize
        lock.unlock()
        let scale = min(limit.width / size.width, limit.height / size.height, 1)
        let width = max(Int(size.width * scale) & ~1, 16)
        let height = max(Int(size.height * scale) & ~1, 16)
        return (width, height)
    }

    private func render() {
        guard let context else { return }
        let flags = mpv_render_context_update(context)
        guard flags & UInt64(MPV_RENDER_UPDATE_FRAME.rawValue) != 0 else { return }

        let size = targetSize()
        if pool == nil || poolSize != size {
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: size.width,
                kCVPixelBufferHeightKey as String: size.height,
                kCVPixelBufferBytesPerRowAlignmentKey as String: 64,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            ]
            pool = nil
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
            poolSize = size
            format = nil
        }
        guard let pool else { return }
        var created: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &created)
        guard let buffer = created else { return }

        CVPixelBufferLockBaseAddress(buffer, [])
        var stride = CVPixelBufferGetBytesPerRow(buffer)
        var dimensions: [Int32] = [Int32(size.width), Int32(size.height)]
        let result: Int32 = "bgra".withCString { name in
            dimensions.withUnsafeMutableBufferPointer { dims in
                withUnsafeMutablePointer(to: &stride) { stridePointer in
                    var params = [
                        mpv_render_param(type: MPV_RENDER_PARAM_SW_SIZE, data: UnsafeMutableRawPointer(dims.baseAddress)),
                        mpv_render_param(type: MPV_RENDER_PARAM_SW_FORMAT, data: UnsafeMutableRawPointer(mutating: name)),
                        mpv_render_param(type: MPV_RENDER_PARAM_SW_STRIDE, data: UnsafeMutableRawPointer(stridePointer)),
                        mpv_render_param(type: MPV_RENDER_PARAM_SW_POINTER, data: CVPixelBufferGetBaseAddress(buffer)),
                        mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil),
                    ]
                    return mpv_render_context_render(context, &params)
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        guard result >= 0 else { return }

        if format == nil {
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format)
        }
        guard let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer, formatDescription: format,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        lock.lock()
        let active = enabled
        lock.unlock()
        guard active else { return }
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed { renderer.flush() }
        renderer.enqueue(sample)
        lock.lock()
        rendered += 1
        last = buffer
        lock.unlock()
    }
}

/// Obraz v obraze. Hraje dál stejná instance mpv, jen se jí přepne výstup z Metalu
/// na kreslení do paměti (`vo=libmpv`), odkud jdou snímky do vrstvy pro systémové PiP.
/// Nic se tak znovu nenačítá ze sítě a zvuk ani pozice se nepřeruší.
@MainActor
@Observable
final class PiPController: NSObject {
    private(set) var isActive = false
    /// Okno se teprve otevírá (přepíná se výstup a čeká na první snímek).
    private(set) var isStarting = false
    /// Proč se obraz v obraze nespustil.
    var message: String?

    @ObservationIgnored let layer: AVSampleBufferDisplayLayer
    @ObservationIgnored let renderer: SampleBufferRenderer
    @ObservationIgnored weak var player: MPVPlayer?
    @ObservationIgnored private var controller: AVPictureInPictureController?
    @ObservationIgnored private var timebase: CMTimebase?
    @ObservationIgnored private var restoring = false
    @ObservationIgnored private var starting: Task<Void, Never>?
    @ObservationIgnored private var videoAspect: CGFloat = 16 / 9
    /// Skryje obraz v přehrávači, aby pod PiP nezůstal zamrzlý poslední snímek.
    @ObservationIgnored var setInlineHidden: ((Bool) -> Void)?
    /// Neprůhledný kryt nad vrstvou PiP: zakryje systémový nápis „video hraje v PiP“.
    /// `nil` = černý kryt, obrázek = poslední snímek, `hideCover` kryt schová.
    @ObservationIgnored var showCover: ((UIImage?) -> Void)?
    @ObservationIgnored var hideCover: (() -> Void)?
    @ObservationIgnored private var waitingForMetal = false

    /// Metal má zase obraz, náhled z PiP se může schovat.
    func outputRestored() {
        guard waitingForMetal, !isActive else { return }
        waitingForMetal = false
        Task {
            // Krátká rezerva, než se první snímek opravdu objeví na displeji.
            try? await Task.sleep(for: .milliseconds(150))
            guard !isActive else { return }
            layer.sampleBufferRenderer.flush(removingDisplayedImage: true) {}
            // Vrstva zůstává v okně se snímkem, aby PiP šlo zase otevřít samo.
            if let preparedFrame { renderer.enqueueStill(preparedFrame) } else { primePlaceholder() }
            hideCover?()
        }
    }

    /// Systém bere velikost PiP okna i animaci z rámu vrstvy, proto má přesně poměr stran videa.
    func setVideoSize(width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        renderer.setVideoSize(width: width, height: height)
        let aspect = CGFloat(width) / CGFloat(height)
        guard abs(aspect - videoAspect) > 0.001 else { return }
        videoAspect = aspect
        layoutLayer()
    }

    func layoutLayer() {
        guard let bounds = layer.superlayer?.bounds, bounds.width > 0, bounds.height > 0 else { return }
        let rect = AVMakeRect(aspectRatio: CGSize(width: videoAspect, height: 1), insideRect: bounds)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = rect.integral
        CATransaction.commit()
    }

    static var isSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

    override init() {
        let layer = AVSampleBufferDisplayLayer()
        self.layer = layer
        renderer = SampleBufferRenderer(layer: layer)
        super.init()
        layer.videoGravity = .resizeAspect
        layer.isHidden = false
        var created: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: nil, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &created)
        if let created {
            CMTimebaseSetTime(created, time: CMClockGetTime(CMClockGetHostTimeClock()))
            CMTimebaseSetRate(created, rate: 1)
            layer.controlTimebase = created
            timebase = created
        }
    }

    /// Vytvoří se, až je vrstva v okně.
    func prepare() {
        guard controller == nil, Self.isSupported else { return }
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: layer, playbackDelegate: self)
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.requiresLinearPlayback = false
        // Při odchodu na plochu může systém okno otevřít sám (přehrávač ho připraví ve fázi „inactive“).
        controller.canStartPictureInPictureAutomaticallyFromInline = PlaybackPreferences.autoPiP
        self.controller = controller
        if let preparedFrame { renderer.enqueueStill(preparedFrame) } else { primePlaceholder() }
    }

    /// Snímek z mezipaměti (obnovuje ho přehrávač). Hned se vloží do vrstvy, takže okno PiP,
    /// které při odchodu na plochu otevře systém, začne aktuálním obrazem místo černé.
    @ObservationIgnored var preparedFrame: CVPixelBuffer? {
        didSet {
            if let preparedFrame, !isActive, !inlineMode, !usesDecoder { renderer.enqueueStill(preparedFrame) }
        }
    }

    /// Černý snímek, dokud není z mezipaměti žádný (vrstva bez snímku PiP neotevře).
    private func primePlaceholder() {
        var created: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary
        CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA, attributes, &created)
        guard let buffer = created else { return }
        CVPixelBufferLockBaseAddress(buffer, [])
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            for row in 0..<360 {
                let line = base.advanced(by: row * stride).assumingMemoryBound(to: UInt32.self)
                for column in 0..<640 { line[column] = 0xFF00_0000 }   // BGRA: černá, neprůhledná
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        renderer.enqueueStill(buffer)
    }

    /// Stav pro diagnostiku (proč se okno samo neotevřelo).
    var debugState: String {
        guard let controller else { return "bez ovladače PiP" }
        return "možné \(controller.isPictureInPicturePossible ? "ano" : "ne"), samo \(controller.canStartPictureInPictureAutomaticallyFromInline ? "ano" : "ne"), "
            + "snímků \(renderer.frameCount), vrstva \(layer.sampleBufferRenderer.status == .failed ? "chyba" : "ok"), "
            + "pauza \(player?.isPaused == true ? "ano" : "ne")"
            + (usesDecoder ? ", mezipaměť: \(decoder?.status ?? "-")" : "")
    }

    // MARK: Druhý dekodér (z mezipaměti mpv)

    @ObservationIgnored private var decoder: PiPCacheDecoder?
    /// Okno teď plní druhý dekodér (mpv obraz nekreslí, jen drží data a hraje zvuk).
    @ObservationIgnored private(set) var usesDecoder = false
    /// mpv má vypnutý výstup obrazu (`vo=null`), video se ale dál čte do mezipaměti.
    @ObservationIgnored private var nullOutput = false

    private var decoderEnabled: Bool { PlaybackPreferences.pipCacheDecoder }

    /// Spustí druhý dekodér od aktuální pozice. Výstup mpv se nemění.
    private func startDecoder() {
        guard let player else { return }
        if decoder == nil {
            let cache = player.cacheAccess
            decoder = PiPCacheDecoder(dump: { start, end, path in cache.dump(from: start, to: end, path: path) },
                                      cacheEnd: { cache.cacheEnd() },
                                      probe: { cache.dumpStart(at: $0) },
                                      clock: { cache.audioClock() }, layer: layer, timebase: timebase)
        }
        usesDecoder = true
        renderer.setEnabled(false)
        let clock = player.audioClock
        decoder?.update(time: clock, paused: player.isPaused, speed: player.speed)
        decoder?.start(at: clock)
    }

    private func stopDecoder() {
        decoder?.stop()
        usesDecoder = false
    }

    /// Hodiny pro druhý dekodér (čas, pauza, rychlost mpv).
    /// Hodiny jdou podle zvuku: čas mpv (`time-pos`) se s vypnutým obrazem posouvá skokově,
    /// podle toho, jak mpv stíhá vlastní video, a okno by se pak zasekávalo spolu s ním.
    func clockChanged() {
        guard usesDecoder, let player else { return }
        decoder?.update(time: player.audioClock, paused: player.isPaused, speed: player.speed)
    }

    /// Obraz mpv vypnout (na pozadí Metal kreslit nesmí); s druhým dekodérem jen `vo=null`,
    /// aby se video dál četlo do mezipaměti, jinak jako dřív `vid=no`.
    func prepareForBackground() {
        guard let player else { return }
        if usesDecoder || (decoderEnabled && !inlineMode && !preSwitched) {
            guard !nullOutput else { return }
            nullOutput = true
            player.setNullOutput()
        } else if !inlineMode && !preSwitched {
            player.setVideoEnabled(false)
        }
    }

    /// Vrstva zase s připraveným snímkem (dekodér ji při startu vyprázdnil).
    private func refillLayer() {
        if let preparedFrame { renderer.enqueueStill(preparedFrame) } else { primePlaceholder() }
    }

    /// Kreslení do paměti zapnuté předem, už při začátku odchodu na plochu.
    @ObservationIgnored private(set) var preSwitched = false

    /// Začátek odchodu na plochu (fáze „inactive“): přepnout kreslení do paměti hned, aby okno,
    /// které systém otevře, mělo živé video. Obraz na celé ploše jede do té doby přes Metal naplno.
    func preSwitch() {
        guard !isActive, !inlineMode, !preSwitched, let player, player.isLoaded, !player.isPaused else { return }
        preSwitched = true
        // Druhý dekodér: obraz na displeji jede dál přes Metal, nic se nepřepíná.
        if decoderEnabled { return startDecoder() }
        renderer.setEnabled(true)
        player.setOutput(software: true)
    }

    /// Návrat bez otevřeného okna (jen ovládací centrum apod.): zpátky na Metal.
    func cancelPreSwitch() {
        guard preSwitched, !isActive else { return }
        preSwitched = false
        if usesDecoder {
            stopDecoder()
            refillLayer()
            if nullOutput {
                nullOutput = false
                player?.setOutput(software: false)
            }
            return
        }
        restoreOutput()
    }

    /// Okno otevřel systém sám: teprve teď se přepne kreslení do paměti (na pozadí smí).
    private func beginSystemStart() {
        isActive = true
        isStarting = false
        restoring = false
        starting?.cancel()
        starting = nil
        renderer.setEnabled(true)
        setInlineHidden?(true)
        guard let player else { return }
        if inlineMode {
            player.setVideoEnabled(true)
        } else if decoderEnabled || usesDecoder {
            if !usesDecoder { startDecoder() }
            if !nullOutput {
                nullOutput = true
                player.setNullOutput()
            }
        } else {
            player.setVideoEnabled(true)
            if !preSwitched { player.setOutput(software: true) }
        }
        preSwitched = false
    }

    /// Spuštěno odchodem na plochu: neúspěch se nehlásí (video jen hraje dál zvukem).
    @ObservationIgnored private var silent = false

    /// Režim „z paměti“: obraz se i v přehrávači kreslí do vrstvy PiP, takže okno je pořád
    /// připravené a při odchodu na plochu ho systém otevře sám, hned.
    private(set) var inlineMode = false

    /// Zapne kreslení z paměti (po načtení videa). Metal se nepoužívá.
    func enterInlineMode() {
        guard !inlineMode, !isActive, let player else { return }
        inlineMode = true
        renderer.setMaxSize(CGSize(width: 1920, height: 1080))
        layoutLayer()
        renderer.resetFrameCount()
        renderer.setEnabled(true)
        layer.isHidden = false
        setInlineHidden?(true)
        player.setOutput(software: true, maxWidth: 1920)
    }

    /// Přepne výstup do paměti a PiP okno otevře, jakmile je první snímek a systém PiP dovolí.
    func start(automatic: Bool = false) {
        silent = automatic
        // Z paměti už se kreslí: okno se otevře rovnou.
        if inlineMode {
            guard !isActive, let controller, controller.isPictureInPicturePossible else { return }
            controller.invalidatePlaybackState()
            controller.startPictureInPicture()
            return
        }
        guard !isActive, let player else { return }
        message = nil
        guard let controller else {
            message = "Obraz v obraze není v tomto zařízení dostupný."
            return
        }
        isActive = true
        isStarting = true
        restoring = false
        waitingForMetal = false
        layoutLayer()
        layer.isHidden = false
        if decoderEnabled {
            startDecoderPiP(controller)
            return
        }
        renderer.resetFrameCount()
        renderer.setEnabled(true)
        // Snímek z mezipaměti hned: okno se může otevřít dřív, než naběhne kreslení do paměti.
        if let still = preparedFrame { renderer.enqueueStill(still) }
        player.setOutput(software: true)
        let renderer = renderer
        starting = Task { [weak self] in
            let deadline = Date.now.addingTimeInterval(20)
            while Date.now < deadline, !Task.isCancelled {
                // Systém už okno otevřel sám (automaticky při odchodu na plochu).
                if controller.isPictureInPictureActive {
                    self?.starting = nil
                    return
                }
                if renderer.frameCount > 0 && controller.isPictureInPicturePossible {
                    self?.starting = nil
                    controller.invalidatePlaybackState()
                    controller.startPictureInPicture()
                    return
                }
                try? await Task.sleep(for: .milliseconds(30))
            }
            guard let self, !Task.isCancelled else { return }
            let frames = renderer.frameCount
            let reason = frames == 0 ? "žádný obraz"
                : "systém PiP nepovolil, snímků \(frames), vrstva \(Int(self.layer.frame.width))×\(Int(self.layer.frame.height))"
            self.finish(resume: true, message: self.silent ? nil : "Obraz v obraze se nespustil (\(reason)).")
        }
    }

    /// Tlačítko v přehrávači s druhým dekodérem: okno se otevře, jakmile má dekodér snímky.
    /// Když do 4 s žádné nemá (nepodporovaný kodek…), použije se kreslení do paměti.
    private func startDecoderPiP(_ controller: AVPictureInPictureController) {
        if !usesDecoder { startDecoder() }
        // Vrstva má připravený snímek (nebo černou): okno se otevře hned, dekodér ho pak plní.
        if controller.isPictureInPicturePossible {
            controller.invalidatePlaybackState()
            controller.startPictureInPicture()
        }
        starting = Task { [weak self] in
            let deadline = Date.now.addingTimeInterval(4)
            while Date.now < deadline, !Task.isCancelled {
                guard let self else { return }
                if controller.isPictureInPictureActive { self.starting = nil; return }
                if (self.decoder?.frameCount ?? 0) > 0 && controller.isPictureInPicturePossible {
                    self.starting = nil
                    controller.invalidatePlaybackState()
                    controller.startPictureInPicture()
                    return
                }
                try? await Task.sleep(for: .milliseconds(30))
            }
            guard let self, !Task.isCancelled, let player = self.player else { return }
            // Záloha: dosavadní cesta přes kreslení do paměti.
            self.stopDecoder()
            self.renderer.resetFrameCount()
            self.renderer.setEnabled(true)
            player.setOutput(software: true)
            let renderer = self.renderer
            self.starting = Task { [weak self] in
                let deadline = Date.now.addingTimeInterval(16)
                while Date.now < deadline, !Task.isCancelled {
                    if renderer.frameCount > 0 && controller.isPictureInPicturePossible {
                        self?.starting = nil
                        controller.startPictureInPicture()
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(30))
                }
                guard let self, !Task.isCancelled else { return }
                self.finish(resume: true, message: self.silent ? nil : "Obraz v obraze se nespustil.")
            }
        }
    }

    func stop() {
        if let starting {
            starting.cancel()
            self.starting = nil
            finish(resume: true, message: nil)
        } else if isActive {
            controller?.stopPictureInPicture()
        }
    }

    /// Hlavní přehrávač změnil pauzu, pozici nebo délku.
    /// Stav se hlásí i mimo PiP: systém okno při odchodu na plochu otevře sám jen u videa,
    /// o kterém ví, že hraje (jinak si pamatuje stav z doby před spuštěním = pauza).
    func playbackChanged(paused: Bool? = nil) {
        clockChanged()
        if !usesDecoder, let paused, let timebase { CMTimebaseSetRate(timebase, rate: paused ? 0 : 1) }
        guard isActive || paused != nil else { return }
        controller?.invalidatePlaybackState()
    }

    private func finish(resume: Bool, message text: String?) {
        guard isActive else { return }
        isActive = false
        isStarting = false
        preSwitched = false
        if !resume { player?.pause() }
        message = text
        // Z paměti se kreslí dál i v přehrávači, Metal se neobnovuje.
        if inlineMode { return }
        restoreOutput()
    }

    /// Metal výstup se smí vytvořit, až je aplikace zase aktivní, jinak obraz zamrzne
    /// (zvuk a titulky jedou dál). Do té doby se kreslí dál do skryté vrstvy.
    private func restoreOutput() {
        Task { [weak self] in
            if UIApplication.shared.applicationState != .active {
                for await _ in NotificationCenter.default.notifications(named: UIApplication.didBecomeActiveNotification) {
                    break
                }
            }
            try? await Task.sleep(for: .milliseconds(50))
            guard let self, !self.isActive else { return }
            // Poslední snímek z PiP zůstane vidět, dokud Metal nevykreslí nový obraz.
            self.renderer.setEnabled(false)
            if self.usesDecoder {
                let last = self.decoder?.lastFrame
                if PlaybackPreferences.skipDiagnostics, let status = self.decoder?.status {
                    self.message = "PiP z mezipaměti: \(status)"
                }
                self.stopDecoder()
                if let last, let image = SampleBufferRenderer.image(from: last) { self.showCover?(image) }
            } else if let image = self.renderer.lastFrameImage() { self.showCover?(image) }
            self.nullOutput = false
            self.waitingForMetal = true
            self.setInlineHidden?(false)
            self.player?.setOutput(software: false)
            // `vo-configured` se při přechodu z `vo=null` nemusí přepnout (bylo „yes“ už předtím),
            // proto se Metal výstup hlídá přímo; kryt nečeká zbytečně celé 3 s.
            let deadline = Date.now.addingTimeInterval(3)
            while Date.now < deadline, self.waitingForMetal, !self.isActive {
                try? await Task.sleep(for: .milliseconds(40))
                if self.player?.metalOutputRunning == true {
                    // Dva snímky na vykreslení prvního obrazu.
                    try? await Task.sleep(for: .milliseconds(60))
                    break
                }
            }
            self.outputRestored()
        }
    }
}

extension PiPController: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        MainActor.assumeIsolated {
            setInlineHidden?(true)
            // Okno otevřel systém sám při odchodu na plochu.
            if !isActive { beginSystemStart() }
        }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        // Během PiP zůstane vidět systémový zástupný obrázek; kryt s posledním snímkem
        // přijde až při návratu, aby nepoblikával.
        MainActor.assumeIsolated {
            starting?.cancel()
            starting = nil
            isStarting = false
            // Okno plní druhý dekodér: mpv obraz nekreslí (Metal by na pozadí stejně nesměl).
            if usesDecoder && !nullOutput {
                nullOutput = true
                player?.setNullOutput()
            }
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        MainActor.assumeIsolated {
            restoring = true
            // Ještě před animací zpět: místo nápisu systému bude vidět aktuální snímek.
            if !inlineMode { showCover?(renderer.lastFrameImage()) }
        }
        completionHandler(true)
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        MainActor.assumeIsolated {
            // Zavření křížkem video zastaví; návrat do aplikace (tlačítkem v PiP i otevřením
            // aplikace) ho nechá hrát.
            let returned = restoring || UIApplication.shared.applicationState != .background
            finish(resume: returned, message: nil)
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                                failedToStartPictureInPictureWithError error: Error) {
        MainActor.assumeIsolated {
            starting?.cancel()
            starting = nil
            finish(resume: true, message: silent ? nil : "Obraz v obraze se nespustil: \(error.localizedDescription)")
        }
    }
}

extension PiPController: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                                setPlaying playing: Bool) {
        MainActor.assumeIsolated { playing ? player?.play() : player?.pause() }
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        MainActor.assumeIsolated {
            guard let player, player.duration > 0, let timebase else {
                return CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
            }
            let now = CMTimebaseGetTime(timebase).seconds
            return CMTimeRange(start: CMTime(seconds: now - player.time, preferredTimescale: 1000),
                               duration: CMTime(seconds: player.duration, preferredTimescale: 1000))
        }
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        MainActor.assumeIsolated { player?.isPaused ?? true }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                                didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                                skipByInterval skipInterval: CMTime,
                                                completion completionHandler: @escaping () -> Void) {
        MainActor.assumeIsolated { player?.skip(skipInterval.seconds) }
        completionHandler()
    }
}
