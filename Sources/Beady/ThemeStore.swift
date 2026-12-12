import AppKit
import BeadsCore
import BeadsPresentation
import Observation
import SwiftUI

extension Color {
    init(_ rgb: RGB) {
        self.init(.sRGB, red: rgb.red, green: rgb.green, blue: rgb.blue, opacity: 1)
    }
}

/// The chosen appearance, themes and text size, remembered between launches in UserDefaults
/// (`~/Library/Preferences/me.bitsby.beady.plist`, the standard place for app settings).
@MainActor
@Observable
final class ThemeStore {
    /// The choice, plus whatever is being tried on. Previews are never saved.
    private(set) var selection: ThemeSelection { didSet { save(); applyToApp() } }

    var appearance: AppearancePreference {
        get { selection.appearance }
        set { selection.appearance = newValue }
    }

    var darkThemeName: String {
        get { selection.darkName }
        set { selection.darkName = newValue }
    }

    var lightThemeName: String {
        get { selection.lightName }
        set { selection.lightName = newValue }
    }
    var textSize: TextSize { didSet { save() } }
    var sidebarStyle: SidebarStyle { didSet { save() } }
    /// Set from the system's Increase Contrast setting; the high-contrast themes win while it's on.
    private(set) var systemWantsHighContrast: Bool

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored nonisolated(unsafe) private var accessibilityObserver: NSObjectProtocol?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        selection = ThemeSelection(
            appearance: AppearancePreference(rawValue: defaults.string(forKey: "appearance") ?? "") ?? .system,
            darkName: defaults.string(forKey: "darkTheme") ?? Theme.defaultDark.name,
            lightName: defaults.string(forKey: "lightTheme") ?? Theme.defaultLight.name
        )
        textSize = TextSize(rawValue: defaults.string(forKey: "textSize") ?? "") ?? .default
        sidebarStyle = SidebarStyle(rawValue: defaults.string(forKey: "sidebarStyle") ?? "") ?? .themed
        systemWantsHighContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        applyToApp()
    }

    deinit {
        if let accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver)
        }
    }

    /// The theme to draw with, given the setting, any preview, and what macOS is doing.
    func theme(for colorScheme: ColorScheme) -> Theme {
        selection.resolved(systemIsDark: colorScheme == .dark, highContrast: systemWantsHighContrast)
    }

    /// Try a theme on without keeping it.
    func preview(_ theme: Theme?) {
        selection.preview(theme)
    }

    /// Apply: the previewed theme becomes the setting.
    func commitPreview() {
        selection.commitPreview()
    }

    /// Leaving the picker without applying.
    func cancelPreview() {
        selection.cancelPreview()
    }

    var previewed: Theme? { selection.previewed }

    /// Watches the system's Increase Contrast setting, so accessibility wins without a relaunch.
    func watchAccessibility() {
        guard accessibilityObserver == nil else { return }
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: NSWorkspace.shared,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.systemWantsHighContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            }
        }
    }

    /// Paints the window itself, so the title bar and the edges around our views belong to the
    /// theme rather than to macOS's default grey.
    func paintWindows(_ background: RGB) {
        let color = NSColor(srgbRed: background.red, green: background.green, blue: background.blue, alpha: 1)
        for window in NSApp?.windows ?? [] where window.isVisible {
            window.backgroundColor = color
            window.titlebarAppearsTransparent = true
        }
    }

    /// Back to how a fresh install looks: the system appearance, the default themes, text size
    /// and sidebar. Used by Reset Configuration, which wipes the saved keys straight after.
    func restoreDefaults() {
        selection = ThemeSelection()
        textSize = .default
        sidebarStyle = .themed
    }

    /// Light/dark applies to the window chrome too, not just our own drawing.
    private func applyToApp() {
        NSApp?.appearance = switch selection.effectiveAppearance {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }

    private func save() {
        // A preview is never written: only Apply changes what comes back next launch.
        defaults.set(selection.appearance.rawValue, forKey: "appearance")
        defaults.set(selection.darkName, forKey: "darkTheme")
        defaults.set(selection.lightName, forKey: "lightTheme")
        defaults.set(textSize.rawValue, forKey: "textSize")
        defaults.set(sidebarStyle.rawValue, forKey: "sidebarStyle")
    }
}

/// Which sidebar treatment the window is using, alongside the theme.
private struct SidebarStyleKey: EnvironmentKey {
    static let defaultValue = SidebarStyle.themed
}

extension EnvironmentValues {
    var sidebarStyle: SidebarStyle {
        get { self[SidebarStyleKey.self] }
        set { self[SidebarStyleKey.self] = newValue }
    }
}

private struct ThemeKey: EnvironmentKey {
    static let defaultValue = Theme.defaultDark
}

extension EnvironmentValues {
    var theme: Theme {
        get { self[ThemeKey.self] }
        set { self[ThemeKey.self] = newValue }
    }
}

/// What macOS actually paints an emphasized selection with: the user's *system* accent — any of
/// Apple's eight, chosen in System Settings — not the theme's accent and not the window's tint.
/// It's a dynamic colour, so it's resolved at draw time against the app's current appearance,
/// and the foreground to sit on it is derived by contrast rather than assumed white: the stock
/// blue wants white, but graphite, yellow or a pale accent wants dark.
@MainActor
enum SystemSelection {
    static var background: RGB {
        var resolved = RGB(0, 0.4, 1)
        let appearance = NSApp?.effectiveAppearance ?? NSAppearance.currentDrawing()
        appearance.performAsCurrentDrawingAppearance {
            if let color = NSColor.selectedContentBackgroundColor.usingColorSpace(.sRGB) {
                resolved = RGB(color.redComponent, color.greenComponent, color.blueComponent)
            }
        }
        return resolved
    }

    /// The one colour everything on an emphasized row — text, icons, badges, meters — is drawn in.
    static var foreground: Color { Color(RGB.legibleForeground(on: background)) }
}

extension Theme {
    var background: Color { Color(colors.background) }
    var surface: Color { Color(colors.surface) }
    var border: Color { Color(colors.border) }
    var text: Color { Color(colors.text) }
    var secondaryText: Color { Color(colors.secondaryText) }
    var accent: Color { Color(colors.accent) }
    /// Contrasting foreground (black or white, >= 4.5:1 WCAG) for content drawn on `accent`.
    var onAccent: Color { Color(RGB.legibleForeground(on: colors.accent)) }
    var selection: Color { Color(colors.selection) }
    var blocked: Color { Color(colors.blocked) }
    var pinned: Color { Color(colors.pinned) }
    var starred: Color { Color(colors.starred) }

    func color(_ category: StatusCategory) -> Color { Color(colors.category(category)) }
}
