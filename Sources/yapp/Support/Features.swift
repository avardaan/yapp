import Foundation

/// A feature that ships turned off until it is ready. Each has a name and summary so a future
/// "Experimental Features" menu can list them as they are.
enum Feature: String, CaseIterable {
    /// Advanced → Live Dictation: streams speech through Nemotron (downloaded when turned on) and
    /// previews words in the pill while the shortcut is held.
    case liveDictation
    /// Advanced → Show Sonoscope: a window with a live waveform of what yapp hears and the text it
    /// transcribes. The start of an audio lab.
    case sonoscope
    /// Inside Sonoscope: pick which dictation model yapp uses.
    case sonoscopeModelSelector = "sonoscope.modelSelector"

    /// A nested feature is on only when its parent is on too.
    var parent: Feature? {
        switch self {
        case .sonoscopeModelSelector: return .sonoscope
        default: return nil
        }
    }

    var title: String {
        switch self {
        case .liveDictation: return "Live Dictation"
        case .sonoscope: return "Sonoscope"
        case .sonoscopeModelSelector: return "Model Selector"
        }
    }

    var summary: String {
        switch self {
        case .liveDictation: return "See words appear while you speak. Downloads an extra model."
        case .sonoscope: return "Watch the audio yapp hears and the text it produces."
        case .sonoscopeModelSelector: return "Choose the speech model from Sonoscope. May download a model."
        }
    }
}

/// Feature flags, stored together as one dictionary in yapp's preferences and read once at launch.
/// No UI yet; turn one on with, for example:
///   defaults write com.zeroslop.yapp features -dict-add liveDictation -bool true
///   defaults write com.zeroslop.yapp features -dict-add sonoscope.modelSelector -bool true
/// then relaunch. Nested features (parent.child) also need their parent on. A missing entry means off. Remove a feature once it ships for everyone.
enum Features {
    static let key = "features"
    private static let enabledSet: Set<Feature> = load(UserDefaults.standard)

    static func isOn(_ feature: Feature) -> Bool {
        enabledSet.contains(feature) && (feature.parent.map(isOn) ?? true)
    }

    /// For diagnostics: the features that are on, e.g. "liveDictation", or "none".
    static var enabled: String {
        let names = Feature.allCases.filter(isOn).map(\.rawValue)
        return names.isEmpty ? "none" : names.joined(separator: ",")
    }

    static func load(_ defaults: UserDefaults) -> Set<Feature> {
        let flags = defaults.dictionary(forKey: key) ?? [:]
        return Set(Feature.allCases.filter { (flags[$0.rawValue] as? Bool) == true })
    }
}
