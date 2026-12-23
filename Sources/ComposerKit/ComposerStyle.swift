import SwiftUI

#if os(macOS)
import AppKit
public typealias PlatformView = NSView
public typealias PlatformPasteboard = NSPasteboard
typealias PlatformColor = NSColor
typealias PlatformFont = NSFont
typealias PlatformImage = NSImage
#else
import UIKit
public typealias PlatformView = UIView
public typealias PlatformPasteboard = UIPasteboard
typealias PlatformColor = UIColor
typealias PlatformFont = UIFont
typealias PlatformImage = UIImage
#endif

/// What an app gives the composer of its own: colors, type, sizes, icons and translations. Set once,
/// before the first composer shows; without it (tests) the system's colors stand in.
public struct ComposerStyle {
    nonisolated(unsafe) public static var shared = ComposerStyle()

    public var ink = Color.primary, muted = Color.secondary
    /// The caret, and the fill of a button that can act, with what is on it.
    public var caret = Color.accentColor, accent = Color.accentColor, onAccent = Color.white
    /// A quiet accent fill (Send now, the selected row) and a mention's pill.
    public var accentSoft = Color.accentColor.opacity(0.3), pill = Color.accentColor.opacity(0.4)
    /// The glass's tint, and the controls on it.
    public var well = Color.gray, control = Color.black
    public var body = Font.body, label = Font.callout, caption = Font.caption
    /// The size of what the user writes, and of the name in a pill.
    public var textSize: CGFloat = 15, pillSize: CGFloat = 13
    /// Every line is this tall whatever is on it (pills, emoji), so none moves its neighbors.
    public var lineHeight: CGFloat = 20
    /// The composer showing one line: its buttons take a square of this side.
    public var height: CGFloat = 38
    /// A row of the `@` list.
    public var rowHeight: CGFloat = 26
    public var radius: CGFloat = 18, listRadius: CGFloat = 14, rowRadius: CGFloat = 10
    /// A row's icon, `size` points wide and sharp at `scale`.
    public var icon: (_ item: PickerItem, _ size: CGFloat, _ scale: CGFloat) -> CGImage? = { _, _, _ in nil }
    /// A project's tile, 16 points wide.
    public var tile: @MainActor (String) -> AnyView = { _ in AnyView(EmptyView()) }
    /// Translates the composer's own words, whose keys are the English text.
    public var text: (String.LocalizationValue) -> String = { String(localized: $0) }

    public init() {}
}

func L(_ key: String.LocalizationValue) -> String { ComposerStyle.shared.text(key) }
