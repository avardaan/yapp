import Foundation

/// Feature flags: unfinished work ships in the app but stays off and inert until its flag is on.
/// Flags are read once at launch. There is no UI for them; turn one on with, for example:
///   defaults write com.zeroslop.yapp experimentalModels -bool true
/// then relaunch. Remove a flag once its feature ships for everyone.
enum Features {
    /// Advanced → Live Dictation (Nemotron streaming, downloaded when turned on). Off: no menu
    /// item, and nothing of Live Dictation runs or downloads.
    static let experimentalModels = UserDefaults.standard.bool(forKey: "experimentalModels")

    /// For diagnostics: the flags that are on, e.g. "experimentalModels", or "none".
    static var enabled: String {
        [experimentalModels ? "experimentalModels" : nil].compactMap { $0 }.joined(separator: ",").nilIfEmpty ?? "none"
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
