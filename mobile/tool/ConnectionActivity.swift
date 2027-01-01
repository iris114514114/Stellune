import ActivityKit

@available(iOS 16.2, *)
private final class ConnectionActivity {
    static func install(_ registry: FlutterPluginRegistry) {
        let plugin: FlutterPluginRegistrar? = registry.registrar(forPlugin: "StelluneConnectionActivity")
        guard let registrar = plugin else { return }
        let channel = FlutterMethodChannel(name: "app.airwand/connection-activity",
                                           binaryMessenger: registrar.messenger())
        channel.setMethodCallHandler { call, result in
            Task { @MainActor in
                if call.method == "end" {
                    for activity in Activity<ConnectionActivityAttributes>.activities {
                        await activity.end(nil, dismissalPolicy: .immediate)
                    }
                    result(nil)
                    return
                }
                guard call.method == "update",
                      let values = call.arguments as? [String: String],
                      let state = values["state"] else {
                    result(FlutterMethodNotImplemented)
                    return
                }
                let content = ActivityContent(
                    state: ConnectionActivityAttributes.ContentState(
                        state: state, route: values["route"] ?? "", language: values["language"]),
                    staleDate: Date().addingTimeInterval(12)
                )
                if let activity = Activity<ConnectionActivityAttributes>.activities.first {
                    await activity.update(content)
                } else if state == "connected",
                          UIApplication.shared.applicationState == .active,
                          ActivityAuthorizationInfo().areActivitiesEnabled {
                    _ = try? Activity.request(attributes: ConnectionActivityAttributes(),
                                              content: content, pushType: nil)
                }
                result(nil)
            }
        }
    }
}
