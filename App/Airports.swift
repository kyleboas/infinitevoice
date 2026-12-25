import Foundation

/// Which accent a controller has, from the airport named in the facility ("Heathrow Ground" →
/// British, "Frankfurt Tower" → German). The table, airports.tsv, is made from OurAirports
/// (public domain) by tools/airports.py: airport name words → accent ("" = no voices for that country).
enum Airports {
    private static let table: [String: String] = {
        guard let url = Bundle.main.url(forResource: "airports", withExtension: "tsv"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var t: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let cols = line.split(separator: "\t", omittingEmptySubsequences: false)
            if cols.count == 2 { t[String(cols[0])] = String(cols[1]) }
        }
        return t
    }()

    private static let facilityWords: Set<String> = ["ground", "tower", "approach", "departure", "center", "centre",
        "unicom", "traffic", "clearance", "delivery", "atis", "radio", "control", "airport", "international", "intl"]

    /// A word in some airport's or city's name.
    static func known(_ word: String) -> Bool { words.contains(word) }
    private static let words = Set(table.keys.flatMap { $0.split(separator: " ").map(String.init) })

    /// nil when no airport is recognised (keep the accent you had).
    static func accent(forFacility facility: String) -> String? {
        let words = facility.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" })
            .map(String.init).filter { !facilityWords.contains($0) }
        guard !words.isEmpty else { return nil }
        // The longest run of words that names an airport or city wins.
        for n in stride(from: words.count, through: 1, by: -1) {
            for i in 0...(words.count - n) {
                if let a = table[words[i..<(i + n)].joined(separator: " ")] { return a }
            }
        }
        return nil
    }
}
