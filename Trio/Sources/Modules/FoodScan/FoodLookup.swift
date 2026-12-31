import Foundation

/// A packaged food from a verified local label or Open Food Facts.
struct ScannedFood: Equatable {
    enum Source: Equatable {
        case localLabel
        case openFoodFacts
    }

    /// Fat and protein are nil when the database does not know them, which is not the same as 0 g.
    struct Macros: Equatable {
        var carbs: Decimal
        var fat: Decimal?
        var protein: Decimal?

        /// What goes into the meal, because the meal fields only show whole grams.
        var wholeGrams: Macros { map { $0.rounded(toPlaces: 0) } }

        fileprivate func map(_ change: (Decimal) -> Decimal) -> Macros {
            Macros(carbs: change(carbs), fat: fat.map(change), protein: protein.map(change))
        }
    }

    let name: String
    /// Per 100 g, or per 100 ml for drinks (nil when sourced directly from a per-serving local label).
    let per100: Macros
    /// Per-serving macros when sourced from a verified local label without a gram basis.
    let perServingDirect: Macros?
    let serving: Decimal?
    let servingLabel: String?
    /// Total package quantity in `unit` when known and matching `unit`.
    let packageQuantity: Decimal?
    let servingsPerContainer: Decimal?
    /// "g", "ml", or "serving"
    let unit: String
    let source: Source
    let canonicalBarcode: String?

    init(
        name: String,
        per100: Macros,
        serving: Decimal?,
        unit: String,
        packageQuantity: Decimal? = nil,
        servingsPerContainer: Decimal? = nil,
        servingLabel: String? = nil,
        perServingDirect: Macros? = nil,
        source: Source = .openFoodFacts,
        canonicalBarcode: String? = nil
    ) {
        self.name = name
        self.per100 = per100
        self.perServingDirect = perServingDirect
        self.serving = serving
        self.servingLabel = servingLabel
        self.packageQuantity = packageQuantity
        self.servingsPerContainer = servingsPerContainer
        self.unit = unit
        self.source = source
        self.canonicalBarcode = canonicalBarcode
    }

    var isPerServingMode: Bool { perServingDirect != nil }

    /// Every fresh scan starts at one labeled serving when known.
    var defaultAmount: Decimal {
        if isPerServingMode { return 1 }
        return serving ?? 0
    }

    /// Amount corresponding to the entire package, only when package contents are known.
    var wholePackageAmount: Decimal? {
        if isPerServingMode {
            return servingsPerContainer.flatMap { $0 > 0 ? $0 : nil }
        }
        return packageQuantity.flatMap { $0 > 0 ? $0 : nil }
    }

    /// One decimal, like a label. The database cuts off its per 100 g numbers, so 2.5 g would otherwise come back as 2.4999 g.
    func macros(for amount: Decimal) -> Macros {
        if let perServingDirect {
            return perServingDirect.map { ($0 * amount).rounded(toPlaces: 1) }
        }
        return per100.map { ($0 * amount / 100).rounded(toPlaces: 1) }
    }
}

enum FoodLookup {
    enum Failure: LocalizedError, Equatable {
        case badBarcode
        case notFound
        case noNutrition(String)
        case impossible(String)
        case unreachable

        var errorDescription: String? {
            switch self {
            case .badBarcode:
                return String(localized: "That barcode number isn't valid. Check the digits.")
            case .notFound:
                return String(localized: "This food isn't in the database. Enter it from the label.")
            case let .noNutrition(name):
                return String(localized: "\(name) is in the database, but its carbs are missing. Enter it from the label.")
            case let .impossible(name):
                return String(localized: "The database numbers for \(name) can't be right. Enter it from the label.")
            case .unreachable:
                return String(localized: "Couldn't reach the food database. Check your connection and try again.")
            }
        }
    }

    static func fromLocalLabel(_ label: MarkEVerifiedLabel) -> ScannedFood? {
        guard let carbs = label.perServing.carbsGrams, carbs >= 0 else { return nil }
        return ScannedFood(
            name: label.productName?.isEmpty == false ? label.productName! : String(localized: "Saved food"),
            per100: .init(carbs: carbs, fat: label.perServing.fatGrams, protein: label.perServing.proteinGrams),
            serving: 1,
            unit: "serving",
            packageQuantity: nil,
            servingsPerContainer: label.servingsPerContainer,
            servingLabel: label.servingSizeText,
            perServingDirect: .init(carbs: carbs, fat: label.perServing.fatGrams, protein: label.perServing.proteinGrams),
            source: .localLabel,
            canonicalBarcode: label.canonicalBarcode
        )
    }

    static func food(
        barcode: String,
        labelStore: MarkEVerifiedLabelStore = MarkEVerifiedLabelStore(fileURL: MarkEVerifiedLabelStore.defaultFileURL)
    ) async throws -> ScannedFood {
        let candidates = codes(for: barcode)
        guard !candidates.isEmpty else { throw Failure.badBarcode }

        // Verified local labels win offline and take precedence over crowd-edited records.
        for code in candidates {
            if let local = try? labelStore.lookup(barcode: code),
               let food = fromLocalLabel(local)
            {
                return food
            }
        }

        for code in candidates {
            do {
                let parsed = try await fetch(code)
                return ScannedFood(
                    name: parsed.name,
                    per100: parsed.per100,
                    serving: parsed.serving,
                    unit: parsed.unit,
                    packageQuantity: parsed.packageQuantity,
                    servingsPerContainer: parsed.servingsPerContainer,
                    servingLabel: parsed.servingLabel,
                    perServingDirect: nil,
                    source: .openFoodFacts,
                    canonicalBarcode: MarkEBarcode.normalize(code)
                )
            } catch Failure.notFound {
                continue
            }
        }
        throw Failure.notFound
    }

    private static func fetch(_ code: String) async throws -> ScannedFood {
        let fields =
            "product_name,brands,serving_quantity,serving_quantity_unit,product_quantity,product_quantity_unit,nutriments"
        guard let url = URL(string: "https://world.openfoodfacts.org/api/v2/product/\(code).json?fields=\(fields)") else {
            throw Failure.badBarcode
        }
        var request = URLRequest(url: url, timeoutInterval: 15)
        // replaces the default, which would tell the site which app this is
        request.setValue("BarcodeFoodLookup/1.0", forHTTPHeaderField: "User-Agent")

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode
        else { throw Failure.unreachable }

        if status == 404 { throw Failure.notFound }
        guard status == 200 else { throw Failure.unreachable }
        return try parse(data)
    }

    static func parse(_ data: Data) throws -> ScannedFood {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.unreachable }
        guard let product = root["product"] as? [String: Any] else { throw Failure.notFound }

        let name = [product["product_name"], product["brands"]]
            .compactMap { $0 as? String }
            .first { !$0.isEmpty } ?? String(localized: "This food")

        let nutriments = product["nutriments"] as? [String: Any] ?? [:]
        let fat = number(nutriments["fat_100g"])
        let protein = number(nutriments["proteins_100g"])
        guard let carbs = number(nutriments["carbohydrates_100g"]) else { throw Failure.noNutrition(name) }

        // anyone can edit the database; 105 leaves room for rounding on the label
        let macros = [carbs, fat ?? 0, protein ?? 0]
        guard macros.allSatisfy({ $0 >= 0 }), macros.reduce(0, +) <= 105 else { throw Failure.impossible(name) }

        let unit = product["serving_quantity_unit"] as? String == "ml" ? "ml" : "g"
        let serving = number(product["serving_quantity"]).flatMap { $0 > 0 ? $0 : nil }
        let rawPackageUnit = product["product_quantity_unit"] as? String
        let packageUnitMatches = rawPackageUnit == nil || rawPackageUnit == unit
        let packageQuantity = packageUnitMatches
            ? number(product["product_quantity"]).flatMap { $0 > 0 ? $0 : nil }
            : nil

        return ScannedFood(
            name: name,
            per100: .init(carbs: carbs, fat: fat, protein: protein),
            serving: serving,
            unit: unit,
            packageQuantity: packageQuantity
        )
    }

    /// Open Food Facts sends some numbers as text.
    private static func number(_ value: Any?) -> Decimal? {
        switch value {
        case let value as NSNumber: return value.decimalValue
        case let value as String: return Decimal(string: value, locale: Locale(identifier: "en_US_POSIX"))
        default: return nil
        }
    }

    /// Candidate barcodes to check, best first, preserving leading zeros and retrying UPC-A <-> EAN-13 equivalents.
    static func codes(for barcode: String) -> [String] {
        var result = [String]()
        func add(_ code: String) {
            if hasValidCheckDigit(code), !result.contains(code) {
                result.append(code)
            }
            if code.count == 12, hasValidCheckDigit("0" + code), !result.contains("0" + code) {
                result.append("0" + code)
            } else if code.count == 13, code.hasPrefix("0") {
                let upc = String(code.dropFirst())
                if hasValidCheckDigit(upc), !result.contains(upc) {
                    result.append(upc)
                }
            }
        }
        if let full = expandedUPCE(barcode), hasValidCheckDigit(full) {
            add(full)
            if !result.contains(barcode) { result.append(barcode) }
        } else {
            add(barcode)
        }
        return result
    }

    private static func digits(_ code: String) -> [Int]? {
        let digits = code.compactMap { $0.isASCII ? $0.wholeNumberValue : nil }
        return digits.count == code.count ? digits : nil
    }

    private static func hasValidCheckDigit(_ code: String) -> Bool {
        guard [8, 12, 13, 14].contains(code.count), let digits = digits(code) else { return false }
        let sum = digits.reversed().enumerated().reduce(0) { $0 + $1.element * ($1.offset.isMultiple(of: 2) ? 1 : 3) }
        return sum.isMultiple(of: 10)
    }

    /// Cans and small packs carry UPC-E, a UPC-A with its zeros squeezed out. The sixth digit says where they go.
    private static func expandedUPCE(_ code: String) -> String? {
        guard code.count == 8, let digits = digits(code), digits[0] <= 1 else { return nil }
        let body = digits[1 ... 6].map(String.init)
        let middle: String
        switch digits[6] {
        case 0 ... 2: middle = body[0] + body[1] + body[5] + "0000" + body[2] + body[3] + body[4]
        case 3: middle = body[0] + body[1] + body[2] + "00000" + body[3] + body[4]
        case 4: middle = body[0] + body[1] + body[2] + body[3] + "00000" + body[4]
        default: middle = body[0 ... 4].joined() + "0000" + body[5]
        }
        return "\(digits[0])\(middle)\(digits[7])"
    }
}
