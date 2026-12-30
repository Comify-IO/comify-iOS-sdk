# Changelog

Every release is a git tag equal to the version below. Clients update by changing `:tag` in
their Podfile and running `pod update ComifySDK`.

## Unreleased

- Geofencing (new optional pod `ComifySDK/Geofence`): fetches the zones near the user once per
  app launch, watches the nearest 18 with Apple's region monitoring (works on a locked phone), and sends
  `geofence_entered` / `geofence_exited` (`zone_id`, `zone_name`, `dwell_seconds` on exit).
  Turned on with `ComifyConfig.geofencingEnabled`; the app asks for location permission.
  Status and zones: `Comify.geofence.status`, `Comify.geofence.zones`.
- Geofence crossings are sent at once through `POST /v1/track`, falling back to the batch queue.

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
