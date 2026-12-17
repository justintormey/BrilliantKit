import Foundation

/// Puts a photo's packets back together and refuses a damaged one.
struct PhotoAssembler {
    private var bytes = Data()

    mutating func start() { bytes = Data() }

    mutating func append(_ chunk: Data) { bytes.append(chunk) }

    /// The JPEG, or `photoFailed` when it does not start and end like one.
    mutating func finish() -> Result<Data, BrilliantError> {
        defer { bytes = Data() }
        guard bytes.starts(with: [0xFF, 0xD8]), bytes.suffix(2).elementsEqual([0xFF, 0xD9]) else {
            return .failure(.photoFailed("the picture was damaged"))
        }
        return .success(bytes)
    }
}
