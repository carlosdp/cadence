import SwiftUI
import UIKit

enum CadenceTheme {
    static let pageBackground = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.075, green: 0.074, blue: 0.070, alpha: 1.0)
            : UIColor(red: 0.980, green: 0.976, blue: 0.961, alpha: 1.0)
    })

    static let sidebarBackground = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.102, green: 0.100, blue: 0.095, alpha: 1.0)
            : UIColor(red: 0.953, green: 0.946, blue: 0.925, alpha: 1.0)
    })

    static let elevatedSurface = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.135, green: 0.132, blue: 0.125, alpha: 1.0)
            : UIColor(red: 1.0, green: 0.998, blue: 0.992, alpha: 1.0)
    })

    static let blockHoverSurface = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.16, green: 0.155, blue: 0.148, alpha: 0.65)
            : UIColor(red: 0.935, green: 0.925, blue: 0.900, alpha: 0.55)
    })

    static let hairline = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.09)
            : UIColor(white: 0.0, alpha: 0.08)
    })

    static let inkPrimary = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.955, green: 0.945, blue: 0.920, alpha: 1.0)
            : UIColor(red: 0.115, green: 0.110, blue: 0.102, alpha: 1.0)
    })

    static let inkSecondary = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.65, green: 0.63, blue: 0.59, alpha: 1.0)
            : UIColor(red: 0.43, green: 0.41, blue: 0.38, alpha: 1.0)
    })

    static let inkTertiary = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.44, green: 0.42, blue: 0.39, alpha: 1.0)
            : UIColor(red: 0.65, green: 0.62, blue: 0.58, alpha: 1.0)
    })

    static let accent = Color(red: 0.824, green: 0.353, blue: 0.278)
    static let recordingGlow = Color(red: 0.89, green: 0.27, blue: 0.23)

    static let annotationAccent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.88, green: 0.62, blue: 0.30, alpha: 1.0)
            : UIColor(red: 0.72, green: 0.45, blue: 0.14, alpha: 1.0)
    })

    static let annotationBackground = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.165, green: 0.145, blue: 0.118, alpha: 1.0)
            : UIColor(red: 0.968, green: 0.946, blue: 0.905, alpha: 1.0)
    })

    static let annotationBorder = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.88, green: 0.62, blue: 0.30, alpha: 0.28)
            : UIColor(red: 0.72, green: 0.45, blue: 0.14, alpha: 0.22)
    })

    static func pageBodyFont(isExpandedDuo: Bool) -> Font {
        .system(size: isExpandedDuo ? 20 : 18.5, weight: .regular, design: .serif)
    }

    static func pageAnnotationFont(isExpandedDuo: Bool) -> Font {
        .system(size: isExpandedDuo ? 16.5 : 15.5, weight: .regular, design: .default)
    }

    static func modalBodyFont(isExpandedDuo: Bool) -> Font {
        .system(size: isExpandedDuo ? 26 : 22.5, weight: .regular, design: .serif)
    }

    static func modalAnnotationFont(isExpandedDuo: Bool) -> Font {
        .system(size: isExpandedDuo ? 20 : 18.5, weight: .regular, design: .default)
    }
}

@MainActor
enum Haptics {
    static func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.prepare()
        generator.impactOccurred()
    }

    static func selection() {
        let generator = UISelectionFeedbackGenerator()
        generator.prepare()
        generator.selectionChanged()
    }

    static func notification(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        let generator = UINotificationFeedbackGenerator()
        generator.prepare()
        generator.notificationOccurred(type)
    }
}
