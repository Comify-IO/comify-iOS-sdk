Pod::Spec.new do |s|
  s.name             = 'ComifySDK'
  s.version          = '1.0.0'
  s.summary          = 'Comify analytics and push SDK for iOS.'
  s.description      = <<-DESC
    Records custom events, login state and device context into a local SQLite queue and
    delivers them in batches over HTTPS, with backoff for poor connectivity. Handles APNs
    push (token, open tracking, deep links), rich push media through a Notification Service
    Extension subspec and an image carousel through a Notification Content Extension subspec.
  DESC

  # Installed straight from GitHub: clients point their Podfile at s.source with a version tag.
  # A release is the git tag equal to s.version (steps: docs/PRD.md §18).
  s.homepage         = 'https://github.com/Comify-IO/comify-iOS-sdk'
  s.license          = { :type => 'MIT', :file => 'LICENSE' }
  s.author           = { 'Comify' => 'sdk@comify.io' }
  s.source           = { :git => 'https://github.com/Comify-IO/comify-iOS-sdk.git', :tag => s.version.to_s }

  s.ios.deployment_target = '15.0'
  s.swift_version         = '5.9'
  s.static_framework      = true
  s.module_name           = 'ComifySDK'
  s.default_subspecs      = 'Core'
  # Shared code uses `package` access (for the Swift Package Manager build): same package name here.
  s.pod_target_xcconfig   = { 'OTHER_SWIFT_FLAGS' => '$(inherited) -package-name ComifySDK' }

  # Extension-safe building blocks shared by the app and the Notification Service Extension.
  s.subspec 'Shared' do |ss|
    ss.source_files     = 'Sources/Shared/**/*.swift'
    ss.resource_bundles = { 'ComifySDK_Privacy' => ['Sources/Shared/Resources/PrivacyInfo.xcprivacy'] }
    ss.frameworks       = 'Foundation'
  end

  # Your app target: events, login state, offline queue and delivery, push token, taps and deep links.
  s.subspec 'Core' do |ss|
    ss.dependency 'ComifySDK/Shared'
    ss.source_files = 'Sources/Core/**/*.swift'
    ss.library      = 'sqlite3'
    ss.frameworks   = 'UIKit', 'UserNotifications', 'Network', 'Security', 'CoreTelephony', 'StoreKit'
  end

  # Notification Service Extension: downloads and attaches images, GIFs, video and audio to notifications.
  s.subspec 'NotificationService' do |ss|
    ss.dependency 'ComifySDK/Shared'
    ss.source_files = 'Sources/NotificationService/**/*.swift'
    ss.frameworks   = 'UserNotifications', 'UniformTypeIdentifiers'
    ss.pod_target_xcconfig = { 'APPLICATION_EXTENSION_API_ONLY' => 'YES' }
  end

  # Notification Content Extension: swipeable carousel of the images attached by NotificationService (category comify_carousel).
  s.subspec 'NotificationContent' do |ss|
    ss.dependency 'ComifySDK/Shared'
    ss.source_files = 'Sources/NotificationContent/**/*.swift'
    ss.frameworks   = 'UIKit', 'UserNotifications', 'UserNotificationsUI', 'ImageIO'
    ss.pod_target_xcconfig = { 'APPLICATION_EXTENSION_API_ONLY' => 'YES' }
  end

  s.test_spec 'Tests' do |ts|
    ts.source_files      = 'Tests/**/*.swift'
    # No host app: the tests fake Keychain, network and system observers. (CocoaPods' generated
    # host app has no UIScene lifecycle, which iOS 27 enforces at launch.)
    ts.requires_app_host = false
  end
end
