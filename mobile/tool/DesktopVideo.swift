import AVFoundation

private final class DesktopVideoFactory: NSObject, FlutterPlatformViewFactory {
    private let messenger: FlutterBinaryMessenger

    static func install(_ registry: FlutterPluginRegistry) {
        let registrar: FlutterPluginRegistrar? = registry.registrar(forPlugin: "StelluneDesktopVideo")
        guard let registrar = registrar else { return }
        registrar.register(DesktopVideoFactory(registrar.messenger()), withId: "app.airwand/desktop-video")
    }

    init(_ messenger: FlutterBinaryMessenger) {
        self.messenger = messenger
    }

    func create(withFrame frame: CGRect, viewIdentifier id: Int64, arguments args: Any?) -> FlutterPlatformView {
        return DesktopVideoPlayer(frame: frame, id: id, messenger: messenger)
    }
}

private final class DesktopVideoSurface: UIView {
    let display = AVSampleBufferDisplayLayer()
    var videoSize = CGSize.zero {
        didSet { if oldValue != videoSize { setNeedsLayout() } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        display.masksToBounds = true
        display.cornerCurve = .continuous
        layer.addSublayer(display)
    }

    required init?(coder: NSCoder) { return nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        display.frame = videoSize == .zero ? bounds : AVMakeRect(aspectRatio: videoSize, insideRect: bounds)
        display.cornerRadius = min(18, display.bounds.height * 0.13)
        CATransaction.commit()
    }
}

private final class DesktopVideoPlayer: NSObject, FlutterPlatformView {
    private let surface: DesktopVideoSurface
    private let channel: FlutterMethodChannel
    private let sampleQueue = DispatchQueue(label: "app.airwand.video.samples", qos: .userInitiated)
    private var sps: [UInt8] = []
    private var pps: [UInt8] = []
    private var format: CMVideoFormatDescription?
    private var waitingForKeyframe = true
    private var timestamp: Int64 = 0
    private var audio: DesktopPreviewAudio?
    private var audioFailed = false

    init(frame: CGRect, id: Int64, messenger: FlutterBinaryMessenger) {
        surface = DesktopVideoSurface(frame: frame)
        channel = FlutterMethodChannel(name: "app.airwand/desktop-video/\(id)", binaryMessenger: messenger)
        super.init()
        surface.isUserInteractionEnabled = false
        surface.backgroundColor = .black
        surface.display.videoGravity = .resizeAspect
        channel.setMethodCallHandler { [weak self] call, result in
            if call.method == "reset", let self = self {
                self.surface.display.flush()
                self.audio = nil
                self.audioFailed = false
                self.sampleQueue.async {
                    self.waitingForKeyframe = true
                    DispatchQueue.main.async { result(nil) }
                }
                return
            }
            if call.method == "audio", let self = self,
               let packet = call.arguments as? FlutterStandardTypedData {
                if !self.audioFailed {
                    do {
                        if self.audio == nil { self.audio = try DesktopPreviewAudio() }
                        self.audio?.enqueue(packet.data)
                    } catch {
                        self.audioFailed = true
                        NSLog("Stellune preview audio: %@", String(describing: error))
                    }
                }
                result(nil)
                return
            }
            guard call.method == "frame", let frame = call.arguments as? FlutterStandardTypedData else {
                result(FlutterMethodNotImplemented)
                return
            }
            guard let self = self else { result(false); return }
            let display = self.surface.display
            let reset = display.status == .failed || !display.isReadyForMoreMediaData
            if reset { display.flush() }
            self.sampleQueue.async {
                let sample = self.makeSample(frame.data, reset: reset)
                DispatchQueue.main.async {
                    guard let (buffer, size) = sample else { result(false); return }
                    let sizeChanged = self.surface.videoSize != size
                    self.surface.videoSize = size
                    display.enqueue(buffer)
                    if sizeChanged && size.height > 0 {
                        result(Double(size.width / size.height))
                    } else {
                        result(true)
                    }
                }
            }
        }
    }

    deinit {
        channel.setMethodCallHandler(nil)
    }

    func view() -> UIView { surface }

    private func makeSample(_ accessUnit: Data, reset: Bool) -> (CMSampleBuffer, CGSize)? {
        if reset { waitingForKeyframe = true }
        let bytes = [UInt8](accessUnit)
        var payload = Data()
        var picture = false
        var idr = false
        for nalu in annexBNalus(bytes) {
            let type = bytes[nalu.lowerBound] & 31
            switch type {
            case 7:
                let next = Array(bytes[nalu])
                if sps != next { sps = next; format = nil; waitingForKeyframe = true }
            case 8:
                let next = Array(bytes[nalu])
                if pps != next { pps = next; format = nil; waitingForKeyframe = true }
            case 1...5:
                picture = true
                idr = idr || type == 5
                var length = UInt32(nalu.count).bigEndian
                withUnsafeBytes(of: &length) { payload.append(contentsOf: $0) }
                payload.append(contentsOf: bytes[nalu])
            default:
                break
            }
        }
        guard picture, !waitingForKeyframe || idr else { return nil }
        if format == nil { format = makeFormat() }
        guard let format = format else { return nil }
        let dimensions = CMVideoFormatDescriptionGetPresentationDimensions(
            format, usePixelAspectRatio: true, useCleanAperture: true
        )

        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: payload.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: payload.count, flags: 0, blockBufferOut: &block
        ) == noErr, let block = block else { return nil }
        let copied = payload.withUnsafeBytes { buffer -> OSStatus in
            guard let base = buffer.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block,
                                                 offsetIntoDestination: 0, dataLength: buffer.count)
        }
        guard copied == noErr else { return nil }
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: timestamp, timescale: 60),
            decodeTimeStamp: .invalid
        )
        timestamp += 1
        var size = payload.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample
        ) == noErr, let sample = sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) {
            let entry = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(entry,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        waitingForKeyframe = false
        return (sample, dimensions)
    }

    private func makeFormat() -> CMVideoFormatDescription? {
        guard !sps.isEmpty, !pps.isEmpty else { return nil }
        var description: CMVideoFormatDescription?
        let status = sps.withUnsafeBufferPointer { spsBytes in
            pps.withUnsafeBufferPointer { ppsBytes in
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: 2,
                    parameterSetPointers: [spsBytes.baseAddress!, ppsBytes.baseAddress!],
                    parameterSetSizes: [spsBytes.count, ppsBytes.count], nalUnitHeaderLength: 4,
                    formatDescriptionOut: &description
                )
            }
        }
        return status == noErr ? description : nil
    }

    private func annexBNalus(_ bytes: [UInt8]) -> [Range<Int>] {
        var result: [Range<Int>] = []
        var start: Int?
        var zeros = 0
        for (index, byte) in bytes.enumerated() {
            if byte == 0 {
                zeros += 1
                continue
            }
            if byte == 1 && zeros >= 2 {
                let end = index - zeros
                if let start = start, start < end { result.append(start..<end) }
                start = index + 1
            }
            zeros = 0
        }
        let end = bytes.count - zeros
        if let start = start, start < end { result.append(start..<end) }
        return result
    }
}

private final class DesktopPreviewAudio {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 2)!
    private var pendingFrames: AVAudioFrameCount = 0

    init() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, options: [.mixWithOthers])
        try session.setActive(true)
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        try engine.start()
    }

    func enqueue(_ pcm: Data) {
        guard !pcm.isEmpty, pcm.count <= 9_600, pcm.count.isMultiple(of: 4) else { return }
        let frames = AVAudioFrameCount(pcm.count / 4)
        guard pendingFrames + frames <= 6_000,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let channels = buffer.floatChannelData else { return }
        buffer.frameLength = frames
        pcm.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for frame in 0..<Int(frames) {
                for channel in 0..<2 {
                    let index = (frame * 2 + channel) * 2
                    let bits = UInt16(bytes[index]) | (UInt16(bytes[index + 1]) << 8)
                    channels[channel][frame] = Float(Int16(bitPattern: bits)) / 32_768
                }
            }
        }
        pendingFrames += frames
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.pendingFrames -= frames
            }
        }
        if !player.isPlaying { player.play() }
    }

    deinit {
        player.stop()
        engine.stop()
    }
}
