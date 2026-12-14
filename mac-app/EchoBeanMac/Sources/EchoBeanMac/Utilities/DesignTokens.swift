import SwiftUI

enum DesignTokens {
    enum Radius {
        static let card: CGFloat = 12
        static let control: CGFloat = 8
        static let banner: CGFloat = 10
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
        static let controlHeight: CGFloat = 32
        static let hairline: CGFloat = 1
        static let cardPadding: CGFloat = 16
        static let pageMaxWidth: CGFloat = 760
        static let settingsLabelWidth: CGFloat = 110
        static let settingsPickerWidth: CGFloat = 240
    }

    enum Colors {
        /// Primary brand accent (#1D4ED8)
        static let accent = Color(red: 29.0 / 255.0, green: 78.0 / 255.0, blue: 216.0 / 255.0)
        static let teal = Color(red: 0.06, green: 0.58, blue: 0.56)
        static let amber = Color(red: 0.90, green: 0.60, blue: 0.12)

        static let windowBackground = Color(nsColor: .windowBackgroundColor)
        static let cardBackground = Color(nsColor: .controlBackgroundColor)
        static let hairlineBorder = Color.primary.opacity(0.08)
        static let nestedBorder = Color.primary.opacity(0.07)
        static let hoverSurface = Color.primary.opacity(0.045)
        static let hoverBorder = accent.opacity(0.24)
        static let subtleSurface = Color.primary.opacity(0.035)
    }

    enum Elevation {
        static let toastShadowColor = Color.black.opacity(0.14)
        static let toastShadowRadius: CGFloat = 12
        static let toastShadowY: CGFloat = 4
    }
}
