import Foundation
#if canImport(UIKit)
import UIKit
#endif

enum AppReferDeviceInfo {
    /// The running app's version and build, saved with every event when it is tracked, so an event
    /// sent later (offline, retried, after an update) still says which version it happened on.
    static func appVersionFields(_ info: [String: Any]? = Bundle.main.infoDictionary) -> [String: String] {
        var out: [String: String] = [:]
        if let v = info?["CFBundleShortVersionString"] as? String, !v.isEmpty { out["app_version"] = v }
        if let b = info?["CFBundleVersion"] as? String, !b.isEmpty { out["app_build"] = b }
        return out
    }

    static func collect() -> [String: Any] {
        var info: [String: Any] = [
            "platform": "ios",
            "locale": Locale.current.identifier,
            "timezone": TimeZone.current.identifier,
        ]

        // App info from Bundle
        if let bundleInfo = Bundle.main.infoDictionary {
            info["app_version"] = bundleInfo["CFBundleShortVersionString"] as? String ?? ""
            info["app_build"] = bundleInfo["CFBundleVersion"] as? String ?? ""
        }
        info["bundle_id"] = Bundle.main.bundleIdentifier ?? ""

        // Device model via utsname
        var systemInfo = utsname()
        uname(&systemInfo)
        let machine = withUnsafeBytes(of: &systemInfo.machine) { rawPtr in
            guard let ptr = rawPtr.baseAddress?.assumingMemoryBound(to: CChar.self) else {
                return "unknown"
            }
            return String(cString: ptr)
        }
        info["model"] = machine

        #if canImport(UIKit)
        info["os_version"] = UIDevice.current.systemVersion
        info["device_name"] = UIDevice.current.name
        #endif

        #if targetEnvironment(simulator)
        info["is_physical_device"] = false
        #else
        info["is_physical_device"] = true
        #endif

        return info
    }
}
