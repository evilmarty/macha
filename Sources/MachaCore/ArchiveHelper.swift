import Foundation

enum ArchiveHelper {
    static let supportedImageDigest = "sha256:4003b64579a9a0a585f141ae49a4213d92fa808af47813c8ea7f40bffeba824f"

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
