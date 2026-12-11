import AVKit
import CoreMedia
import CoreImage
import CoreVideo
import UIKit
#if canImport(Libmpv)
import Libmpv
#else
// Fork MPVKit s výstupem vo_avfoundation (Streamyfin) má modul MPVKit.
import MPVKit
#endif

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
    /// Snímek pod vrstvou s videem (nil = schovat); vidět jen tam, kde vrstva zrovna nemá obraz.
    @ObservationIgnored var showUnderlay: ((UIImage?) -> Void)?
    /// Schová zástupný nápis systému, pokud ho AVKit přidal jako vlastní vrstvu; vrací, co našel.
    @ObservationIgnored var hidePlaceholder: (() -> [String])?
    /// Zapamatuje si vrstvy obrazu před startem PiP (co přibude potom, je od systému).
    @ObservationIgnored var markLayers: (() -> Void)?
    /// Zruší animaci „naběhnutí z černé“ na obrazu po návratu z PiP; vrací, co našla.
    @ObservationIgnored var removeFade: (() -> [String])?
    /// Vrátí viditelnost vrstvám systému schovaným při návratu (jinak by AVKitu chyběly příště).
    @ObservationIgnored var restoreLayers: (() -> Void)?
    @ObservationIgnored private var fadeFound: [String] = []

    /// Hlídá prvních ~0,3 s po návratu z PiP každý snímek: systém přidává animaci průhlednosti
    /// až během dokončování přechodu.
    private func suppressFadeIn(seconds: Double = 0.5) {
        for item in removeFade?() ?? [] where !fadeFound.contains(item) { fadeFound.append(item) }
        fadeGeneration += 1
        let generation = fadeGeneration
        Task {
            // Jen kolem předání obrazu z okna PiP; později už by zásah mohl obraz naopak shodit.
            let deadline = Date.now.addingTimeInterval(seconds)
            while Date.now < deadline, generation == fadeGeneration {
                try? await Task.sleep(for: .milliseconds(8))
                guard !isActive || restoring else { return }
                for item in removeFade?() ?? [] where !fadeFound.contains(item) { fadeFound.append(item) }
            }
        }
    }
    @ObservationIgnored private var fadeGeneration = 0

    /// Při předání obrazu z okna PiP zpět do přehrávače systém nechá video v přehrávači naběhnout
    /// z tmy (~130 ms, mimo dosah aplikace). Po celou animaci návratu se proto pod oknem PiP
    /// (nad videem v přehrávači) průběžně obnovuje aktuální snímek; po předání ho chvíli drží
    /// a pak se plynule prolne do živého videa, které už mezitím naběhlo.
    @ObservationIgnored private var liveCover: Task<Void, Never>?

    private func startLiveCover() {
        liveCover?.cancel()
        let player = self.player
        let direct = self.direct
        coverFrames = 0
        restoredFromBackground = UIApplication.shared.applicationState != .active
        liveCover = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                // Přesně to, co vrstva zrovna zobrazuje; screenshot z mpv je jen záloha.
                var image = self.displayedFrame()
                if image == nil { image = direct ? await player?.snapshot() : self.renderer.lastFrameImage() }
                guard !Task.isCancelled else { return }
                if let image {
                    self.showCover?(image)
                    self.coverFrames += 1
                }
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    @ObservationIgnored private var coverFrames = 0
    @ObservationIgnored private lazy var ciContext = CIContext(options: [.cacheIntermediates: false])
    /// Na pozadí GPU používat nesmí: převod snímku pak jde přes procesor.
    @ObservationIgnored private lazy var cpuContext = CIContext(options: [.cacheIntermediates: false, .useSoftwareRenderer: true])
    /// Návrat z PiP začal s aplikací na pozadí (návrat z plochy).
    @ObservationIgnored private var restoredFromBackground = false

    /// Snímek, který vrstva s videem právě ukazuje (iOS 17+), převedený na obrázek.
    private func displayedFrame(maxWidth: CGFloat? = nil) -> UIImage? {
        guard let buffer = layer.sampleBufferRenderer.displayedPixelBuffer() else { return nil }
        var image = CIImage(cvPixelBuffer: buffer)
        // Snímek v paměti má rozměry kódování; u videa s neštvercovými pixely (anamorfní DVD,
        // ořez…) by byl obraz roztažený, proto se výška srovná na zobrazovaný poměr stran.
        let width = min(image.extent.width, maxWidth ?? .infinity)
        let height = (width / videoAspect).rounded()
        if width != image.extent.width || abs(height - image.extent.height) > 1 {
            image = image.transformed(by: CGAffineTransform(scaleX: width / image.extent.width,
                                                            y: height / image.extent.height))
        }
        let context = UIApplication.shared.applicationState == .active ? ciContext : cpuContext
        guard let cgImage = context.createCGImage(image, from: image.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    private func stopLiveCover() {
        let running = liveCover
        liveCover = nil
        let fromBackground = restoredFromBackground
        Task {
            // Z plochy: obraz aplikace se ukáže, až je zase aktivní; do té doby se jen čeká
            // (snímky se dál obnovují) a výdrž je delší, systém tam předává obraz pomaleji.
            if UIApplication.shared.applicationState != .active {
                for await _ in NotificationCenter.default.notifications(named: UIApplication.didBecomeActiveNotification) {
                    break
                }
            }
            // Snímky se obnovují dál (vrstva už ukazuje živé video), takže kryt nezamrzne;
            // přes „naběhnutí z tmy“ a pak prolnutí (0,15 s) do živého obrazu.
            try? await Task.sleep(for: .milliseconds(fromBackground ? 350 : 150))
            guard !self.isActive else { running?.cancel(); return }
            self.hideCover?()
            try? await Task.sleep(for: .milliseconds(160))
            running?.cancel()
            if PlaybackPreferences.skipDiagnostics, self.coverFrames == 0 || fromBackground {
                self.message = "Kryt při návratu: \(self.coverFrames) snímků" + (fromBackground ? ", z plochy" : "") + "."
            }
        }
    }
    /// Co se našlo za zástupce při posledním PiP (diagnostika).
    @ObservationIgnored private var placeholderFound: [String] = []

    /// Zástupný nápis systému se nemá kreslit přes obraz: najít a schovat ho hned po spuštění PiP
    /// (a ještě jednou chvíli potom, kdyby ho AVKit přidal se zpožděním).
    private func suppressPlaceholder() {
        placeholderFound += hidePlaceholder?() ?? []
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            placeholderFound += hidePlaceholder?() ?? []
        }
    }
    @ObservationIgnored private var waitingForMetal = false

    /// Metal má zase obraz, náhled z PiP se může schovat.
    func outputRestored() {
        guard !direct, waitingForMetal, !isActive else { return }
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

    /// Poměr stran videa (pro snímky pod vrstvou a kryt při návratu z PiP).
    func setVideoSize(width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        renderer.setVideoSize(width: width, height: height)
        let aspect = CGFloat(width) / CGFloat(height)
        guard abs(aspect - videoAspect) > 0.001 else { return }
        videoAspect = aspect
        layoutLayer()
    }

    /// Vrstva leží přes plochu přehrávače (do šířky po výřez displeje) a obraz do ní vepíše sama
    /// (`resizeAspect`): široké filmy na celou tu šířku, užší na celou výšku, nic se neořízne. Titulky
    /// (vrstva mpv nad videem) tak můžou být i v černém pruhu pod obrazem.
    func layoutLayer() {
        guard let superlayer = layer.superlayer else { return }
        let bounds = superlayer.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }
        // Ručně vytvořená vrstva má měřítko 1: mpv by obraz i titulky kreslil v bodech, ne
        // v pixelech displeje (rozmazané titulky).
        let scale = superlayer.contentsScale > 1 ? superlayer.contentsScale : UIScreen.main.scale
        if layer.contentsScale != scale { layer.contentsScale = scale }
        // Do šířky jen po výřez (Dynamic Island) na boku displeje; výška celá, poměr stran drží vrstva.
        let insets = (superlayer.delegate as? UIView)?.safeAreaInsets ?? .zero
        let rect = bounds.inset(by: UIEdgeInsets(top: 0, left: insets.left, bottom: 0, right: insets.right)).integral
        guard rect.width > 0, layer.frame != rect else { return }
        CATransaction.begin()
        // Při otočení displeje (i návratu z plochy, která je na výšku) UIKit animuje rozměry
        // přehrávače; samostatná vrstva musí jít stejně, jinak obraz skočí na konečnou velikost
        // dřív než okolí („zvětší se a pak zmenší“).
        let duration = UIView.inheritedAnimationDuration
        if duration > 0 {
            CATransaction.setAnimationDuration(duration)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
        } else {
            CATransaction.setDisableActions(true)
        }
        layer.frame = rect
        CATransaction.commit()
        player?.refreshSubtitleLayout()
    }

    static var isSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

    override init() {
        let layer = AVSampleBufferDisplayLayer()
        self.layer = layer
        renderer = SampleBufferRenderer(layer: layer)
        super.init()
        layer.videoGravity = .resizeAspect
        layer.contentsScale = UIScreen.main.scale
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
        if direct {
            setInlineHidden?(true)
            return
        }
        if let preparedFrame { renderer.enqueueStill(preparedFrame) } else { primePlaceholder() }
    }

    /// Snímek z mezipaměti (obnovuje ho přehrávač). Hned se vloží do vrstvy, takže okno PiP,
    /// které při odchodu na plochu otevře systém, začne aktuálním obrazem místo černé.
    @ObservationIgnored var preparedFrame: CVPixelBuffer? {
        didSet {
            if let preparedFrame, !isActive, !inlineMode { renderer.enqueueStill(preparedFrame) }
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
            + (direct ? ", výstup avfoundation" : "")
            + (fadeFound.isEmpty ? "" : ", návrat: " + fadeFound.prefix(4).joined(separator: " "))
    }

    /// Kreslení do paměti zapnuté předem, už při začátku odchodu na plochu.
    @ObservationIgnored private(set) var preSwitched = false

    /// Začátek odchodu na plochu (fáze „inactive“): přepnout kreslení do paměti hned, aby okno,
    /// které systém otevře, mělo živé video. Obraz na celé ploše jede do té doby přes Metal naplno.
    func preSwitch() {
        guard !isActive, !inlineMode, !preSwitched, let player, player.isLoaded, !player.isPaused else { return }
        preSwitched = true
        renderer.setEnabled(true)
        player.setOutput(software: true)
    }

    /// Návrat bez otevřeného okna (jen ovládací centrum apod.): zpátky na Metal.
    func cancelPreSwitch() {
        guard preSwitched, !isActive else { return }
        preSwitched = false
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
        player.setVideoEnabled(true)
        if !inlineMode && !preSwitched { player.setOutput(software: true) }
        preSwitched = false
    }

    /// Spuštěno odchodem na plochu: neúspěch se nehlásí (video jen hraje dál zvukem).
    @ObservationIgnored private var silent = false

    /// Režim „z paměti“: obraz se i v přehrávači kreslí do vrstvy PiP, takže okno je pořád
    /// připravené a při odchodu na plochu ho systém otevře sám, hned.
    /// Platí i pro výstup AVFoundation (`direct`), kde do vrstvy kreslí přímo mpv.
    private(set) var inlineMode = false

    /// mpv kreslí přes `vo=avfoundation` rovnou do `layer`: výstup se nikdy nepřepíná,
    /// vrstva je zároveň obraz v přehrávači i zdroj okna PiP.
    @ObservationIgnored private(set) var direct = false

    /// Zapne výstup AVFoundation (volá přehrávač před spuštěním mpv).
    func enterDirectMode(hdr: Bool) {
        guard !direct else { return }
        direct = true
        inlineMode = true
        // Zástupné snímky by se pletly se snímky z mpv.
        layer.sampleBufferRenderer.flush(removingDisplayedImage: true) {}
        layer.isHidden = false
        // EDR vždy zapnuté: s vypnutým (pokus o SDR podle přepínače HDR passthrough) bylo okno
        // PiP tmavší i u SDR videa. Přepínač HDR passthrough proto u výstupu AVFoundation neplatí.
        _ = hdr
        layer.wantsExtendedDynamicRangeContent = true
        layoutLayer()
        setInlineHidden?(true)
        startUnderlayKeeper()
    }

    /// U některých videí (změna parametrů obrazu během přehrávání, přepnutí dekodéru…) výstup
    /// AVFoundation vrstvu na okamžik vyprázdní (`flushAndRemoveImage`) a probleskne černá.
    /// Pod vrstvou proto pořád leží nedávný snímek (obnovuje se 4× za sekundu, zmenšený na
    /// velikost vrstvy); místo černé je na okamžik vidět ten.
    @ObservationIgnored private var underlayKeeper: Task<Void, Never>?
    @ObservationIgnored private var emptyFrames = 0

    private func startUnderlayKeeper() {
        underlayKeeper?.cancel()
        underlayKeeper = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, !self.isActive, !self.restoring,
                      UIApplication.shared.applicationState == .active,
                      self.player?.isLoaded == true else { continue }
                if let image = self.displayedFrame(maxWidth: max(self.layer.bounds.width * UIScreen.main.scale, 640)) {
                    self.showUnderlay?(image)
                } else if self.player?.isPaused == false {
                    // Vrstva nic neukazuje, i když video hraje: tohle je to probliknutí.
                    self.emptyFrames += 1
                    if PlaybackPreferences.skipDiagnostics {
                        self.message = "Prázdný obraz vrstvy: \(self.emptyFrames)× (poměr \(String(format: "%.3f", self.videoAspect)))"
                    }
                }
            }
        }
    }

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
        renderer.resetFrameCount()
        renderer.setEnabled(true)
        layer.isHidden = false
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
        if let paused, let timebase { CMTimebaseSetRate(timebase, rate: paused ? 0 : 1) }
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
        // Z paměti se kreslí dál i v přehrávači, Metal se neobnovuje. Jen kryt přes doznívající
        // nápis systému („This video is playing in picture in picture“) se po chvíli sundá.
        if inlineMode {
            stopLiveCover()
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                guard !self.isActive else { return }
                if !self.direct { self.showUnderlay?(nil) }
                self.restoreLayers?()
            }
            return
        }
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
            if let image = self.renderer.lastFrameImage() { self.showCover?(image) }
            self.waitingForMetal = true
            self.setInlineHidden?(false)
            self.player?.setOutput(software: false)
            // `vo-configured` se při přepnutí výstupu nemusí změnit (bylo „yes“ už předtím), proto se
            // Metal výstup hlídá přímo; kryt nečeká zbytečně celé 3 s.
            let deadline = Date.now.addingTimeInterval(3)
            while Date.now < deadline, self.waitingForMetal, !self.isActive {
                try? await Task.sleep(for: .milliseconds(40))
                if self.player?.metalOutputRunning == true {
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
            // Během PiP je v přehrávači jen černé pozadí se systémovou hláškou (jako v iOS),
            // žádný poslední snímek pod ní.
            showUnderlay?(nil)
            player?.setPiPSubtitles(true)
            markLayers?()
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
            // Zástupný obrázek systému zůstává během PiP vidět; schová se až při návratu,
            // aby nedoznível přes obraz.
            placeholderFound = []
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        MainActor.assumeIsolated {
            restoring = true
            placeholderFound += hidePlaceholder?() ?? []
            fadeFound = []
            // Hlídá celou animaci návratu (předání obrazu přijde až na jejím konci).
            if inlineMode { suppressFadeIn(seconds: 2) }
            var unique: [String] = []
            for name in placeholderFound where !unique.contains(name) { unique.append(name) }
            let hidden = unique.contains { $0.hasPrefix("uvnitř:") }
            if PlaybackPreferences.skipDiagnostics {
                message = "Zástupce PiP: " + (unique.isEmpty ? "nic nového ve vrstvách" : unique.prefix(8).joined(separator: ", "))
                    + (hidden ? "" : " – nenalezen")
            }
            // Z paměti / AVFoundation: žádný kryt přes obraz. Pod vrstvu s videem se jen podloží
            // aktuální snímek, aby v okamžiku předání obrazu z okna PiP nebylo vidět černo.
            if inlineMode {
                completionHandler(true)
                startLiveCover()
                return
            }
            // Metal: ještě před animací zpět místo nápisu systému aktuální snímek (sundá ho restoreOutput).
            _ = hidden
            showCover?(renderer.lastFrameImage())
            completionHandler(true)
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        MainActor.assumeIsolated {
            // Zavření křížkem video zastaví; návrat do aplikace (tlačítkem v PiP i otevřením
            // aplikace) ho nechá hrát.
            let returned = restoring || UIApplication.shared.applicationState != .background
            player?.setPiPSubtitles(false)
            let diagnostics = message
            finish(resume: returned, message: nil)
            if returned, direct || inlineMode {
                if PlaybackPreferences.skipDiagnostics { message = diagnostics }
                suppressFadeIn(seconds: 0.5)
            }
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

/// Obal pro completion handler z AVKitu (volá se jednou, na hlavním vlákně).
private struct UncheckedSendable<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
