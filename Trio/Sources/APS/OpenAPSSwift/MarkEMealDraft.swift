import Foundation

// MARK: - B2 Barcode Normalization & Portion Arithmetic

/// Preserves leading zeros and normalizes equivalent UPC-A (12-digit) and EAN-13 (0-prefixed 13-digit) codes.
enum MarkEBarcode {
    static func normalize(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.allSatisfy(\.isASCII), trimmed.allSatisfy(\.isNumber) else {
            return nil
        }
        switch trimmed.count {
        case 8,
             13,
             14:
            return trimmed
        case 12:
            // Canonicalize UPC-A as leading-zero EAN-13 so equivalent grocery codes resolve identically.
            return "0" + trimmed
        default:
            return nil
        }
    }

    static func areEquivalent(_ lhs: String, _ rhs: String) -> Bool {
        guard let a = normalize(lhs), let b = normalize(rhs) else { return false }
        return a == b
    }
}

enum MarkENutrientBasis: String, Codable, Equatable {
    case perServing
    case perPackage
    case per100g
}

struct MarkENutrients: Codable, Equatable {
    /// `nil` means unknown or missing on the label — never coerced to zero.
    var carbsGrams: Decimal?
    var fatGrams: Decimal?
    var proteinGrams: Decimal?
    /// Declared last so every existing memberwise call still compiles.
    var fiberGrams: Decimal?

    /// Carbs with the fibre taken off, which is what Evan has been working out by hand.
    ///
    /// `nil` when carbs are unknown, and equal to carbs when the label gave no fibre, so a missing
    /// fibre figure can never read as "no fibre" and quietly lower the carbs that get dosed for.
    var netCarbsGrams: Decimal? {
        guard let carbsGrams else { return nil }
        guard let fiberGrams, fiberGrams > 0 else { return carbsGrams }
        return max(0, carbsGrams - fiberGrams)
    }

    func scaled(by multiplier: Decimal) -> MarkENutrients {
        guard multiplier >= 0 else { return self }
        return MarkENutrients(
            carbsGrams: carbsGrams.map { $0 * multiplier },
            fatGrams: fatGrams.map { $0 * multiplier },
            proteinGrams: proteinGrams.map { $0 * multiplier },
            fiberGrams: fiberGrams.map { $0 * multiplier }
        )
    }

    /// Reads typed grams. Blank or invalid text is `nil`, which is not the same as 0 g.
    static func parseGrams(_ raw: String) -> Decimal? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        guard !cleaned.isEmpty, let val = Decimal(string: cleaned, locale: Locale(identifier: "en_US_POSIX")), val >= 0 else {
            return nil
        }
        return val
    }

    func displayRounded(_ value: Decimal?) -> String {
        guard let value else { return "" }
        var source = value
        var rounded = Decimal()
        NSDecimalRound(&rounded, &source, 1, .plain)
        return NSDecimalNumber(decimal: rounded).stringValue
    }
}

enum MarkEPortionChoice: Equatable {
    case half
    case one
    case oneAndHalf
    case two
    case entirePackage
    case custom(Decimal)

    func multiplier(servingsPerContainer: Decimal?) -> Decimal? {
        switch self {
        case .half: return Decimal(string: "0.5")!
        case .one: return 1
        case .oneAndHalf: return Decimal(string: "1.5")!
        case .two: return 2
        case .entirePackage:
            guard let total = servingsPerContainer, total > 0 else { return nil }
            return total
        case let .custom(value):
            return value >= 0 ? value : nil
        }
    }
}

/// Shared editable draft for barcode, label, and photo flows. Always starts at 1 serving on a fresh scan.
struct MarkEMealDraft: Equatable {
    let requestID: UUID
    let sourceLabel: String
    let basis: MarkENutrientBasis
    let servingSizeText: String?
    let servingsPerContainer: Decimal?
    /// Exact original label/estimate values — never overwritten by portion changes.
    let baseNutrients: MarkENutrients
    var selectedMultiplier: Decimal = 1
    var gramsEatenForPer100g: Decimal?
    var editedByUser: Bool = false

    init(
        requestID: UUID = UUID(),
        sourceLabel: String,
        basis: MarkENutrientBasis = .perServing,
        servingSizeText: String? = nil,
        servingsPerContainer: Decimal? = nil,
        baseNutrients: MarkENutrients
    ) {
        self.requestID = requestID
        self.sourceLabel = sourceLabel
        self.basis = basis
        self.servingSizeText = servingSizeText
        self.servingsPerContainer = servingsPerContainer
        self.baseNutrients = baseNutrients
        selectedMultiplier = 1
    }

    mutating func select(_ choice: MarkEPortionChoice) -> Bool {
        guard basis != .per100g, let multiplier = choice.multiplier(servingsPerContainer: servingsPerContainer) else {
            return false
        }
        selectedMultiplier = multiplier
        return true
    }

    /// Computes scaled nutrients in one step from the original label values without rounding drift.
    func computedNutrients() -> MarkENutrients? {
        switch basis {
        case .perPackage,
             .perServing:
            return baseNutrients.scaled(by: selectedMultiplier)
        case .per100g:
            guard let grams = gramsEatenForPer100g, grams >= 0 else { return nil }
            return baseNutrients.scaled(by: grams / Decimal(100))
        }
    }

    /// Enforces B1 parity: when `useFPUconversion` is false, fat/protein stay preview-only and never reach CarbsStorage.
    func storagePayload(useFPUconversion: Bool) -> (carbs: Decimal, fat: Decimal, protein: Decimal, fpuID: String?)? {
        guard let values = computedNutrients() else { return nil }
        let carbs = max(0, values.carbsGrams ?? 0)
        guard useFPUconversion else {
            return carbs > 0 ? (carbs: carbs, fat: 0, protein: 0, fpuID: nil) : nil
        }
        let fat = max(0, values.fatGrams ?? 0)
        let protein = max(0, values.proteinGrams ?? 0)
        guard carbs > 0 || fat > 0 || protein > 0 else { return nil }
        return (carbs: carbs, fat: fat, protein: protein, fpuID: (fat > 0 || protein > 0) ? UUID().uuidString : nil)
    }

    /// Rejects late async responses whose request ID does not match or after Evan manually edited values.
    func acceptsAsyncUpdate(from responseRequestID: UUID) -> Bool {
        !editedByUser && responseRequestID == requestID
    }
}

// MARK: - B3 Verified Local Nutrition Label Store

struct MarkEVerifiedLabel: Codable, Equatable, Identifiable {
    let canonicalBarcode: String
    var productName: String?
    var servingSizeText: String?
    var servingsPerContainer: Decimal?
    var perServing: MarkENutrients
    var updatedAt: Date

    var id: String { canonicalBarcode }
}

/// Persists only verified per-serving label data (never meal portions or photos), excluded from backups.
struct MarkEVerifiedLabelStore: Sendable {
    static let defaultFileName = "mark-e-verified-labels.json"
    static var defaultFileURL: URL {
        URL.applicationSupportDirectory.appendingPathComponent(defaultFileName)
    }

    let fileURL: URL

    func loadAll() throws -> [String: MarkEVerifiedLabel] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [:] }
        let data = try Data(contentsOf: fileURL)
        return try JSONDecoder().decode([String: MarkEVerifiedLabel].self, from: data)
    }

    func lookup(barcode raw: String) throws -> MarkEVerifiedLabel? {
        guard let key = MarkEBarcode.normalize(raw) else { return nil }
        return try loadAll()[key]
    }

    func save(_ label: MarkEVerifiedLabel) throws {
        guard let key = MarkEBarcode.normalize(label.canonicalBarcode) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        var current = (try? loadAll()) ?? [:]
        current[key] = MarkEVerifiedLabel(
            canonicalBarcode: key,
            productName: label.productName,
            servingSizeText: label.servingSizeText,
            servingsPerContainer: label.servingsPerContainer,
            perServing: label.perServing,
            updatedAt: label.updatedAt
        )
        try MarkEProtectedFile.write(JSONEncoder().encode(current), to: fileURL)
    }

    func forget(barcode raw: String) throws {
        guard let key = MarkEBarcode.normalize(raw) else { return }
        var current = try loadAll()
        current.removeValue(forKey: key)
        if current.isEmpty {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.removeItem(at: fileURL)
            }
        } else {
            try MarkEProtectedFile.write(JSONEncoder().encode(current), to: fileURL)
        }
    }

    func isExcludedFromBackup() throws -> Bool {
        var fresh = fileURL
        fresh.removeCachedResourceValue(forKey: .isExcludedFromBackupKey)
        return try fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
    }
}

/// Writes a private file whole or not at all, and keeps it out of backups.
enum MarkEProtectedFile {
    static func write(_ encoded: Data, to fileURL: URL) throws {
        let dir = fileURL.deletingLastPathComponent()
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let tempURL = dir.appendingPathComponent(".\(fileURL.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: tempURL) }
        #if os(iOS)
            try encoded.write(to: tempURL, options: [.atomic, .completeFileProtection])
        #else
            try encoded.write(to: tempURL, options: [.atomic])
        #endif
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableTemp = tempURL
        try mutableTemp.setResourceValues(values)
        if fm.fileExists(atPath: fileURL.path) {
            _ = try fm.replaceItemAt(fileURL, withItemAt: tempURL)
        } else {
            try fm.moveItem(at: tempURL, to: fileURL)
        }
        // replacing a file can drop the flag, so set it again on the final one
        var mutableTarget = fileURL
        try mutableTarget.setResourceValues(values)
    }
}

// MARK: - P2 Single-Clarification Photo Uncertainty Policy

struct MarkEPhotoAlternative: Equatable {
    let label: String
    let nutrients: MarkENutrients
}

enum MarkEPhotoClarifier {
    static let meaningfulSpreadGrams: Decimal = 10

    /// Returns at most one short question when plausible portion options differ meaningfully; otherwise `nil`.
    static func singleQuestion(
        questionText: String,
        alternatives: [MarkEPhotoAlternative]
    ) -> String? {
        guard alternatives.count >= 2 else { return nil }
        let carbsSpread = spread(alternatives.compactMap(\.nutrients.carbsGrams))
        let fatSpread = spread(alternatives.compactMap(\.nutrients.fatGrams))
        let proteinSpread = spread(alternatives.compactMap(\.nutrients.proteinGrams))
        guard max(carbsSpread, max(fatSpread, proteinSpread)) >= meaningfulSpreadGrams else {
            return nil
        }
        return questionText
    }

    private static func spread(_ values: [Decimal]) -> Decimal {
        guard let low = values.min(), let high = values.max() else { return 0 }
        return high - low
    }
}

// MARK: - P2 Meal Photo Estimate Rules

/// One food the model saw in a meal photo.
struct MarkEPhotoFood: Equatable {
    enum Confidence: String, Decodable {
        case high
        case medium
        case low
    }

    let name: String
    /// A plain name to search the USDA database with.
    let databaseName: String
    /// Weight of the food itself, not of any nutrient. `nil` when it could not be judged, never a made-up 100 g.
    var grams: Decimal?
    var per100g: MarkENutrients
    var isFromUSDA = false
    /// `nil` when the model that answered does not rate itself.
    var confidence: Confidence?
    /// What showed the size, such as "fills half of a dinner plate".
    var clues: String?

    var nutrients: MarkENutrients {
        grams.map { per100g.scaled(by: $0 / 100) } ?? MarkENutrients()
    }
}

enum MarkEMealPhoto {
    /// Adds up the foods in a photo, or `nil` when the answer cannot be right.
    ///
    /// A macro unknown for any one food is unknown for the meal, because a partial sum would read as a low total.
    static func total(_ foods: [MarkEPhotoFood]) -> MarkENutrients? {
        guard !foods.isEmpty, foods.allSatisfy(isPossible) else { return nil }
        let total = MarkENutrients(
            carbsGrams: sum(foods.map(\.nutrients.carbsGrams)),
            fatGrams: sum(foods.map(\.nutrients.fatGrams)),
            proteinGrams: sum(foods.map(\.nutrients.proteinGrams)),
            fiberGrams: sum(foods.map(\.nutrients.fiberGrams))
        )
        return total == MarkENutrients() ? nil : total
    }

    static func isPossible(_ food: MarkEPhotoFood) -> Bool {
        let macros = [food.per100g.carbsGrams, food.per100g.fatGrams, food.per100g.proteinGrams].compactMap { $0 }
        // 105% leaves room for rounding, as the barcode lookup does
        return (food.grams ?? 0) >= 0 && macros.allSatisfy { $0 >= 0 } && macros.reduce(0, +) <= 105
            && (food.per100g.fiberGrams ?? 0) >= 0
    }

    /// A model's weight for one food, or `nil` when no single food on a plate weighs that.
    static func plausibleGrams(_ grams: Decimal?) -> Decimal? {
        grams.flatMap { $0 > 0 && $0 <= 3000 ? $0 : nil }
    }

    private static func sum(_ values: [Decimal?]) -> Decimal? {
        let known = values.compactMap { $0 }
        return known.count == values.count ? known.reduce(0, +) : nil
    }
}

// MARK: - B3 Nutrition Facts OCR Text Parser

struct MarkEParsedLabel: Equatable {
    var servingSizeText: String?
    var servingsPerContainer: Decimal?
    var nutrients: MarkENutrients
    var hasMultipleColumns: Bool
    /// Field keys ("carbs", "fat", "protein", "servingSize", "servingsPerContainer") needing user review.
    var uncertainFields: Set<String>
}

/// Parses recognized Nutrition Facts text locally while ignoring subrows and flagging dual-column panels.
enum MarkELabelTextParser {
    static func parse(_ rawText: String) -> MarkEParsedLabel {
        let lines = rawText
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let joinedLower = lines.joined(separator: " ").lowercased()

        let hasDualHeader = (
            joinedLower.contains("per serving") &&
                (joinedLower.contains("per container") || joinedLower.contains("per package") || joinedLower.contains("per 100"))
        )

        var servingSize: String?
        var servingsPerContainer: Decimal?
        var carbs: Decimal?
        var fat: Decimal?
        var protein: Decimal?
        var fiber: Decimal?
        var multipleColumns = hasDualHeader
        var uncertain = Set<String>()

        for line in lines {
            let lower = line.lowercased()

            if servingSize == nil, lower.contains("serving size") {
                if let range = line.range(of: "serving size", options: .caseInsensitive) {
                    let tail = line[range.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: ": \t"))
                    if !tail.isEmpty { servingSize = tail }
                }
            } else if servingsPerContainer == nil,
                      lower.contains("servings per container") || lower.contains("servings per package")
            {
                let nums = extractPlainNumbers(from: line)
                if let first = nums.first, first > 0 { servingsPerContainer = first }
            }

            if lower.contains("total carb"), !lower.contains("fiber"), !lower.contains("sugar") {
                let parsed = extractGramAmounts(from: line)
                if parsed.count > 1 { multipleColumns = true
                    uncertain.insert("carbs") }
                if carbs == nil, let first = parsed.first { carbs = first }
            } else if lower.contains("total fat"), !lower.contains("saturated"), !lower.contains("trans"),
                      !lower.contains("polyunsaturated"), !lower.contains("monounsaturated")
            {
                let parsed = extractGramAmounts(from: line)
                if parsed.count > 1 { multipleColumns = true
                    uncertain.insert("fat") }
                if fat == nil, let first = parsed.first { fat = first }
            } else if lower.contains("dietary fiber") || lower.contains("dietary fibre") ||
                lower.hasPrefix("fiber") || lower.hasPrefix("fibre")
            {
                // Soluble and insoluble are sub-lines of dietary fibre and would double-count.
                let parsed = extractGramAmounts(from: line)
                if parsed.count > 1 { multipleColumns = true
                    uncertain.insert("fiber") }
                if fiber == nil, let first = parsed.first { fiber = first }
            } else if lower.hasPrefix("protein") || lower.contains(" protein ") {
                let parsed = extractGramAmounts(from: line)
                if parsed.count > 1 { multipleColumns = true
                    uncertain.insert("protein") }
                if protein == nil, let first = parsed.first { protein = first }
            }
        }

        if carbs == nil { uncertain.insert("carbs") }
        if fat == nil { uncertain.insert("fat") }
        if protein == nil { uncertain.insert("protein") }
        if servingSize == nil { uncertain.insert("servingSize") }
        if hasDualHeader {
            uncertain.formUnion(["carbs", "fat", "protein"])
        }

        return MarkEParsedLabel(
            servingSizeText: servingSize,
            servingsPerContainer: servingsPerContainer,
            nutrients: MarkENutrients(carbsGrams: carbs, fatGrams: fat, proteinGrams: protein, fiberGrams: fiber),
            hasMultipleColumns: multipleColumns,
            uncertainFields: uncertain
        )
    }

    private static func extractGramAmounts(from line: String) -> [Decimal] {
        guard let regex = try? NSRegularExpression(pattern: #"(\d+(?:[.,]\d+)?)\s*(mg|g)\b"#, options: .caseInsensitive) else {
            return []
        }
        let nsRange = NSRange(line.startIndex..., in: line)
        return regex.matches(in: line, range: nsRange).compactMap { match in
            guard let numRange = Range(match.range(at: 1), in: line),
                  let unitRange = Range(match.range(at: 2), in: line)
            else { return nil }
            let normalized = line[numRange].replacingOccurrences(of: ",", with: ".")
            guard let value = Decimal(string: normalized, locale: Locale(identifier: "en_US_POSIX")), value >= 0 else {
                return nil
            }
            return line[unitRange].lowercased() == "mg" ? value / Decimal(1000) : value
        }
    }

    private static func extractPlainNumbers(from line: String) -> [Decimal] {
        guard let regex = try? NSRegularExpression(pattern: #"(\d+(?:[.,]\d+)?)"#) else { return [] }
        let nsRange = NSRange(line.startIndex..., in: line)
        return regex.matches(in: line, range: nsRange).compactMap { match in
            guard let r = Range(match.range(at: 1), in: line) else { return nil }
            return Decimal(string: line[r].replacingOccurrences(of: ",", with: "."), locale: Locale(identifier: "en_US_POSIX"))
        }
    }
}
