import CoreHaptics

// Installed in the generated Runner target by bootstrap.sh. Haptic work is
// ordered off the main thread so preparing the engine never stalls input.
private final class TrackpadHaptics {
    private let queue = DispatchQueue(label: "app.airwand.trackpad", qos: .userInteractive)
    private var engine: CHHapticEngine?
    private var players: [CHHapticPatternPlayer] = []

    static func install(_ registry: FlutterPluginRegistry) {
        let registrar: FlutterPluginRegistrar? = registry.registrar(forPlugin: "AirWandTrackpad")
        guard let messenger = registrar?.messenger() else { return }
        let channel = FlutterMethodChannel(name: "app.airwand/trackpad", binaryMessenger: messenger)
        let pad = TrackpadHaptics()
        channel.setMethodCallHandler { call, result in
            guard call.method == "play" || call.method == "prepare" else {
                result(FlutterMethodNotImplemented)
                return
            }
            let pulses = call.arguments as? [[NSNumber]] ?? []
            pad.queue.async {
                let ok = pad.play(pulses)
                DispatchQueue.main.async { result(ok) }
            }
        }
    }

    // Each pulse is [delay in ms, intensity, sharpness].
    private func play(_ pulses: [[NSNumber]]) -> Bool {
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return false }
        do {
            if engine == nil {
                let next = try CHHapticEngine()
                next.playsHapticsOnly = true
                next.isAutoShutdownEnabled = true
                next.resetHandler = { [weak self] in
                    self?.queue.async { [weak self] in
                        self?.players.removeAll()
                        self?.engine = nil
                    }
                }
                engine = next
            }
            guard let engine = engine else { return false }
            try engine.start()
            if pulses.isEmpty { return true }
            let events = pulses.compactMap { p -> CHHapticEvent? in
                guard p.count == 3 else { return nil }
                return CHHapticEvent(eventType: .hapticTransient, parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: p[1].floatValue),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: p[2].floatValue)
                ], relativeTime: p[0].doubleValue / 1000)
            }
            let pattern = try CHHapticPattern(events: events, parameters: [])
            let player = try engine.makePlayer(with: pattern)
            try player.start(atTime: CHHapticTimeImmediate)
            players.append(player)
            if players.count > 4 { players.removeFirst() }
            return true
        } catch {
            players.removeAll()
            engine = nil
            return false
        }
    }
}
