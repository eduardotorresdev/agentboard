import Foundation

/// Localized text the core writes where the user reads it (why a program didn't start, the
/// marker between a runner's runs). Translations live in `Resources/<lang>.lproj`.
func L(_ key: String.LocalizationValue) -> String {
    String(localized: key, bundle: .resources)
}

extension Bundle {
    /// This module's resources. The app ships them in Contents/Resources, where codesign allows
    /// them; SwiftPM's generated `module` looks where its version decides (Xcode 26's: beside the
    /// app, so a release built on CI trapped at launch), so it's only the fallback (`swift run`, tests).
    static let resources: Bundle = Bundle.main.resourceURL.flatMap { Bundle(url: $0.appendingPathComponent("AgentBoard_Orchestration.bundle")) } ?? .module
}
