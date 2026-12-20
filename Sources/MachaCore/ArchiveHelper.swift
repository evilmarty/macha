import Foundation

enum ArchiveHelper {
    enum Error: LocalizedError {
        case requestTooLarge
        case unsupportedImage
        case validationOutputTooLarge

        var errorDescription: String? {
            switch self {
            case .requestTooLarge: "The backup archive request is too large."
            case .unsupportedImage: "This Home Assistant image is not supported for Supervisor backups."
            case .validationOutputTooLarge: "The backup validation output is too large."
            }
        }
    }
}
