import Foundation

public enum TriptychJSON {
    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            if let date = parseISO8601(string) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO-8601 date: \(string)"
            )
        }
        return decoder
    }

    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(formatISO8601(date))
        }
        return encoder
    }

    public static func parseISO8601(_ string: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFractional.date(from: string) {
            return d
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        if let d = standard.date(from: string) {
            return d
        }
        // Python sometimes emits 6-digit microseconds with +00:00 which older formatters occasionally choke on;
        // normalize to 3 fractional digits if needed.
        if let dotIdx = string.firstIndex(of: "."),
           let tzIdx = string[dotIdx...].firstIndex(where: { $0 == "Z" || $0 == "+" || $0 == "-" }) {
            let frac = string[string.index(after: dotIdx)..<tzIdx]
            let trimmedFrac = String(frac.prefix(3)).padding(toLength: 3, withPad: "0", startingAt: 0)
            let normalized = "\(string[..<dotIdx]).\(trimmedFrac)\(string[tzIdx...])"
            if let d = withFractional.date(from: normalized) {
                return d
            }
        }
        return nil
    }

    public static func formatISO8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }
}
