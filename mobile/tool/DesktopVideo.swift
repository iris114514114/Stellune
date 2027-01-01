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
                self.sampleQueue.async {
                    self.waitingForKeyframe = true
                    DispatchQueue.main.async { result(nil) }
                }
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
