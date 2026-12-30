# Comify iOS SDK

Analytics and push SDK for iOS 15+, written in pure Swift with no third-party dependencies.

- **Events:** `track()` and `screen()` write to a local SQLite queue, and the SDK sends it to Comify in batches over HTTPS.
- **Flaky networks:** failed sends retry with backoff, sending resumes when the network returns, and every event carries a unique `messageId` so the server drops duplicates.
- **Users and push:** login state, profiles, communication preferences, the APNs token and notification opens, plus rich push (image, GIF, video, audio) and an image carousel.
- **No validation:** the SDK never checks or changes event data. All checks run on the backend.

To use the SDK you need a **write key** from Comify. It identifies your app's workspace; without
a valid key the Comify servers refuse the data.

## Install

The SDK is installed with CocoaPods straight from this repository, at a release tag. In your
`Podfile`:

```ruby
COMIFY = { :git => 'https://github.com/Comify-IO/comify-iOS-sdk.git', :tag => '1.0.0' }

target 'MyApp' do
  pod 'ComifySDK', COMIFY
end

target 'MyNotificationService' do     # optional: images, GIFs, video, audio in notifications
  pod 'ComifySDK/NotificationService', COMIFY
end

target 'MyNotificationContent' do     # optional: image carousel
  pod 'ComifySDK/NotificationContent', COMIFY
end
```

Then run `pod install`. Every target must use the same `:git` and `:tag`. To update, change the
tag and run `pod update ComifySDK`; see [CHANGELOG.md](CHANGELOG.md).

**Swift Package Manager:** in Xcode, File → Add Package Dependencies…, enter
`https://github.com/Comify-IO/comify-iOS-sdk`, then add `ComifySDK` to your app target,
`ComifyNotificationService` to a Notification Service Extension and `ComifyNotificationContent`
to a Notification Content Extension. In those extensions, import the library of the same name.

## Quick start

> **[INTEGRATION.md](INTEGRATION.md) is the complete step-by-step guide** (install, initialize,
> events, users, profiles, preferences, push, rich media, carousel, verification, privacy). The
> short version:

```swift
// application(_:didFinishLaunchingWithOptions:)
UNUserNotificationCenter.current().delegate = self          // before returning
let config = ComifyConfig(writeKey: "YOUR_WRITE_KEY")
Comify.initialize(with: config)

Comify.track("Product Viewed", properties: ["sku": "A1"])
Comify.login(userId: "user_42", traits: ["plan": "gold"])
Comify.setPreferences(ComifyPreferences(email: true, sms: false))  // channel opt-ins; unset = unchanged
Comify.logout()

// Push forwarding (the app asks for notification permission itself)
Comify.push.setDeviceToken(deviceToken)                       // didRegisterForRemoteNotificationsWithDeviceToken
let deepLink = Comify.push.handleNotificationResponse(response) // didReceive: records the tap; deep link is optional
let options = Comify.push.willPresent(notification)           // willPresent: show it while the app is open
```

Notification Service Extension (no App Group needed):

```swift
import ComifySDK
class NotificationService: ComifyNotificationService {}
```

Optional carousel (2+ images in one push): a Notification Content Extension with

```swift
import ComifySDK
class NotificationViewController: ComifyNotificationContentViewController {}
```

and the Info.plist `NSExtension` values listed in [INTEGRATION.md](INTEGRATION.md) (Step 6).

## Privacy

The SDK ships an Apple privacy manifest (`PrivacyInfo.xcprivacy`) that is merged into your app.
It does not use the IDFA, does not track across apps, and `Comify.setOptOut(true)` deletes queued
events and every identifier it stored. Details: [INTEGRATION.md](INTEGRATION.md), "Privacy and App Store".

## Repository layout

| Path | Contents |
|---|---|
| `Sources/Shared` | Extension-safe code: Constants, Logger, Event (collector format), SafeJSON, Network, RichMedia, and the privacy manifest |
| `Sources/Core` | App-only code: the `Comify` facade, Config, EventDatabase, BatchDispatcher, DeviceContext, IdentityStore, PushHandler, ConnectivityMonitor, LifecycleObserver |
| `Sources/NotificationService` | `ComifyNotificationService`: downloads and attaches rich push media |
| `Sources/NotificationContent` | `ComifyNotificationContentViewController`: swipeable image carousel |
| `Tests` | Unit and end-to-end tests that run against a scripted mock server |
| `Example` | Demo app, Notification Service Extension and test target (Xcode project) |
| `ComifySDK.podspec` | Subspecs: `Core` (default), `NotificationService`, `NotificationContent`, `Shared` |
| `Package.swift` | Swift Package Manager: libraries `ComifySDK`, `ComifyNotificationService`, `ComifyNotificationContent` (shared code in the internal `ComifyShared` module) |
