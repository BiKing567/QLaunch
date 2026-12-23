import CoreGraphics
import Foundation

/// User-selectable size for app labels on the Launchpad grid.
public enum AppLabelSize: String, CaseIterable, Identifiable, Sendable {
    case small
    case medium
    case large

    public static let defaultsKey = "launchpadAppLabelSize"
    public static let defaultSize: Self = .medium

    public var id: String { rawValue }

    public var pointSize: CGFloat {
        switch self {
        case .small: 12
        case .medium: 14
        case .large: 16
        }
    }

    public var maxWidthPoints: CGFloat {
        switch self {
        case .small: 144
        case .medium: 152
        case .large: 168
        }
    }
}

/// User-selectable dimensions and typography for the Launchpad search field.
public enum LaunchpadSearchFieldSize: String, CaseIterable, Identifiable, Sendable {
    case compact
    case standard
    case large

    public static let defaultsKey = "launchpadSearchFieldSize"
    public static let defaultSize: Self = .standard

    public var id: String { rawValue }

    public var dimensions: CGSize {
        switch self {
        case .compact: CGSize(width: 280, height: 34)
        case .standard: CGSize(width: 320, height: 38)
        case .large: CGSize(width: 420, height: 48)
        }
    }

    public var cornerRadius: CGFloat {
        dimensions.height * 0.5
    }

    public var fontSize: CGFloat {
        switch self {
        case .compact: 14
        case .standard: 16
        case .large: 18
        }
    }
}
