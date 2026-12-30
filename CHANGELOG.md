# Changelog

Every release is a git tag equal to the version below. Clients update by changing `:tag` in
their Podfile and running `pod update ComifySDK`.

## Unreleased

- Swift Package Manager support (`Package.swift`): libraries `ComifySDK`,
  `ComifyNotificationService` and `ComifyNotificationContent`, from the same repository and tags.
  CocoaPods is unchanged.

## 1.0.0

First release.

- Events: `track`, `screen`, lifecycle events (optional), batched delivery over HTTPS with an
  offline SQLite queue, retries with backoff and duplicate-safe `messageId`s.
- Users: `login(userId:traits:preferences:)` / `logout()`, server-issued anonymous ID that links
  pre-login activity, profiles for shared accounts (`setProfile` / `clearProfile`).
- Communication preferences: `setPreferences(_:)` for email, SMS, WhatsApp, mobile push, web
  push and control groups.
- Push: device token, open tracking and deep links (`Comify.push`), foreground presentation
  helper, rich media (image, GIF, video, audio) through `ComifySDK/NotificationService`, image
  carousel through `ComifySDK/NotificationContent`.
- Privacy: opt-out that deletes queued events and every stored identifier, privacy manifest
  included, no IDFA, no tracking.
