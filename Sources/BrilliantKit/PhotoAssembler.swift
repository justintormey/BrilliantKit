import Foundation

/// Puts a photo's packets back together and refuses a damaged one.
struct PhotoAssembler {
    private var bytes = Data()

    mutating func start() { bytes = Data() }

    mutating func append(_ chunk: Data) { bytes.append(chunk) }

    /// `expected` is the length the glasses say they sent, when they say.
    mutating func finish(expected: Int?) -> Result<Data, BrilliantError> {
        defer { bytes = Data() }
        if let expected, expected != bytes.count {
            return .failure(.photoFailed("part of the picture was lost"))
        }
        guard bytes.starts(with: [0xFF, 0xD8]), bytes.suffix(2).elementsEqual([0xFF, 0xD9]) else {
            return .failure(.photoFailed("the picture was damaged"))
        }
        return .success(bytes)
    }
}
