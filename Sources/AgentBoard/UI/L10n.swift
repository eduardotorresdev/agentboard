import Foundation

/// Localized UI string. Keys are the English text; translations live in
/// `Resources/<lang>.lproj/Localizable.strings` (Portuguese only for now).
/// SwiftPM executables keep resources in `Bundle.module`, not `Bundle.main`.
func L(_ key: String.LocalizationValue) -> String {
    String(localized: key, bundle: .resources)
}

extension Bundle {
    /// This module's resources. The app ships them in Contents/Resources, where codesign allows
    /// them; SwiftPM's generated `module` looks where its version decides (Xcode 26's: beside the
    /// app, so a release built on CI trapped at launch), so it's only the fallback (`swift run`, tests).
    static let resources: Bundle = Bundle.main.resourceURL.flatMap { Bundle(url: $0.appendingPathComponent("AgentBoard_AgentBoard.bundle")) } ?? .module
}
