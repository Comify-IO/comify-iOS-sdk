import CoreTelephony
import Foundation
import StoreKit
import UIKit
import UserNotifications

/// Every device field sent with a batch. Describes the state at send time.
struct DeviceInfo {
    var deviceId: String
    var idfv: String?
    var platform = Constants.platform
    var osName: String?
    var osVersion: String
    var model: String
    var modelName: String?
    var manufacturer = "Apple"
    var deviceType: String?
    var isiOSAppOnMac: Bool
    var memoryTotalMB: Int
    var cpuCores: Int
    var appBundleId: String?
    var appVersion: String?
    var appBuild: String?
    var installSource: String?
    var firstSeenAt: Int64?
    var sdkVersion = Constants.sdkVersion
    var locale: String
    var language: String?
    var timezone: String
    var region: String?
    var currency: String?
    var uses24HourClock: Bool
    var measurementSystem: String
    var screenWidth: Double?
    var screenHeight: Double?
    var screenScale: Double?
    var orientation: String?
    var darkMode: Bool?
    var textSize: String?
    var accessibility: [String: Bool]?
    var batteryLevel: Double?
    var batteryState: String?
    var lowPowerMode: Bool
    var thermalState: String
    var networkType: String
    var networkExpensive: Bool
    var lowDataMode: Bool
    var radioType: String?
    var backgroundRefresh: String?
    var pushPermission: String
    var pushSettings: [String: String]?
    var pushToken: String?

    func jsonObject() -> [String: Any] {
        var object: [String: Any] = [
            "deviceId": deviceId,
            "platform": platform,
            "osVersion": osVersion,
            "model": model,
            "manufacturer": manufacturer,
            "isIosAppOnMac": isiOSAppOnMac,
            "memoryTotalMb": memoryTotalMB,
            "cpuCores": cpuCores,
            "sdkVersion": sdkVersion,
            "locale": locale,
            "timezone": timezone,
            "uses24hClock": uses24HourClock,
            "measurementSystem": measurementSystem,
            "lowPowerMode": lowPowerMode,
            "thermalState": thermalState,
            "networkType": networkType,
            "networkExpensive": networkExpensive,
            "lowDataMode": lowDataMode,
            "pushPermission": pushPermission,
        ]
        object["idfv"] = idfv
        object["osName"] = osName
        object["modelName"] = modelName
        object["deviceType"] = deviceType
        object["appBundleId"] = appBundleId
        object["appVersion"] = appVersion
        object["appBuild"] = appBuild
        object["installSource"] = installSource
        object["firstSeenAt"] = firstSeenAt.map { $0 / 1000 } // Unix seconds (stored in ms)
        object["language"] = language
        object["region"] = region
        object["currency"] = currency
        object["screenWidth"] = screenWidth
        object["screenHeight"] = screenHeight
        object["screenScale"] = screenScale
        object["orientation"] = orientation
        object["darkMode"] = darkMode
        object["textSize"] = textSize
        object["accessibility"] = accessibility
        object["batteryLevel"] = batteryLevel
        object["batteryState"] = batteryState
        object["radioType"] = radioType
        object["backgroundRefresh"] = backgroundRefresh
        object["pushSettings"] = pushSettings
        object["pushToken"] = pushToken
        return object
    }

    /// Root `context` of a batch (CDP event API). The conventional keys the collector reads
    /// (app, device, os, locale, timezone) plus, under `raw`, every device field the SDK sends and
    /// the batch-level SDK fields in `batchFields`. All keys are camelCase.
    func collectorContext(batchFields: [String: Any]) -> [String: Any] {
        var app: [String: Any] = [:]
        let info = Bundle.main.infoDictionary
        app["name"] = (info?["CFBundleDisplayName"] as? String) ?? (info?["CFBundleName"] as? String)
        app["namespace"] = appBundleId
        app["version"] = appVersion
        app["build"] = appBuild
        var device: [String: Any] = ["id": deviceId, "model": model, "manufacturer": manufacturer]
        device["name"] = modelName
        device["type"] = deviceType
        var raw = jsonObject()
        raw.merge(batchFields) { _, batch in batch }
        return [
            "app": app,
            "device": device,
            "os": ["name": osName ?? "iOS", "version": osVersion],
            "library": ["name": Constants.libraryName, "version": sdkVersion],
            "locale": locale,
            "timezone": timezone,
            "raw": raw,
        ]
    }
}

/// Collects device details. UIKit values are captured on the main thread and cached;
/// everything else is read at send time on the SDK queue.
@available(iOSApplicationExtension, unavailable)
final class DeviceContext: @unchecked Sendable {
    /// UIKit state, refreshed on main (launch, foreground, become-active and change notifications).
    private struct MainThreadValues {
        var screen: (width: Double, height: Double, scale: Double)
        var osName: String
        var deviceType: String
        var orientation: String?
        var darkMode: Bool
        var textSize: String
        var accessibility: [String: Bool]
        var batteryLevel: Double?
        var batteryState: String
        var backgroundRefresh: String
    }

    private let lock = NSLock()
    private var mainValues: MainThreadValues?
    private var idfv: String?
    private var pushPermissionValue = "notDetermined"
    private var pushSettingsValue: [String: String]?
    private var pushTokenValue: String?
    private var installSourceValue: String?
    private var firstSeenAtValue: Int64?
    private var observerTokens: [NSObjectProtocol] = []
    /// Created on first use, under `lock`.
    private lazy var telephony = CTTelephonyNetworkInfo()

    let appBundleId = Bundle.main.bundleIdentifier
    let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    let appBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String

    static let model: String = {
        #if targetEnvironment(simulator)
        return ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? "Simulator"
        #else
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { buffer in
            String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
        }
        #endif
    }()

    var pushToken: String? {
        get { lock.lock(); defer { lock.unlock() }; return pushTokenValue }
        set { lock.lock(); pushTokenValue = newValue; lock.unlock() }
    }

    var pushPermission: String {
        lock.lock(); defer { lock.unlock() }
        return pushPermissionValue
    }

    /// First time the SDK ran on this install (epoch ms), loaded from UserDefaults at initialize.
    var firstSeenAt: Int64? {
        get { lock.lock(); defer { lock.unlock() }; return firstSeenAtValue }
        set { lock.lock(); firstSeenAtValue = newValue; lock.unlock() }
    }

    // MARK: Main-thread values

    /// Must run on the main thread (UIKit).
    func captureMainThreadValues() {
        dispatchPrecondition(condition: .onQueue(.main))
        let device = UIDevice.current
        // Battery values read as unknown until monitoring is on.
        if !device.isBatteryMonitoringEnabled { device.isBatteryMonitoringEnabled = true }
        let screen = UIScreen.main
        let application = UIApplication.shared
        let values = MainThreadValues(
            screen: (Double(screen.bounds.width), Double(screen.bounds.height), Double(screen.scale)),
            osName: device.systemName,
            deviceType: Self.deviceType(device.userInterfaceIdiom),
            orientation: Self.interfaceOrientation(application),
            darkMode: screen.traitCollection.userInterfaceStyle == .dark,
            textSize: Self.textSize(application.preferredContentSizeCategory),
            accessibility: [
                "voiceover": UIAccessibility.isVoiceOverRunning,
                "reduceMotion": UIAccessibility.isReduceMotionEnabled,
                "boldText": UIAccessibility.isBoldTextEnabled,
            ],
            batteryLevel: device.batteryLevel < 0 ? nil : (Double(device.batteryLevel) * 100).rounded() / 100,
            batteryState: Self.batteryState(device.batteryState),
            backgroundRefresh: Self.backgroundRefresh(application.backgroundRefreshStatus)
        )
        let vendorId = device.identifierForVendor?.uuidString
        lock.lock()
        mainValues = values
        idfv = vendorId ?? idfv
        lock.unlock()
    }

    /// Main thread. Keeps the cached UIKit values current while the app runs.
    func startObservingChanges() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard observerTokens.isEmpty else { return }
        let names: [Notification.Name] = [
            // Covers dark mode / text size changes made in Control Center or Settings.
            UIApplication.didBecomeActiveNotification,
            UIApplication.backgroundRefreshStatusDidChangeNotification,
            UIDevice.batteryLevelDidChangeNotification,
            UIDevice.batteryStateDidChangeNotification,
            UIDevice.orientationDidChangeNotification,
            UIContentSizeCategory.didChangeNotification,
            UIAccessibility.voiceOverStatusDidChangeNotification,
            UIAccessibility.reduceMotionStatusDidChangeNotification,
            UIAccessibility.boldTextStatusDidChangeNotification,
        ]
        observerTokens = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                // Next run loop turn, so the interface orientation has caught up with the device.
                DispatchQueue.main.async { self?.captureMainThreadValues() }
            }
        }
    }

    deinit {
        observerTokens.forEach(NotificationCenter.default.removeObserver)
    }

    // MARK: Push settings

    func refreshPushPermission(completion: (() -> Void)? = nil) {
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            let value: String
            switch settings.authorizationStatus {
            case .authorized: value = "authorized"
            case .denied: value = "denied"
            case .provisional: value = "provisional"
            case .ephemeral: value = "ephemeral"
            case .notDetermined: value = "notDetermined"
            @unknown default: value = "unknown"
            }
            let details = Self.pushSettings(settings)
            self?.lock.lock()
            self?.pushPermissionValue = value
            self?.pushSettingsValue = details
            self?.lock.unlock()
            completion?()
        }
    }

    // MARK: Install source

    /// Resolves once per launch: simulator, development (Xcode / ad hoc), testFlight or appStore.
    func resolveInstallSource() {
        #if targetEnvironment(simulator)
        setInstallSource("simulator")
        #else
        // Only Xcode, ad hoc and enterprise builds carry a provisioning profile.
        if Bundle.main.path(forResource: "embedded", ofType: "mobileprovision") != nil {
            setInstallSource("development")
            return
        }
        guard #available(iOS 16.0, *) else { return }
        Task.detached(priority: .utility) { [weak self] in
            guard let result = try? await AppTransaction.shared else { return }
            let transaction: AppTransaction
            switch result {
            case .verified(let value), .unverified(let value, _): transaction = value
            }
            switch transaction.environment {
            case .production: self?.setInstallSource("appStore")
            case .sandbox: self?.setInstallSource("testFlight")
            default: self?.setInstallSource("development")
            }
        }
        #endif
    }

    private func setInstallSource(_ value: String) {
        lock.lock()
        installSourceValue = value
        lock.unlock()
    }

    // MARK: Snapshot

    func snapshot(deviceId: String, network: ConnectivityMonitor.Snapshot) -> DeviceInfo {
        let locale = Locale.current
        let processInfo = ProcessInfo.processInfo
        let radio = radioType() // cross-process call: outside `lock`, which the main thread also takes
        lock.lock()
        defer { lock.unlock() }
        let ui = mainValues
        return DeviceInfo(
            deviceId: deviceId,
            idfv: idfv,
            osName: ui?.osName,
            osVersion: UIDevice.current.systemVersion,
            model: Self.model,
            modelName: DeviceModelNames.name(for: Self.model),
            deviceType: ui?.deviceType,
            isiOSAppOnMac: processInfo.isiOSAppOnMac,
            memoryTotalMB: Int(processInfo.physicalMemory / 1_048_576),
            cpuCores: processInfo.processorCount,
            appBundleId: appBundleId,
            appVersion: appVersion,
            appBuild: appBuild,
            installSource: installSourceValue,
            firstSeenAt: firstSeenAtValue,
            locale: locale.identifier,
            language: Locale.preferredLanguages.first,
            timezone: TimeZone.current.identifier,
            region: Self.region(locale),
            currency: Self.currency(locale),
            uses24HourClock: Self.uses24HourClock(locale),
            measurementSystem: Self.measurementSystem(locale),
            screenWidth: ui?.screen.width,
            screenHeight: ui?.screen.height,
            screenScale: ui?.screen.scale,
            orientation: ui?.orientation,
            darkMode: ui?.darkMode,
            textSize: ui?.textSize,
            accessibility: ui?.accessibility,
            batteryLevel: ui?.batteryLevel,
            batteryState: ui?.batteryState,
            lowPowerMode: processInfo.isLowPowerModeEnabled,
            thermalState: Self.thermalState(processInfo.thermalState),
            networkType: network.networkType,
            networkExpensive: network.isExpensive,
            lowDataMode: network.isConstrained,
            radioType: radio,
            backgroundRefresh: ui?.backgroundRefresh,
            pushPermission: pushPermissionValue,
            pushSettings: pushSettingsValue,
            pushToken: pushTokenValue
        )
    }

    /// Cellular generation of the data SIM, even while on Wi-Fi; nil without cellular service.
    /// Must be called without `lock` held.
    private func radioType() -> String? {
        #if targetEnvironment(simulator)
        // No cellular service; CoreTelephony only logs XPC errors here.
        return nil
        #else
        guard let technologies = telephony.serviceCurrentRadioAccessTechnology, !technologies.isEmpty else { return nil }
        let technology = telephony.dataServiceIdentifier.flatMap { technologies[$0] } ?? technologies.values.first
        switch technology {
        case CTRadioAccessTechnologyNR, CTRadioAccessTechnologyNRNSA: return "5G"
        case CTRadioAccessTechnologyLTE: return "LTE"
        case CTRadioAccessTechnologyWCDMA, CTRadioAccessTechnologyHSDPA, CTRadioAccessTechnologyHSUPA,
             CTRadioAccessTechnologyCDMAEVDORev0, CTRadioAccessTechnologyCDMAEVDORevA,
             CTRadioAccessTechnologyCDMAEVDORevB, CTRadioAccessTechnologyeHRPD:
            return "3G"
        case CTRadioAccessTechnologyGPRS, CTRadioAccessTechnologyEdge, CTRadioAccessTechnologyCDMA1x: return "2G"
        default: return nil
        }
        #endif
    }

    // MARK: Value mapping

    private static func deviceType(_ idiom: UIUserInterfaceIdiom) -> String {
        switch idiom {
        case .phone: return "phone"
        case .pad: return "pad"
        case .mac: return "mac"
        case .tv: return "tv"
        case .carPlay: return "carPlay"
        case .vision: return "vision"
        default: return "unknown"
        }
    }

    private static func interfaceOrientation(_ application: UIApplication) -> String? {
        let scenes = application.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return nil }
        if scene.interfaceOrientation.isLandscape { return "landscape" }
        if scene.interfaceOrientation.isPortrait { return "portrait" }
        return nil
    }

    private static func textSize(_ category: UIContentSizeCategory) -> String {
        switch category {
        case .extraSmall: return "extraSmall"
        case .small: return "small"
        case .medium: return "medium"
        case .large: return "large"
        case .extraLarge: return "extraLarge"
        case .extraExtraLarge: return "extraExtraLarge"
        case .extraExtraExtraLarge: return "extraExtraExtraLarge"
        case .accessibilityMedium: return "accessibilityMedium"
        case .accessibilityLarge: return "accessibilityLarge"
        case .accessibilityExtraLarge: return "accessibilityExtraLarge"
        case .accessibilityExtraExtraLarge: return "accessibilityExtraExtraLarge"
        case .accessibilityExtraExtraExtraLarge: return "accessibilityExtraExtraExtraLarge"
        default: return "unknown"
        }
    }

    private static func batteryState(_ state: UIDevice.BatteryState) -> String {
        switch state {
        case .unplugged: return "unplugged"
        case .charging: return "charging"
        case .full: return "full"
        default: return "unknown"
        }
    }

    private static func backgroundRefresh(_ status: UIBackgroundRefreshStatus) -> String {
        switch status {
        case .available: return "available"
        case .denied: return "denied"
        case .restricted: return "restricted"
        @unknown default: return "unknown"
        }
    }

    private static func thermalState(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    private static func region(_ locale: Locale) -> String? {
        if #available(iOS 16, *) { return locale.region?.identifier }
        return locale.regionCode
    }

    private static func currency(_ locale: Locale) -> String? {
        if #available(iOS 16, *) { return locale.currency?.identifier }
        return locale.currencyCode
    }

    /// The "j" template resolves to the locale's preferred hour format, honoring the user's 24-hour setting.
    private static func uses24HourClock(_ locale: Locale) -> Bool {
        guard let format = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: locale) else { return false }
        return !format.contains("a")
    }

    private static func measurementSystem(_ locale: Locale) -> String {
        if #available(iOS 16, *) {
            switch locale.measurementSystem {
            case .us: return "us"
            case .uk: return "uk"
            default: return "metric"
            }
        }
        return locale.usesMetricSystem ? "metric" : "us"
    }

    private static func pushSettings(_ settings: UNNotificationSettings) -> [String: String] {
        func describe(_ setting: UNNotificationSetting) -> String {
            switch setting {
            case .enabled: return "enabled"
            case .disabled: return "disabled"
            case .notSupported: return "notSupported"
            @unknown default: return "unknown"
            }
        }
        let alertStyle: String
        switch settings.alertStyle {
        case .none: alertStyle = "none"
        case .banner: alertStyle = "banner"
        case .alert: alertStyle = "alert"
        @unknown default: alertStyle = "unknown"
        }
        let showPreviews: String
        switch settings.showPreviewsSetting {
        case .always: showPreviews = "always"
        case .whenAuthenticated: showPreviews = "whenAuthenticated"
        case .never: showPreviews = "never"
        @unknown default: showPreviews = "unknown"
        }
        return [
            "alert": describe(settings.alertSetting),
            "badge": describe(settings.badgeSetting),
            "sound": describe(settings.soundSetting),
            "lockScreen": describe(settings.lockScreenSetting),
            "notificationCenter": describe(settings.notificationCenterSetting),
            "criticalAlert": describe(settings.criticalAlertSetting),
            "timeSensitive": describe(settings.timeSensitiveSetting),
            "scheduledDelivery": describe(settings.scheduledDeliverySetting),
            "alertStyle": alertStyle,
            "showPreviews": showPreviews,
        ]
    }
}

/// Marketing names for `utsname.machine` model codes. Unknown codes return nil; the raw
/// `model` is always sent, so the server can name devices released after this SDK.
enum DeviceModelNames {
    static func name(for model: String) -> String? { names[model] }

    private static let names: [String: String] = [
        // iPhone
        "iPhone8,1": "iPhone 6s", "iPhone8,2": "iPhone 6s Plus", "iPhone8,4": "iPhone SE (1st generation)",
        "iPhone9,1": "iPhone 7", "iPhone9,3": "iPhone 7", "iPhone9,2": "iPhone 7 Plus", "iPhone9,4": "iPhone 7 Plus",
        "iPhone10,1": "iPhone 8", "iPhone10,4": "iPhone 8", "iPhone10,2": "iPhone 8 Plus", "iPhone10,5": "iPhone 8 Plus",
        "iPhone10,3": "iPhone X", "iPhone10,6": "iPhone X",
        "iPhone11,2": "iPhone XS", "iPhone11,4": "iPhone XS Max", "iPhone11,6": "iPhone XS Max", "iPhone11,8": "iPhone XR",
        "iPhone12,1": "iPhone 11", "iPhone12,3": "iPhone 11 Pro", "iPhone12,5": "iPhone 11 Pro Max",
        "iPhone12,8": "iPhone SE (2nd generation)",
        "iPhone13,1": "iPhone 12 mini", "iPhone13,2": "iPhone 12", "iPhone13,3": "iPhone 12 Pro", "iPhone13,4": "iPhone 12 Pro Max",
        "iPhone14,4": "iPhone 13 mini", "iPhone14,5": "iPhone 13", "iPhone14,2": "iPhone 13 Pro", "iPhone14,3": "iPhone 13 Pro Max",
        "iPhone14,6": "iPhone SE (3rd generation)",
        "iPhone14,7": "iPhone 14", "iPhone14,8": "iPhone 14 Plus", "iPhone15,2": "iPhone 14 Pro", "iPhone15,3": "iPhone 14 Pro Max",
        "iPhone15,4": "iPhone 15", "iPhone15,5": "iPhone 15 Plus", "iPhone16,1": "iPhone 15 Pro", "iPhone16,2": "iPhone 15 Pro Max",
        "iPhone17,3": "iPhone 16", "iPhone17,4": "iPhone 16 Plus", "iPhone17,1": "iPhone 16 Pro", "iPhone17,2": "iPhone 16 Pro Max",
        "iPhone17,5": "iPhone 16e",
        "iPhone18,3": "iPhone 17", "iPhone18,4": "iPhone Air", "iPhone18,1": "iPhone 17 Pro", "iPhone18,2": "iPhone 17 Pro Max",
        "iPhone18,5": "iPhone 17e",
        "iPhone19,2": "iPhone 18 Pro", "iPhone19,3": "iPhone 18 Pro Max", "iPhone19,4": "iPhone Duo",
        // iPod
        "iPod9,1": "iPod touch (7th generation)",
        // iPad
        "iPad5,1": "iPad mini 4", "iPad5,2": "iPad mini 4", "iPad5,3": "iPad Air 2", "iPad5,4": "iPad Air 2",
        "iPad6,3": "iPad Pro (9.7-inch)", "iPad6,4": "iPad Pro (9.7-inch)",
        "iPad6,7": "iPad Pro (12.9-inch) (1st generation)", "iPad6,8": "iPad Pro (12.9-inch) (1st generation)",
        "iPad6,11": "iPad (5th generation)", "iPad6,12": "iPad (5th generation)",
        "iPad7,1": "iPad Pro (12.9-inch) (2nd generation)", "iPad7,2": "iPad Pro (12.9-inch) (2nd generation)",
        "iPad7,3": "iPad Pro (10.5-inch)", "iPad7,4": "iPad Pro (10.5-inch)",
        "iPad7,5": "iPad (6th generation)", "iPad7,6": "iPad (6th generation)",
        "iPad7,11": "iPad (7th generation)", "iPad7,12": "iPad (7th generation)",
        "iPad8,1": "iPad Pro (11-inch) (1st generation)", "iPad8,2": "iPad Pro (11-inch) (1st generation)",
        "iPad8,3": "iPad Pro (11-inch) (1st generation)", "iPad8,4": "iPad Pro (11-inch) (1st generation)",
        "iPad8,5": "iPad Pro (12.9-inch) (3rd generation)", "iPad8,6": "iPad Pro (12.9-inch) (3rd generation)",
        "iPad8,7": "iPad Pro (12.9-inch) (3rd generation)", "iPad8,8": "iPad Pro (12.9-inch) (3rd generation)",
        "iPad8,9": "iPad Pro (11-inch) (2nd generation)", "iPad8,10": "iPad Pro (11-inch) (2nd generation)",
        "iPad8,11": "iPad Pro (12.9-inch) (4th generation)", "iPad8,12": "iPad Pro (12.9-inch) (4th generation)",
        "iPad11,1": "iPad mini (5th generation)", "iPad11,2": "iPad mini (5th generation)",
        "iPad11,3": "iPad Air (3rd generation)", "iPad11,4": "iPad Air (3rd generation)",
        "iPad11,6": "iPad (8th generation)", "iPad11,7": "iPad (8th generation)",
        "iPad12,1": "iPad (9th generation)", "iPad12,2": "iPad (9th generation)",
        "iPad13,1": "iPad Air (4th generation)", "iPad13,2": "iPad Air (4th generation)",
        "iPad13,4": "iPad Pro (11-inch) (3rd generation)", "iPad13,5": "iPad Pro (11-inch) (3rd generation)",
        "iPad13,6": "iPad Pro (11-inch) (3rd generation)", "iPad13,7": "iPad Pro (11-inch) (3rd generation)",
        "iPad13,8": "iPad Pro (12.9-inch) (5th generation)", "iPad13,9": "iPad Pro (12.9-inch) (5th generation)",
        "iPad13,10": "iPad Pro (12.9-inch) (5th generation)", "iPad13,11": "iPad Pro (12.9-inch) (5th generation)",
        "iPad13,16": "iPad Air (5th generation)", "iPad13,17": "iPad Air (5th generation)",
        "iPad13,18": "iPad (10th generation)", "iPad13,19": "iPad (10th generation)",
        "iPad14,1": "iPad mini (6th generation)", "iPad14,2": "iPad mini (6th generation)",
        "iPad14,3": "iPad Pro (11-inch) (4th generation)", "iPad14,4": "iPad Pro (11-inch) (4th generation)",
        "iPad14,5": "iPad Pro (12.9-inch) (6th generation)", "iPad14,6": "iPad Pro (12.9-inch) (6th generation)",
        "iPad14,8": "iPad Air 11-inch (M2)", "iPad14,9": "iPad Air 11-inch (M2)",
        "iPad14,10": "iPad Air 13-inch (M2)", "iPad14,11": "iPad Air 13-inch (M2)",
        "iPad15,3": "iPad Air 11-inch (M3)", "iPad15,4": "iPad Air 11-inch (M3)",
        "iPad15,5": "iPad Air 13-inch (M3)", "iPad15,6": "iPad Air 13-inch (M3)",
        "iPad15,7": "iPad (A16)", "iPad15,8": "iPad (A16)",
        "iPad16,1": "iPad mini (A17 Pro)", "iPad16,2": "iPad mini (A17 Pro)",
        "iPad16,3": "iPad Pro 11-inch (M4)", "iPad16,4": "iPad Pro 11-inch (M4)",
        "iPad16,5": "iPad Pro 13-inch (M4)", "iPad16,6": "iPad Pro 13-inch (M4)",
        "iPad16,8": "iPad Air 11-inch (M4)", "iPad16,9": "iPad Air 11-inch (M4)",
        "iPad16,10": "iPad Air 13-inch (M4)", "iPad16,11": "iPad Air 13-inch (M4)",
        "iPad17,1": "iPad Pro 11-inch (M5)", "iPad17,2": "iPad Pro 11-inch (M5)",
        "iPad17,3": "iPad Pro 13-inch (M5)", "iPad17,4": "iPad Pro 13-inch (M5)",
        "iPad19,1": "iPad mini (A20 Pro)", "iPad19,2": "iPad mini (A20 Pro)",
    ]
}
