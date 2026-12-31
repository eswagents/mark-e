import Foundation
import Testing

@testable import Trio

@Suite("Food barcode lookup") struct FoodScanTests {
    private func parse(_ product: String) throws -> ScannedFood {
        try FoodLookup.parse(Data(#"{"status":1,"product":\#(product)}"#.utf8))
    }

    @Test("Scales all three macros to the amount eaten") func testScaling() throws {
        let food = try parse("""
        {"product_name":"Cheerios","brands":"Cheerios","serving_quantity":39,"serving_quantity_unit":"g",
        "nutriments":{"carbohydrates_100g":74.3589743589744,"fat_100g":6.41025641025641,"proteins_100g":12.8205128205128}}
        """)
        #expect(food.name == "Cheerios")
        #expect(food.serving == 39)
        #expect(food.macros(for: 39) == .init(carbs: 29, fat: 2.5, protein: 5))
        #expect(food.macros(for: 39).wholeGrams == .init(carbs: 29, fat: 3, protein: 5))
        #expect(food.macros(for: 78) == .init(carbs: 58, fat: 5, protein: 10))
    }

    @Test("Food without any macros is refused, never read as 0 g") func testNoMacros() {
        #expect(throws: FoodLookup.Failure.noNutrition("Pepsi")) {
            try parse(#"{"product_name":"Pepsi","nutriments":{"sodium_unit":"g"}}"#)
        }
        // Open Food Facts sends an empty list, not an empty object, when it knows nothing
        #expect(throws: FoodLookup.Failure.noNutrition("Pepsi")) {
            try parse(#"{"product_name":"Pepsi","nutriments":[]}"#)
        }
    }

    @Test("A single missing macro stays missing, a real zero stays zero") func testPartialMacros() throws {
        let food = try parse(#"{"product_name":"X","nutriments":{"carbohydrates_100g":"10.5","proteins_100g":0}}"#)
        #expect(food.macros(for: 200) == .init(carbs: 21, fat: nil, protein: 0))
        #expect(food.serving == nil)
    }

    @Test("Impossible numbers are refused") func testImpossibleMacros() {
        #expect(throws: FoodLookup.Failure.impossible("X")) {
            try parse(#"{"product_name":"X","nutriments":{"carbohydrates_100g":250,"fat_100g":1,"proteins_100g":1}}"#)
        }
        #expect(throws: FoodLookup.Failure.impossible("X")) {
            try parse(#"{"product_name":"X","nutriments":{"carbohydrates_100g":-1,"fat_100g":1,"proteins_100g":1}}"#)
        }
        #expect(throws: FoodLookup.Failure.impossible("X")) {
            try parse(#"{"product_name":"X","nutriments":{"carbohydrates_100g":60,"fat_100g":40,"proteins_100g":20}}"#)
        }
    }

    @Test("Unknown products are reported as not found") func testUnknownProduct() {
        #expect(throws: FoodLookup.Failure.notFound) {
            try FoodLookup.parse(Data(#"{"status":0,"status_verbose":"product not found"}"#.utf8))
        }
    }

    @Test("Mistyped barcodes are caught by their check digit") func testCheckDigit() {
        #expect(FoodLookup.codes(for: "3017620422003") == ["3017620422003"])
        #expect(FoodLookup.codes(for: "041196910759") == ["041196910759", "0041196910759"])
        #expect(FoodLookup.codes(for: "0041196910759") == ["0041196910759", "041196910759"])
        #expect(FoodLookup.codes(for: "3017620422004").isEmpty)
        #expect(FoodLookup.codes(for: "12").isEmpty)
        #expect(FoodLookup.codes(for: "30176x0422003").isEmpty)
        #expect(FoodLookup.codes(for: "").isEmpty)
    }

    @Test("Short barcodes on cans expand to the full number") func testShortBarcode() {
        #expect(FoodLookup.codes(for: "04963406") == ["049000006346", "0049000006346", "04963406"])
        // an ordinary eight-digit EAN-8 is left alone
        #expect(FoodLookup.codes(for: "96385074") == ["96385074"])
    }

    @Test("Package quantity enables entire-package quick button only when units match") func testPackageQuantity() throws {
        let matching = try parse("""
        {"product_name":"Bar Pack","serving_quantity":40,"serving_quantity_unit":"g","product_quantity":80,"product_quantity_unit":"g",
        "nutriments":{"carbohydrates_100g":50,"fat_100g":15,"proteins_100g":10}}
        """)
        #expect(matching.defaultAmount == 40)
        #expect(matching.wholePackageAmount == 80)
        #expect(matching.macros(for: 80) == .init(carbs: 40, fat: 12, protein: 8))

        let mismatched = try parse("""
        {"product_name":"Drink","serving_quantity":240,"serving_quantity_unit":"ml","product_quantity":1,"product_quantity_unit":"kg",
        "nutriments":{"carbohydrates_100g":10}}
        """)
        #expect(mismatched.defaultAmount == 240)
        #expect(mismatched.wholePackageAmount == nil)
    }

    @Test("Verified local label loads offline ahead of network and resets to one serving") func testLocalLabelPrecedence() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("foodscan-local-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = MarkEVerifiedLabelStore(fileURL: dir.appendingPathComponent("labels.json"))
        try store.save(MarkEVerifiedLabel(
            canonicalBarcode: "041196910759",
            productName: "My Bar",
            servingSizeText: "1 bar",
            servingsPerContainer: 2,
            perServing: MarkENutrients(carbsGrams: 20, fatGrams: 6, proteinGrams: 4),
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000)
        ))

        let found = try await FoodLookup.food(barcode: "0041196910759", labelStore: store)
        #expect(found.source == .localLabel)
        #expect(found.defaultAmount == 1)
        #expect(found.wholePackageAmount == 2)
        #expect(found.macros(for: Decimal(string: "0.5")!) == .init(carbs: 10, fat: 3, protein: 2))
        #expect(found.macros(for: 2) == .init(carbs: 40, fat: 12, protein: 8))
    }
}
