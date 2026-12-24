import ComifySDK
import SwiftUI
import UserNotifications

@main
struct ExampleApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Set before returning, or taps on a push at cold start are lost.
        UNUserNotificationCenter.current().delegate = self

        let config = ComifyConfig(writeKey: "YOUR_WRITE_KEY")   // the write key Comify gave you
        config.logLevel = .verbose
        config.trackLifecycleEvents = true
        Comify.initialize(with: config)

        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            guard granted else { return }
            DispatchQueue.main.async { application.registerForRemoteNotifications() }
        }
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Comify.push.setDeviceToken(deviceToken)
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let link = Comify.push.handleNotificationResponse(response) {
            UIApplication.shared.open(link)
        }
        completionHandler()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

struct ContentView: View {
    @State private var userId = "user_42"
    @State private var optedOut = Comify.isOptedOut
    @State private var deviceId = "…"

    var body: some View {
        NavigationView {
            Form {
                Section("Events") {
                    Button("Track \"Product Viewed\"") {
                        Comify.track("Product Viewed", properties: ["sku": "A1", "price": 499, "viewed_at": Date()])
                    }
                    Button("Track 100 events") {
                        for index in 0..<100 { Comify.track("Bulk Event", properties: ["i": index]) }
                    }
                    Button("Flush now") { Comify.flush() }
                }
                Section("Login state") {
                    TextField("User id", text: $userId)
                    Button("Login") { Comify.login(userId: userId, traits: ["plan": "gold"]) }
                    Button("Logout") { Comify.logout() }
                }
                Section("Privacy") {
                    Toggle("Opted out", isOn: $optedOut)
                        .onChange(of: optedOut) { Comify.setOptOut($0) }
                }
                Section("Debug") {
                    Text("device_id: \(deviceId)").font(.footnote.monospaced())
                    Button("Validate setup (see Xcode console)") { Comify.debugValidateSetup() }
                }
            }
            .navigationTitle("Comify Example")
            .onAppear { deviceId = Comify.deviceId ?? "unavailable" }
        }
    }
}
