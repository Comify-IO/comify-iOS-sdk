import Foundation

/// An optional pod that plugs into Core (today: `ComifySDK/Geofence`). Core never references a
/// plugin's types: it looks the class up by its Objective-C name at `initialize`, so an app
/// without the pod links none of its code (and no CoreLocation).
@available(iOSApplicationExtension, unavailable)
protocol ComifyPlugin: AnyObject {
    static func make(core: ComifyCore) -> ComifyPlugin
    /// Once, on the main thread, inside `initialize`: work that cannot wait, such as what iOS needs
    /// right away when it relaunches a closed app in the background. Runs before `start`.
    func prepare(config: ResolvedConfig)
    /// Once, on the core queue, after Core's own initialization.
    func start(config: ResolvedConfig)
    /// On the core queue, each time the app comes to the foreground.
    func appWillEnterForeground()
    /// On the core queue. `true`: stop and forget everything (Core erases the stored keys).
    func optOutDidChange(_ optedOut: Bool)
}

@available(iOSApplicationExtension, unavailable)
enum PluginLoader {
    /// The plugin class compiled into the app, if its pod is installed.
    static func load(_ className: String, core: ComifyCore) -> ComifyPlugin? {
        (NSClassFromString(className) as? ComifyPlugin.Type)?.make(core: core)
    }
}
