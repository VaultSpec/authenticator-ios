import CoreText
import SwiftUI
import UIKit

/// IBM Plex Sans for all text, titles in its heavier weights, and IBM Plex Mono for codes, passwords and keys
/// (SIL Open Font Licence, see licenses/), the same as VaultSpec Mail. Everything follows Dynamic Type.
enum PassFont {
    static let sans = "IBM Plex Sans"
    static let mono = "IBM Plex Mono"

    private static let registered: Bool = {
        var any = false
        for name in ["IBMPlexSans-Variable", "IBMPlexMono-Regular", "IBMPlexMono-Bold"] {
            guard let url = Bundle.main.url(forResource: name, withExtension: "ttf") else { continue }
            // Fails harmlessly if it was registered already
            any = CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil) || any
        }
        return any
    }()

    /// Registers the fonts with this process once.
    static func register() { _ = registered }

    /// The point size of a system text style at the default content size, on this platform.
    static func size(of style: Font.TextStyle) -> CGFloat {
        let base = UITraitCollection(preferredContentSizeCategory: .large)
        return UIFont.preferredFont(forTextStyle: style.uiKit, compatibleWith: base).pointSize
    }

    /// Plex Sans for UIKit (navigation bars), scaled with Dynamic Type like `style`.
    static func uiFont(_ style: UIFont.TextStyle, _ weight: String) -> UIFont {
        register()
        let base = UITraitCollection(preferredContentSizeCategory: .large)
        let size = UIFont.preferredFont(forTextStyle: style, compatibleWith: base).pointSize
        guard let font = UIFont(name: "IBMPlexSans-\(weight)", size: size) else { return .preferredFont(forTextStyle: style) }
        return UIFontMetrics(forTextStyle: style).scaledFont(for: font)
    }

    /// Plex Sans in the navigation bars, their buttons and segmented pickers, which SwiftUI draws with UIKit.
    static func styleUIKitControls() {
        let bar = UINavigationBar.appearance()
        bar.titleTextAttributes = [.font: uiFont(.headline, "SemiBold")]
        bar.largeTitleTextAttributes = [.font: uiFont(.largeTitle, "Bold")]
        let item = UIBarButtonItem.appearance()
        item.setTitleTextAttributes([.font: uiFont(.body, "Regular")], for: .normal)
        item.setTitleTextAttributes([.font: uiFont(.body, "Regular")], for: .highlighted)
        // SwiftUI's segmented pickers
        let segments = UISegmentedControl.appearance()
        segments.setTitleTextAttributes([.font: uiFont(.subheadline, "Medium")], for: .normal)
        segments.setTitleTextAttributes([.font: uiFont(.subheadline, "SemiBold")], for: .selected)
    }
}

extension Font {
    /// IBM Plex Sans at the size of a system text style, scaling with it.
    static func plex(_ style: Font.TextStyle, _ weight: Font.Weight = .regular) -> Font {
        plex(size: PassFont.size(of: style), weight, relativeTo: style)
    }

    /// IBM Plex Sans at `size`, scaling with `style`.
    static func plex(size: CGFloat, _ weight: Font.Weight = .regular, relativeTo style: Font.TextStyle = .body) -> Font {
        PassFont.register()
        return .custom(PassFont.sans, size: size, relativeTo: style).weight(weight)
    }

    /// IBM Plex Mono at the size of a system text style, for codes, passwords and keys. Every figure is the same width.
    static func plexMono(_ style: Font.TextStyle, _ weight: Font.Weight = .regular) -> Font {
        plexMono(size: PassFont.size(of: style), weight, relativeTo: style)
    }

    /// IBM Plex Mono at `size`, scaling with `style`.
    static func plexMono(size: CGFloat, _ weight: Font.Weight = .regular, relativeTo style: Font.TextStyle = .body) -> Font {
        PassFont.register()
        return .custom(PassFont.mono, size: size, relativeTo: style).weight(weight)
    }
}

private extension Font.TextStyle {
    var uiKit: UIFont.TextStyle {
        switch self {
        case .largeTitle: .largeTitle
        case .title: .title1
        case .title2: .title2
        case .title3: .title3
        case .headline: .headline
        case .subheadline: .subheadline
        case .callout: .callout
        case .footnote: .footnote
        case .caption: .caption1
        case .caption2: .caption2
        default: .body
        }
    }
}
