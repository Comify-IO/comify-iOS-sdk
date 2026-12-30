// swift-tools-version:5.9
import PackageDescription

// Swift Package Manager manifest. The same sources as ComifySDK.podspec; CocoaPods builds them as
// one module, SPM as one module per folder. Code shared between modules uses `package` access
// (hidden from apps), so both build the same way.
let package = Package(
    name: "ComifySDK",
    platforms: [.iOS(.v15)],
    products: [
        // Your app target: events, users, profiles, preferences, push token, taps and deep links.
        .library(name: "ComifySDK", targets: ["ComifySDK"]),
        // Notification Service Extension: images, GIFs, video and audio in notifications.
        .library(name: "ComifyNotificationService", targets: ["ComifyNotificationService"]),
        // Notification Content Extension: swipeable image carousel.
        .library(name: "ComifyNotificationContent", targets: ["ComifyNotificationContent"]),
    ],
    targets: [
        .target(
            name: "ComifyShared",
            path: "Sources/Shared",
            resources: [.copy("Resources/PrivacyInfo.xcprivacy")]
        ),
        .target(
            name: "ComifySDK",
            dependencies: ["ComifyShared"],
            path: "Sources/Core",
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .target(
            name: "ComifyNotificationService",
            dependencies: ["ComifyShared"],
            path: "Sources/NotificationService"
        ),
        .target(
            name: "ComifyNotificationContent",
            dependencies: ["ComifyShared"],
            path: "Sources/NotificationContent"
        ),
        .testTarget(
            name: "ComifySDKTests",
            dependencies: ["ComifySDK", "ComifyShared", "ComifyNotificationService", "ComifyNotificationContent"],
            path: "Tests"
        ),
    ]
)
