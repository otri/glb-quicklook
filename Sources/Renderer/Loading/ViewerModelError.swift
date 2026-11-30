import Foundation

enum ViewerModelError: LocalizedError {
    case insufficientMemory, insufficientGraphicsMemory
    case invalidModel(LocalizedStringResource)

    var errorDescription: String? {
        switch self {
        case .insufficientMemory: return String(localized: "There isn’t enough available memory to load this model.")
        case .insufficientGraphicsMemory: return String(localized: "There isn’t enough available graphics memory to load this model.")
        case .invalidModel(let reason):
            return String(localized: "Unable to preview this model: \(String(localized: reason)).")
        }
    }
}
