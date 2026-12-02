import Foundation

enum DiagnosticSnapshotFileError: LocalizedError {
    case conflictingID(UUID)

    var errorDescription: String? {
        switch self {
        case .conflictingID(let id):
            return "A different snapshot with ID \(id.uuidString) is already saved."
        }
    }
}

extension DiagnosticSnapshot {
    /// Millisecond timestamps stay compact, and finer read times survive a CLI export and import.
    public static func timestampString(for date: Date) -> String {
        let seconds = date.timeIntervalSinceReferenceDate
        let whole = seconds.rounded(.down)
        let fraction = seconds - whole
        var scale = 1_000
        var digits = 3
        var ticks = Int((fraction * Double(scale)).rounded())
        while digits < 9 && whole + Double(ticks) / Double(scale) != seconds {
            scale *= 10
            digits += 1
            ticks = Int((fraction * Double(scale)).rounded())
        }
        let second = Date(timeIntervalSinceReferenceDate: ticks == scale ? whole + 1 : whole)
        let utc = second.ISO8601Format()
        let subsecond = String(format: "%0*d", digits, ticks % scale)
        return "\(utc.dropLast()).\(subsecond)Z"
    }

    /// Read the on-disk representation or the complete JSON emitted by the native CLI.
    public static func load(from url: URL) throws -> Self {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let field = try decoder.singleValueContainer()
            if let seconds = try? field.decode(Double.self) {
                return Date(timeIntervalSinceReferenceDate: seconds)
            }
            let text = try field.decode(String.self)
            for fractional in [true, false] {
                if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: fractional).parse(text) {
                    return date
                }
            }
            throw DecodingError.dataCorruptedError(in: field, debugDescription: "Invalid snapshot capture date.")
        }
        return try decoder.decode(Self.self, from: Data(contentsOf: url))
    }
}
