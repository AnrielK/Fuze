import AVKit
import CoreMedia
import CoreVideo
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

    /// Počet už vykreslených snímků; PiP se spouští až s obrazem.
    var frameCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return rendered
    }

    init(layer: AVSampleBufferDisplayLayer) {
        self.layer = layer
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
        lock.unlock()
        let scale = min(960 / size.width, 540 / size.height, 1)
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
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed { renderer.flush() }
        renderer.enqueue(sample)
        lock.lock()
        rendered += 1
        lock.unlock()
    }
}

/// Obraz v obraze: během PiP hraje druhá instance mpv, která kreslí do vrstvy pro systém.
/// Hlavní přehrávač mezitím stojí a po návratu pokračuje od místa, kde PiP skončilo.
@MainActor
@Observable
final class PiPController: NSObject {
    private(set) var isActive = false
    private(set) var time: Double = 0
    private(set) var duration: Double = 0
    private(set) var isPaused = false
    /// Proč se obraz v obraze nespustil.
    var message: String?

    @ObservationIgnored let layer = AVSampleBufferDisplayLayer()
    @ObservationIgnored private var controller: AVPictureInPictureController?
    @ObservationIgnored private var core: MPVCore?
    @ObservationIgnored private var renderer: SampleBufferRenderer?
    @ObservationIgnored private var timebase: CMTimebase?
    @ObservationIgnored private var restoring = false
    @ObservationIgnored private var starting: Task<Void, Never>?
    /// Hlavní přehrávač převezme pozici; `resume` značí návrat do aplikace.
    @ObservationIgnored var onFinish: ((_ time: Double, _ resume: Bool) -> Void)?
    @ObservationIgnored var onEnded: (() -> Void)?

    static var isSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

    override init() {
        super.init()
        layer.videoGravity = .resizeAspect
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
        self.controller = controller
    }

    /// Spustí druhý přehrávač a PiP okno otevře, jakmile má první snímek a systém PiP dovolí.
    func start(url: URL, headers: [String: String], at time: Double, options: [String: String]) {
        guard !isActive else { return }
        message = nil
        guard let controller else {
            message = "Obraz v obraze není v tomto zařízení dostupný."
            return
        }
        let renderer = SampleBufferRenderer(layer: layer)
        var all = options
        all["start"] = String(format: "%.2f", time)
        self.time = time
        isPaused = false
        let core = MPVCore(output: .software(renderer), url: url, headers: headers, start: 0,
                           languages: [], extra: all) { [weak self] in self?.handle($0) }
        guard let core else {
            message = "Obraz v obraze: přehrávač se nepodařilo spustit."
            return
        }
        self.core = core
        self.renderer = renderer
        isActive = true
        restoring = false
        starting = Task { [weak self] in
            let deadline = Date.now.addingTimeInterval(8)
            while Date.now < deadline, !Task.isCancelled {
                guard let self else { return }
                if renderer.frameCount > 0 && controller.isPictureInPicturePossible {
                    controller.invalidatePlaybackState()
                    controller.startPictureInPicture()
                    self.starting = nil
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard let self, !Task.isCancelled else { return }
            let reason = renderer.frameCount == 0 ? "žádný obraz" : "systém PiP nepovolil"
            self.fail("Obraz v obraze se nespustil (\(reason)).")
        }
    }

    func stop() {
        if let starting {
            starting.cancel()
            self.starting = nil
            fail(nil)
        } else {
            controller?.stopPictureInPicture()
        }
    }

    private func fail(_ text: String?) {
        let position = time
        teardown()
        message = text
        onFinish?(position, true)
    }

    private func teardown() {
        core?.shutdown()
        core = nil
        renderer = nil
        layer.sampleBufferRenderer.flush(removingDisplayedImage: true) {}
        isActive = false
    }

    private func handle(_ event: PlayerEvent) {
        switch event {
        case .time(let value):
            let jumped = abs(value - time) > 2
            time = value
            if jumped { controller?.invalidatePlaybackState() }
        case .duration(let value):
            duration = value
            controller?.invalidatePlaybackState()
        case .paused(let value):
            isPaused = value
            if let timebase { CMTimebaseSetRate(timebase, rate: value ? 0 : 1) }
            controller?.invalidatePlaybackState()
        case .video(let width, let height, _):
            renderer?.setVideoSize(width: width, height: height)
        case .ended:
            onEnded?()
            stop()
        case .failed(let text):
            if starting != nil {
                starting?.cancel()
                starting = nil
                fail("Obraz v obraze: \(text)")
            } else {
                stop()
            }
        default:
            break
        }
    }
}

extension PiPController: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        MainActor.assumeIsolated { restoring = true }
        completionHandler(true)
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        MainActor.assumeIsolated {
            let position = time
            let resume = restoring && !isPaused
            teardown()
            onFinish?(position, resume)
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                                failedToStartPictureInPictureWithError error: Error) {
        MainActor.assumeIsolated {
            fail("Obraz v obraze se nespustil: \(error.localizedDescription)")
        }
    }
}

extension PiPController: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                                setPlaying playing: Bool) {
        MainActor.assumeIsolated { core?.set("pause", playing ? "no" : "yes") }
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        MainActor.assumeIsolated {
            guard duration > 0, let timebase else {
                return CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
            }
            let now = CMTimebaseGetTime(timebase).seconds
            return CMTimeRange(start: CMTime(seconds: now - time, preferredTimescale: 1000),
                               duration: CMTime(seconds: duration, preferredTimescale: 1000))
        }
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        MainActor.assumeIsolated { isPaused }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                                didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                                skipByInterval skipInterval: CMTime,
                                                completion completionHandler: @escaping () -> Void) {
        MainActor.assumeIsolated {
            core?.command(["seek", String(skipInterval.seconds), "relative"])
        }
        completionHandler()
    }
}
