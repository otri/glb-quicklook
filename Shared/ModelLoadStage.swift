import Foundation

enum ModelLoadStage: Sendable {
    case preflight, parsing, conversion, sanitization, framing, finished
    case convertedNodes(Int, total: Int)

    var label: String {
        switch self {
        case .preflight: String(localized: "Checking model…")
        case .parsing: String(localized: "Reading model…")
        case .conversion: String(localized: "Building scene…")
        case .convertedNodes(let count, let total): String(localized: "Building scene… (\(count) of \(total) nodes)")
        case .sanitization, .framing, .finished: String(localized: "Preparing preview…")
        }
    }
}
