# Comify iOS SDK – Integration Guide

<!-- AUTO:version -->**SDK version 1.0.0**<!-- /AUTO:version -->

This guide is for app developers integrating Comify. Follow the steps in order; steps 1–3 are
required, the rest are optional. Sections marked *generated* are produced from the SDK source on
every SDK build, so they always match the version you install.

## What the SDK does

- Records the events you choose (`track`), plus login state, and delivers them in batches over
  HTTPS. Events are stored on the device first, so nothing is lost offline or if the app is killed.
- Handles Apple push notifications: forwards the device token, records taps, hands you the deep
  link, and (optionally) shows images, GIFs, video, audio and image carousels in notifications.
- Never blocks the main thread, never asks the user for permissions, and never validates or
  changes your event data.

## Requirements (generated)

<!-- AUTO:requirements -->
| Requirement | Value |
|---|---|
| iOS | 15.0 or later |
| Swift | 5.9 or later (Xcode 15+) |
| Package manager | CocoaPods |
| Languages | Swift (the API is Swift-only) |
<!-- /AUTO:requirements -->

## Step 1 – Install with CocoaPods

The SDK is installed straight from GitHub at a release tag. Add the pod to your `Podfile`, then
run `pod install` and open the `.xcworkspace`. Every target must use the same `:git` and `:tag`
(the `COMIFY` line below keeps them in step). To update later, change the tag and run
`pod update ComifySDK`; the [changelog](CHANGELOG.md) lists what each version changes.

<!-- AUTO:podfile -->
```ruby
COMIFY = { :git => 'https://github.com/Comify-IO/comify-iOS-sdk.git', :tag => '1.0.0' }

target 'YourApp' do
  pod 'ComifySDK', COMIFY
  # pod 'ComifySDK/Geofence', COMIFY   # optional: geofencing
end

# Optional: image / GIF / video / audio in notifications
target 'YourNotificationService' do
  pod 'ComifySDK/NotificationService', COMIFY
end

# Optional: swipeable image carousel in notifications
target 'YourNotificationContent' do
  pod 'ComifySDK/NotificationContent', COMIFY
end
```
<!-- /AUTO:podfile -->

Which pod goes where (generated):

<!-- AUTO:subspecs -->
| Pod | Add to | What it does |
|---|---|---|
| `ComifySDK` (default) | your app target | Your app target: events, login state, offline queue and delivery, push token, taps and deep links. |
| `ComifySDK/Geofence` | your app target (optional) | Optional: enter/exit events for the Comify zones near the user (CoreLocation region monitoring). |
| `ComifySDK/NotificationService` | a Notification Service Extension target | Notification Service Extension: downloads and attaches images, GIFs, video and audio to notifications. |
| `ComifySDK/NotificationContent` | a Notification Content Extension target | Notification Content Extension: swipeable carousel of the images attached by NotificationService (category comify_carousel). |
<!-- /AUTO:subspecs -->

## Step 2 – Initialize

Call `Comify.initialize` once, early in `application(_:didFinishLaunchingWithOptions:)`.
Comify gives you a **write key** for your app. It identifies your workspace and app; it is not a
secret and is safe to ship in the app.

```swift
import ComifySDK

func application(_ application: UIApplication,
                 didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
    let config = ComifyConfig(writeKey: "YOUR_WRITE_KEY")
    config.logLevel = .warn              // use .debug or .verbose while integrating
    config.trackLifecycleEvents = true   // optional: app_installed / launched / foreground / background
    Comify.initialize(with: config)
    return true
}
```

Configuration options (generated):

<!-- AUTO:config -->
| Option | Type | Default | Meaning |
|---|---|---|---|
| `writeKey` | `String` | `required (init)` | Write key of this app's source (from the Comify dashboard). It decides the workspace and the source; not a secret, it ships in the app binary. |
| `logLevel` | `ComifyLogLevel` | `.error` | How much the SDK prints to the console. `.error` for release; `.debug` or `.verbose` while integrating. `.verbose` prints every request and response in full, personal data included: never ship it. |
| `batchSize` | `Int` | `50` | Events per request. Clamped to 1...500 (the collector's limit). |
| `flushInterval` | `TimeInterval` | `15` | Seconds between timer flushes while in foreground. Clamped to 1...300. |
| `maxQueueSize` | `Int` | `10_000` | Max events kept on disk; oldest are dropped beyond this. Clamped to 100...50,000. |
| `optOutByDefault` | `Bool` | `false` | Start opted out until the app calls `Comify.setOptOut(false)` (consent flows). |
| `trackLifecycleEvents` | `Bool` | `false` | Records app_installed / app_launched / app_foreground / app_background. Off by default. |
| `appGroup` | `String?` | `nil` | Optional App Group shared by the app and its Notification Content Extension (the same value as the extension's `appGroup`). With it, tapping a carousel image opens that image's own `link`; without it, every image opens the push's `link`. |
| `geofencingEnabled` | `Bool` | `false` | Enter/exit events for the Comify zones near the user. Needs the `ComifySDK/Geofence` pod and location permission, which your app asks for: the SDK never shows a prompt. Off by default. |
<!-- /AUTO:config -->

Log levels, quietest first (generated): <!-- AUTO:loglevels -->`.off`, `.error`, `.warn`, `.info`, `.debug`, `.verbose`<!-- /AUTO:loglevels -->

## Step 3 – Track events and users

```swift
Comify.track("Product Viewed", properties: ["sku": "A1", "price": 499])
Comify.screen("Product Detail", properties: ["sku": "A1"])      // when a screen appears
Comify.login(userId: "user_42", traits: ["plan": "gold"])       // when the user signs in
Comify.logout()                                                  // when the user signs out
```

- Call `Comify.screen` yourself when a screen appears (SwiftUI `.onAppear`, UIKit
  `viewDidAppear`); screens are not tracked automatically.

- Event names and properties are sent exactly as you pass them. Properties may contain strings,
  numbers, booleans, dates (sent as Unix timestamps in seconds), URLs, arrays and nested dictionaries.
- Calls made before `initialize` are kept and sent once the SDK starts.
- For GDPR/CCPA, `Comify.setOptOut(true)` stops collection and deletes queued events and every
  identifier the SDK stored (device ID, anonymous ID, login, profile, push token); the choice is
  remembered across launches. After `setOptOut(false)` the SDK starts as a new anonymous device,
  so call `login` again if the user is signed in. Use `config.optOutByDefault = true` if users
  must consent first.
- Call `login` when a user signs in and `logout` when they sign out. Events before sign-in are
  linked to the user automatically; after `logout`, the SDK starts a new anonymous session.
- User attributes (traits) are sent only with `login` and `setProfile`, so only for a signed-in
  user.

### Profiles (accounts shared by several people)

If one account in your app holds profiles for several people (for example family members),
tell the SDK which profile is active after the user signs in. Every later event is counted for
that profile until you change it, call `clearProfile()`, or the user signs out.

```swift
// Acting for themselves
Comify.setProfile(id: "p_1", role: .primary, traits: ["phone": "+919876543210"])
// Acting for another profile (its own account, when known)
Comify.setProfile(id: "p_2", role: .secondary(profileUserId: "cust_77"), traits: ["email": "asha@example.com"])
// Another profile whose own account is unknown, with no data
Comify.setProfile(id: "p_3", role: .secondary())
Comify.clearProfile()
```

- Each `setProfile` sends the profile's `traits` (for example phone and email), which are used to
  match the profile to the person it stands for.
- `setProfile` needs a signed-in user; before `login` it is ignored (and logged).
- `profileUserId` is that profile's own account ID, when known; it must differ from the signed-in
  user's ID.
- Send phone numbers with the country code and emails trimmed, so they can be matched.

### Communication preferences

Whether the person accepts messages on each channel. Send them when the user changes a setting
in your preference screen, or when they accept or decline a channel.

```swift
Comify.setPreferences(ComifyPreferences(email: true, sms: false))     // change two settings
Comify.setPreferences(ComifyPreferences(mobilePush: true))            // e.g. after they allow notifications
Comify.login(userId: "user_42", traits: ["plan": "gold"],
             preferences: ComifyPreferences(email: true))             // on the login identify
```

| Setting | `true` | `false` |
|---|---|---|
| `email` | Subscribed to email | Unsubscribed |
| `sms` | Subscribed to SMS | Unsubscribed |
| `whatsapp` | Subscribed to WhatsApp | Unsubscribed |
| `mobilePush` | Subscribed to mobile push | Unsubscribed |
| `webPush` | Subscribed to web push | Unsubscribed |
| `excludeFromControlGroups` | Kept out of every control group | May be placed in a control group |

- Only the settings you set change. Leave a setting `nil` to keep it as it is; a setting never
  sent is unknown, which is not the same as `false`.
- The newest change wins, by the event's time: a change that arrives late does not undo a newer
  one.
- Preferences work before sign-in too (for example push allowed before sign-up). They are kept
  with the anonymous visitor and carry over when that visitor logs in.
- `setPreferences`, `login(preferences:)` and `setProfile(preferences:)` all send an identify; a
  `ComifyPreferences` with nothing set is ignored (and logged).
- The SDK never sends `mobilePush` on its own: the iOS notification permission and the person's
  subscription are different things, so your app decides when to send it.

Full API (generated):

<!-- AUTO:api -->
| Call | What it does |
|---|---|
| `Comify.initialize(with config: ComifyConfig)` | Call once, early in `application(_:didFinishLaunchingWithOptions:)`. |
| `Comify.track(_ name: String, properties: [String: Any]? = nil)` | Records a custom event. Calls made before `initialize` are stored and sent later. |
| `Comify.screen(_ name: String, properties: [String: Any]? = nil)` | Records a screen view. Call it when a screen appears (SwiftUI `onAppear`, UIKit `viewDidAppear`); nothing is tracked automatically. |
| `Comify.setProfile(id: String, role: ComifyProfileRole, traits: [String: Any]? = nil, preferences: ComifyPreferences? = nil)` | For accounts that hold profiles for several people: the profile the following events are for, until it changes, `clearProfile()` is called, the user logs out or another user logs in. Records an identify carrying the profile's `traits` (e.g. `phone`, `email`), which the collector uses to match the profile to a person. Needs a logged-in user; otherwise it is ignored (and logged), so traits are never sent while logged out. `preferences`, when given, ride on the same identify (see `setPreferences`). |
| `Comify.clearProfile()` | Events are no longer tied to a profile. |
| `Comify.login(userId: String, traits: [String: Any]? = nil, preferences: ComifyPreferences? = nil)` | Marks the user as logged in and links this device's anonymous activity to them. `traits` (attributes of the user, e.g. `name`, `plan`) are sent untouched. Traits are only ever sent here and with `setProfile`, so always for a logged-in user. `preferences`, when given, ride on the same identify (see `setPreferences`). |
| `Comify.setPreferences(_ preferences: ComifyPreferences)` | Whether the person accepts messages on each channel. Only the settings you set change; the others stay as they were, and a setting never sent stays unknown (not false). Works signed out too (e.g. push allowed before sign-up): the choice is kept with the anonymous visitor and carries over at login. Sent as an identify; the newest change wins by time. A `ComifyPreferences` with nothing set is ignored (and logged). |
| `Comify.logout()` | Marks the user as logged out. Queued events are sent with the old identity; later events carry no `userId` and a new anonymous ID. |
| `Comify.flush()` | Sends queued events now (subject to backoff and connectivity). |
| `Comify.setOptOut(_ optedOut: Bool)` | GDPR/CCPA. `true` stops collection and deletes queued events and every identifier the SDK stored (device ID, anonymous ID, login, profile, push token); persisted across launches. After `setOptOut(false)` the SDK starts as a new anonymous device: call `login` again. |
| `Comify.isOptedOut: Bool` | Current opt-out state (see `setOptOut` and `ComifyConfig.optOutByDefault`). |
| `Comify.baseURL: URL` | The collector address the SDK sends to. Fixed in the SDK; read-only. |
| `Comify.deviceId: String?` | Stable Comify device id, for support and debugging. nil while the Keychain is locked. |
| `Comify.push` | Push notification integration (manual forwarding). |
| `Comify.batchDeliveredNotification` | Posted on the main thread each time the collector accepts a batch (HTTP 200 with `"success":true`). For debugging and test UIs; `userInfo` keys are in `BatchDeliveredKey`. |
<!-- /AUTO:api -->

## Step 4 – Push notifications

The SDK does **not** ask for notification permission or register with APNs; your app does, when
it suits your flow. You then forward three callbacks to the SDK. There is no swizzling, so this
works next to Firebase or any other push SDK.

1. In Xcode, add the **Push Notifications** capability to your app target.
2. Set the notification delegate **before `didFinishLaunching` returns**, or taps that launch the
   app are lost.
3. Request permission and register whenever you like (`registerForRemoteNotifications` shows no
   prompt and can be called on every launch).
4. Forward the callbacks:

```swift
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        UNUserNotificationCenter.current().delegate = self        // before returning
        Comify.initialize(with: config)
        application.registerForRemoteNotifications()              // no prompt; the token arrives below
        return true
    }

    func application(_ application: UIApplication,
                     didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Comify.push.setDeviceToken(deviceToken)                   // 1. token → Comify
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let url = Comify.push.handleNotificationResponse(response) {   // 2. records the tap
            router.open(url)                                      // optional: your deep-link handling
        }
        completionHandler()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler(Comify.push.willPresent(notification))  // 3. show it while the app is open
    }
}
```

- **Deep links are optional.** `handleNotificationResponse` returns the URL from the campaign (or
  `nil`). Routing it is up to your app: deep links usually reuse the code you already have for
  universal links or a URL scheme. The SDK never opens the URL itself. Treat it like any link
  from outside your app: route only schemes and hosts you expect (your own scheme, your own
  https domains) and don't load other URLs in a web view or pass them to `UIApplication.open`.
- **Other push SDKs:** `Comify.push.isComifyNotification(userInfo)` tells you whether a
  notification came from Comify, so you can route the others to their own SDK.

Push API (generated):

<!-- AUTO:pushapi -->
| Call | What it does |
|---|---|
| `Comify.push.setDeviceToken(_ token: Data)` | Forward from `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`. |
| `Comify.push.handleNotificationResponse(_ response: UNNotificationResponse) -> URL?` | Forward from `userNotificationCenter(_:didReceive:withCompletionHandler:)`. Records `push_opened` and returns the link for your app to route, if any: the notification's link for a tap, the tapped carousel image's link (needs `ComifyConfig.appGroup`), or the tapped button's own link (nil for a button without one, so the app stays where it is). |
| `Comify.push.isComifyNotification(_ userInfo: [AnyHashable: Any]) -> Bool` | True if the notification was sent by Comify (use to route when other push SDKs exist). |
| `Comify.push.willPresent(_ notification: UNNotification) -> UNNotificationPresentationOptions` | Forward from `userNotificationCenter(_:willPresent:withCompletionHandler:)` so Comify notifications are shown while the app is in the foreground (iOS hides them otherwise). Returns `[]` for notifications that are not from Comify, so your handling of those is unchanged. |
<!-- /AUTO:pushapi -->

## Step 5 (optional) – Images, GIFs, video and audio in notifications

Rich media needs a **Notification Service Extension** in your app. It is one class:

1. Xcode → File → New → Target → **Notification Service Extension**. Give it a name, e.g.
   `NotificationService`. Keep its deployment target at or below your app's.
2. Add `pod 'ComifySDK/NotificationService'` to that target in the `Podfile` (see Step 1) and run
   `pod install`.
3. Replace the generated class with:

```swift
import ComifySDK
final class NotificationService: ComifyNotificationService {}
```

That's all. When a Comify notification carries media, the extension downloads the file (JPEG,
PNG, GIF, MP4, MOV, MP3, M4A, WAV, AIFF, within Apple's size limits) and attaches it. If a download
fails, the notification is shown as text.

## Step 6 (optional) – Image carousel in notifications

A carousel (several images the user swipes through, after long-pressing the notification) needs
Step 5 plus a **Notification Content Extension**:

1. Xcode → File → New → Target → **Notification Content Extension**, e.g. `NotificationContent`.
2. Add `pod 'ComifySDK/NotificationContent'` to that target and run `pod install`.
3. Delete the generated storyboard and replace the class with:

```swift
import ComifySDK
final class NotificationViewController: ComifyNotificationContentViewController {}
```

4. In the extension's `Info.plist`, under `NSExtension`:
   - `NSExtensionPrincipalClass` = `$(PRODUCT_MODULE_NAME).NotificationViewController`
     (remove `NSExtensionMainStoryboard`)
   - in `NSExtensionAttributes`: `UNNotificationExtensionCategory` =
     <!-- AUTO:carousel_category -->`comify_carousel`<!-- /AUTO:carousel_category -->,
     `UNNotificationExtensionUserInteractionEnabled` = `YES`,
     `UNNotificationExtensionInitialContentSizeRatio` = `0.66`

The SDK registers that notification category for you. If your app calls
`setNotificationCategories` itself, include the same category, or carousels show only their
first image.

Each page shows its item's `title`. Tapping an image opens your app, and
`Comify.push.handleNotificationResponse` returns the push's `link`.

**Optional: a different link per image.** To open the tapped image's own `link`, share an App
Group between the app and the Content Extension:

1. Add the **App Groups** capability to both the app target and the Content Extension target, with
   the same group, e.g. `group.com.example.app`.
2. In the app: `config.appGroup = "group.com.example.app"` before `Comify.initialize(with:)`.
3. In the extension:

```swift
final class NotificationViewController: ComifyNotificationContentViewController {
    override var appGroup: String? { "group.com.example.app" }
}
```

Without the App Group, every image opens the push's `link`.

## Step 7 (optional) – Geofencing

Geofencing sends `geofence_entered` and `geofence_exited` when the user walks into or out of a
zone drawn in the Comify dashboard, also while the app is closed and the phone is locked.

1. Add `pod 'ComifySDK/Geofence', COMIFY` to your app target and run `pod install`.
2. Turn it on before `Comify.initialize(with:)`: `config.geofencingEnabled = true`.
3. Add to your app's `Info.plist`: `NSLocationWhenInUseUsageDescription`, and, to detect zones
   while the app is closed, `NSLocationAlwaysAndWhenInUseUsageDescription`. No background mode
   is needed.
4. Ask for location permission yourself, where it fits your app. **The SDK never shows a prompt.**

```swift
import CoreLocation

let locationManager = CLLocationManager()   // keep a reference
locationManager.requestWhenInUseAuthorization()
// later, when it makes sense to your users:
locationManager.requestAlwaysAuthorization()
```

How it behaves:

- Once per app launch, when the app is open and has permission, the SDK reads the device's
  position once and fetches the zones near it (the nearest 18; iOS allows 20 per app, so 2 stay
  free for your own use).
- iOS watches the zones itself, at almost no battery cost.
- **While Using** permission: crossings are detected while the app is open. **Always**: also
  when it is closed; iOS wakes the app briefly to send the event.
- With **approximate** location only, iOS does not watch zones and nothing is sent.
- A user who is already inside a zone when the app starts is not reported as entering.
- Each crossing is sent at once. Without a connection it waits in the queue like any event.
- `geofence_exited` carries `dwell_seconds` when the SDK saw the entry.
- `Comify.geofence.status` and `Comify.geofence.zones` tell you what geofencing is doing, for
  example in a debug screen.

**Privacy:** to find nearby zones, the device's exact position is sent to Comify once per app
launch. Declare **Precise Location** in your App Store privacy details; the Geofence pod's own
privacy manifest declares it. Ask for your users' consent where your market requires it.

## Step 8 – Verify the integration

- Set `config.logLevel = .debug` (or `.verbose` to see every request and response in full,
  personal data included) and watch the Xcode console. Use `.error` in release builds.
- In a DEBUG build, call `Comify.debugValidateSetup()` after `initialize`: it prints a checklist
  (database, device id, push token forwarded, delegate set, server reachable).
- `Comify.deviceId` is the device's stable Comify id; quote it when you contact support.
- `Comify.batchDeliveredNotification` is posted on the main thread each time the server accepts a
  batch, if you want to show that in a debug screen.

## What the SDK records on its own (generated)

<!-- AUTO:events -->
| Event | Sent when | Needs |
|---|---|---|
| `app_installed`, `app_launched`, `app_foreground`, `app_background` | First launch after install, launch, foreground, background | `trackLifecycleEvents = true` |
| `user_login`, `user_logout` | `Comify.login` / `Comify.logout` | Nothing |
| Push registration (`identify` with a `push` object: token, provider, environment, appId, enabled) | First token, the token changes, or notifications are switched on or off | `setDeviceToken` forwarded |
| `push_opened` | The user taps a Comify notification | `handleNotificationResponse` forwarded |
| `geofence_entered`, `geofence_exited` | The user walks into / out of a Comify zone | `ComifySDK/Geofence`, `geofencingEnabled = true`, location permission |
<!-- /AUTO:events -->

Everything else is recorded only through your `track` calls.

## Privacy and App Store (generated)

<!-- AUTO:privacy -->
The SDK ships its own privacy manifest. Tracking: **no** (no IDFA).

| Data type | Linked to user | Used for tracking | Purposes |
|---|---|---|---|
| DeviceID | yes | no | Analytics, AppFunctionality |
| UserID | yes | no | Analytics, AppFunctionality |
| ProductInteraction | yes | no | Analytics |
| EmailAddress | yes | no | AppFunctionality, Analytics |
| PhoneNumber | yes | no | AppFunctionality, Analytics |
| Name | yes | no | AppFunctionality, Analytics |
| OtherDiagnosticData | yes | no | Analytics |

Required-reason APIs declared: UserDefaults (CA92.1, 1C8F.1), SystemBootTime (35F9.1).
<!-- /AUTO:privacy -->

When you fill in your App Store privacy questions, include the data types above (plus the device
information the SDK sends with each batch: model, OS version, locale, timezone, app version,
network type, battery and accessibility state) under *Analytics* and *App Functionality*.

## Troubleshooting

| Symptom | Check |
|---|---|
| No events arrive | `logLevel = .debug`; look for `Sending batch` and the HTTP status. `401/403` = wrong account id/token. |
| Events arrive late | Normal: batches go out every 15 s in the foreground (configurable), when 50 events are queued, or when the app goes to the background. |
| Push tap not recorded | Is the `UNUserNotificationCenter` delegate set before `didFinishLaunching` returns? Is `handleNotificationResponse` called in `didReceive`? |
| No banner while the app is open | Forward `willPresent` to `Comify.push.willPresent`. |
| No image in the notification | The Service Extension target must contain the `ComifySDK/NotificationService` pod and the subclass; its deployment target must not exceed the device's iOS. |
| Carousel shows one image | The Content Extension is missing, its `UNNotificationExtensionCategory` differs, or your app overwrote the notification categories. |
| `debugValidateSetup` prints ❌ | The line names the missing piece. |

## Support

<!-- AUTO:support -->[sdk@comify.io](mailto:sdk@comify.io)<!-- /AUTO:support -->
