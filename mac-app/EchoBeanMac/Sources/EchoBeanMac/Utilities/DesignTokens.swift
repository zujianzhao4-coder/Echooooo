import AppKit
import SwiftUI

enum DesignTokens {
    enum Radius {
        static let card: CGFloat = 14
        static let control: CGFloat = 9
        static let banner: CGFloat = 11
        static let pill: CGFloat = 999
    }

    enum Spacing {
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 20
        static let xxl: CGFloat = 24
    }

    enum Layout {
        static let controlHeight: CGFloat = 34
        static let hairline: CGFloat = 1
        static let cardPadding: CGFloat = 16
        static let pageMaxWidth: CGFloat = 780
        static let settingsLabelWidth: CGFloat = 110
        static let settingsPickerWidth: CGFloat = 240
    }

    enum Colors {
        private static func dynamic(light: NSColor, dark: NSColor) -> Color {
            Color(nsColor: NSColor(name: nil) { appearance in
                let best = appearance.bestMatch(from: [.darkAqua, .aqua])
                return best == .darkAqua ? dark : light
            })
        }

        /// Signature Echooooo Acoustic Teal (#0E8A7E light / #2DD4BF dark)
        static let accent = dynamic(
            light: NSColor(srgbRed: 14.0 / 255.0, green: 138.0 / 255.0, blue: 126.0 / 255.0, alpha: 1.0),
            dark: NSColor(srgbRed: 45.0 / 255.0, green: 212.0 / 255.0, blue: 191.0 / 255.0, alpha: 1.0)
        )

        /// Deep Midnight Indigo companion (#1E2B58 light / #818CF8 dark)
        static let indigo = dynamic(
            light: NSColor(srgbRed: 30.0 / 255.0, green: 43.0 / 255.0, blue: 88.0 / 255.0, alpha: 1.0),
            dark: NSColor(srgbRed: 129.0 / 255.0, green: 140.0 / 255.0, blue: 248.0 / 255.0, alpha: 1.0)
        )

        static let teal = accent

        /// Warm Studio Amber for highlights & stars (#D97706 light / #FBBF24 dark)
        static let amber = dynamic(
            light: NSColor(srgbRed: 217.0 / 255.0, green: 119.0 / 255.0, blue: 6.0 / 255.0, alpha: 1.0),
            dark: NSColor(srgbRed: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0, alpha: 1.0)
        )

        /// Tactile Studio Coral for active recording (#E5484D light / #FB7185 dark)
        static let coral = dynamic(
            light: NSColor(srgbRed: 229.0 / 255.0, green: 72.0 / 255.0, blue: 77.0 / 255.0, alpha: 1.0),
            dark: NSColor(srgbRed: 251.0 / 255.0, green: 113.0 / 255.0, blue: 133.0 / 255.0, alpha: 1.0)
        )

        /// Warm Alabaster Paper (light) / Deep Obsidian Ink (dark)
        static let windowBackground = dynamic(
            light: NSColor(srgbRed: 246.0 / 255.0, green: 245.0 / 255.0, blue: 241.0 / 255.0, alpha: 1.0),
            dark: NSColor(srgbRed: 14.0 / 255.0, green: 18.0 / 255.0, blue: 27.0 / 255.0, alpha: 1.0)
        )

        /// Warm Stone Ivory Sidebar (light) / Deep Slate Sidebar (dark)
        static let sidebarBackground = dynamic(
            light: NSColor(srgbRed: 239.0 / 255.0, green: 237.0 / 255.0, blue: 231.0 / 255.0, alpha: 1.0),
            dark: NSColor(srgbRed: 18.0 / 255.0, green: 23.0 / 255.0, blue: 35.0 / 255.0, alpha: 1.0)
        )

        /// Pure Paper White Card (light) / Elevated Midnight Slate (dark)
        static let cardBackground = dynamic(
            light: NSColor(srgbRed: 255.0 / 255.0, green: 255.0 / 255.0, blue: 255.0 / 255.0, alpha: 1.0),
            dark: NSColor(srgbRed: 23.0 / 255.0, green: 30.0 / 255.0, blue: 46.0 / 255.0, alpha: 1.0)
        )

        /// Recessed Warm Mist (light) / Deep Well (dark)
        static let subtleSurface = dynamic(
            light: NSColor(srgbRed: 242.0 / 255.0, green: 240.0 / 255.0, blue: 235.0 / 255.0, alpha: 1.0),
            dark: NSColor(srgbRed: 17.0 / 255.0, green: 23.0 / 255.0, blue: 36.0 / 255.0, alpha: 1.0)
        )

        static let hairlineBorder = dynamic(
            light: NSColor(srgbRed: 20.0 / 255.0, green: 28.0 / 255.0, blue: 38.0 / 255.0, alpha: 0.08),
            dark: NSColor(srgbRed: 255.0 / 255.0, green: 255.0 / 255.0, blue: 255.0 / 255.0, alpha: 0.08)
        )

        static let nestedBorder = dynamic(
            light: NSColor(srgbRed: 20.0 / 255.0, green: 28.0 / 255.0, blue: 38.0 / 255.0, alpha: 0.065),
            dark: NSColor(srgbRed: 255.0 / 255.0, green: 255.0 / 255.0, blue: 255.0 / 255.0, alpha: 0.065)
        )

        static let hoverSurface = Color.primary.opacity(0.04)
        static let hoverBorder = accent.opacity(0.28)
    }

    enum Elevation {
        static let cardShadowColor = Color(red: 0.07, green: 0.11, blue: 0.18).opacity(0.055)
        static let cardShadowRadius: CGFloat = 9
        static let cardShadowY: CGFloat = 2.5

        static let selectedShadowColor = Color(red: 0.05, green: 0.42, blue: 0.40).opacity(0.11)
        static let selectedShadowRadius: CGFloat = 12
        static let selectedShadowY: CGFloat = 3

        static let toastShadowColor = Color.black.opacity(0.16)
        static let toastShadowRadius: CGFloat = 14
        static let toastShadowY: CGFloat = 5
    }
}
