import Foundation

/// A feature that ships turned off until it is ready. Each has a name and summary so a future
/// "Experimental Features" menu can list them as they are.
enum Feature: String, CaseIterable {
    /// Advanced → Live Dictation: streams speech through Nemotron (downloaded when turned on) and
    /// previews words in the pill while the shortcut is held.
    case liveDictation

    var title: String {
        switch self {
        case .liveDictation: return "Live Dictation"
        }
    }

    var summary: String {
        switch self {
        case .liveDictation: return "See words appear while you speak. Downloads an extra model."
        }
    }
}

/// Feature flags, stored together as one dictionary in yapp's preferences and read once at launch.
/// No UI yet; turn one on with, for example:
///   defaults write com.zeroslop.yapp features -dict-add liveDictation -bool true
/// then relaunch. A missing entry means off. Remove a feature once it ships for everyone.
enum Features {
    static let key = "features"
    private static let enabledSet: Set<Feature> = load(UserDefaults.standard)

    static func isOn(_ feature: Feature) -> Bool { enabledSet.contains(feature) }

    /// For diagnostics: the features that are on, e.g. "liveDictation", or "none".
    static var enabled: String {
        let names = Feature.allCases.filter(isOn).map(\.rawValue)
        return names.isEmpty ? "none" : names.joined(separator: ",")
    }

    static func load(_ defaults: UserDefaults) -> Set<Feature> {
        // Earlier builds used a single experimentalModels key for Live Dictation.
        if defaults.object(forKey: "experimentalModels") != nil {
            if defaults.bool(forKey: "experimentalModels") {
                var flags = defaults.dictionary(forKey: key) ?? [:]
                flags[Feature.liveDictation.rawValue] = true
                defaults.set(flags, forKey: key)
            }
            defaults.removeObject(forKey: "experimentalModels")
        }
        let flags = defaults.dictionary(forKey: key) ?? [:]
        return Set(Feature.allCases.filter { (flags[$0.rawValue] as? Bool) == true })
    }
}
