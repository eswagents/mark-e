import Foundation
import Testing
@testable import Trio

@Suite("B2/B3/P2 meal draft, barcode, label store, and clarifier") struct MarkEMealDraftTests {
    private func isExcludedFromBackup(_ store: MarkEVerifiedLabelStore) throws -> Bool {
        #if os(iOS)
            return try store.isExcludedFromBackup()
        #else
            if try store.isExcludedFromBackup() { return true }
            return getxattr(store.fileURL.path, "com.apple.metadata:com_apple_backup_excludeItem", nil, 0, 0, 0) > 0
        #endif
    }

    @Test func barcodeNormalizationPreservesLeadingZerosAndMatchesUPCToEAN() {
        #expect(MarkEBarcode.normalize("012345678905") == "0012345678905")
        #expect(MarkEBarcode.areEquivalent("012345678905", "0012345678905"))
        #expect(MarkEBarcode.normalize("12345670") == "12345670")
        #expect(MarkEBarcode.normalize("") == nil)
        #expect(MarkEBarcode.normalize("01234-56789") == nil)
        #expect(MarkEBarcode.normalize("12345") == nil)
    }

    @Test func twoServingExampleScalesOnceAndResetsToOneServing() throws {
        var draft = MarkEMealDraft(
            sourceLabel: "Package",
            basis: .perServing,
            servingSizeText: "1 bar (40 g)",
            servingsPerContainer: 2,
            baseNutrients: MarkENutrients(carbsGrams: 20, fatGrams: 6, proteinGrams: 4)
        )
        // Always starts at 1 serving.
        #expect(draft.computedNutrients() == MarkENutrients(carbsGrams: 20, fatGrams: 6, proteinGrams: 4))
        let halfOK = draft.select(.half)
        #expect(halfOK)
        #expect(draft.computedNutrients() == MarkENutrients(carbsGrams: 10, fatGrams: 3, proteinGrams: 2))
        let wholeOK = draft.select(.entirePackage)
        #expect(wholeOK)
        #expect(draft.computedNutrients() == MarkENutrients(carbsGrams: 40, fatGrams: 12, proteinGrams: 8))

        // Repeat scan always resets to 1 serving.
        let repeatScan = MarkEMealDraft(
            sourceLabel: "Package",
            basis: .perServing,
            servingSizeText: "1 bar (40 g)",
            servingsPerContainer: 2,
            baseNutrients: MarkENutrients(carbsGrams: 20, fatGrams: 6, proteinGrams: 4)
        )
        #expect(repeatScan.selectedMultiplier == 1)
        #expect(repeatScan.computedNutrients() == MarkENutrients(carbsGrams: 20, fatGrams: 6, proteinGrams: 4))

        // Unknown servings per container disables entirePackage cleanly.
        var partial = MarkEMealDraft(
            sourceLabel: "Partial",
            basis: .perServing,
            servingSizeText: "1 cup",
            servingsPerContainer: nil,
            baseNutrients: MarkENutrients(carbsGrams: 18, fatGrams: nil, proteinGrams: 5)
        )
        let partialWholeOK = partial.select(.entirePackage)
        #expect(!partialWholeOK)
        #expect(partial.computedNutrients()?.fatGrams == nil)

        // Per-100g requires explicit grams eaten.
        var per100 = MarkEMealDraft(
            sourceLabel: "DB",
            basis: .per100g,
            baseNutrients: MarkENutrients(carbsGrams: 50, fatGrams: 10, proteinGrams: 8)
        )
        #expect(per100.computedNutrients() == nil)
        per100.gramsEatenForPer100g = 40
        #expect(per100.computedNutrients() == MarkENutrients(carbsGrams: 20, fatGrams: 4, proteinGrams: Decimal(string: "3.2")))
    }

    @Test func conversionOffPayloadAndAsyncRequestGuard() throws {
        var draft = MarkEMealDraft(
            sourceLabel: "Scan",
            baseNutrients: MarkENutrients(carbsGrams: 25, fatGrams: 14, proteinGrams: 9)
        )
        let off = try #require(draft.storagePayload(useFPUconversion: false))
        #expect(off.carbs == 25 && off.fat == 0 && off.protein == 0 && off.fpuID == nil)

        let on = try #require(draft.storagePayload(useFPUconversion: true))
        #expect(on.carbs == 25 && on.fat == 14 && on.protein == 9 && on.fpuID != nil)

        // Zero carbs + fat/protein saves nothing when conversion is off.
        let fatOnly = MarkEMealDraft(
            sourceLabel: "Cheese",
            baseNutrients: MarkENutrients(carbsGrams: 0, fatGrams: 12, proteinGrams: 10)
        )
        #expect(fatOnly.storagePayload(useFPUconversion: false) == nil)
        #expect(fatOnly.storagePayload(useFPUconversion: true) != nil)

        // Stale async response or post-edit response is rejected.
        let req = draft.requestID
        #expect(draft.acceptsAsyncUpdate(from: req))
        #expect(!draft.acceptsAsyncUpdate(from: UUID()))
        draft.editedByUser = true
        #expect(!draft.acceptsAsyncUpdate(from: req))
    }

    @Test func verifiedLabelStoreSurvivesOfflineRestartAndBackupExclusion() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("marke-labels-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("mark-e-verified-labels.json")
        let store = MarkEVerifiedLabelStore(fileURL: url)
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let label = MarkEVerifiedLabel(
            canonicalBarcode: "012345678905",
            productName: "Granola bar",
            servingSizeText: "1 bar",
            servingsPerContainer: 2,
            perServing: MarkENutrients(carbsGrams: 20, fatGrams: 6, proteinGrams: 4),
            updatedAt: now
        )
        try store.save(label)
        #expect(try isExcludedFromBackup(store))

        // Offline restart lookup via equivalent EAN-13 returns saved per-serving label.
        let relaunched = MarkEVerifiedLabelStore(fileURL: url)
        let found = try #require(try relaunched.lookup(barcode: "0012345678905"))
        #expect(found.perServing == label.perServing)
        #expect(found.servingsPerContainer == 2)

        // Replacing with new package values updates cleanly.
        var updated = label
        updated.perServing = MarkENutrients(carbsGrams: 22, fatGrams: 5, proteinGrams: 5)
        updated.updatedAt = now.addingTimeInterval(3600)
        try relaunched.save(updated)
        #expect(try relaunched.lookup(barcode: "012345678905")?.perServing.carbsGrams == 22)
        #expect(try isExcludedFromBackup(relaunched))

        // Forgetting removes the file when empty.
        try relaunched.forget(barcode: "0012345678905")
        #expect(try relaunched.lookup(barcode: "012345678905") == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func photoClarifierAsksAtMostOnceOnlyForMaterialSpread() {
        let small = [
            MarkEPhotoAlternative(label: "small", nutrients: MarkENutrients(carbsGrams: 28, fatGrams: 8, proteinGrams: 12)),
            MarkEPhotoAlternative(label: "regular", nutrients: MarkENutrients(carbsGrams: 32, fatGrams: 9, proteinGrams: 13))
        ]
        #expect(MarkEPhotoClarifier.singleQuestion(questionText: "How many slices?", alternatives: small) == nil)

        let large = [
            MarkEPhotoAlternative(label: "1 slice", nutrients: MarkENutrients(carbsGrams: 26, fatGrams: 9, proteinGrams: 11)),
            MarkEPhotoAlternative(label: "2 slices", nutrients: MarkENutrients(carbsGrams: 52, fatGrams: 18, proteinGrams: 22))
        ]
        #expect(MarkEPhotoClarifier.singleQuestion(questionText: "How many slices?", alternatives: large) == "How many slices?")
    }

    @Test func labelTextParserExtractsMacrosIgnoresSubrowsHandlesUnitsAndFlagsDualColumns() {
        let singleColumn = """
        Nutrition Facts
        About 2 servings per container
        Serving size: 1 bar (40g)
        Total Fat 6,5 g
          Saturated Fat 2g
          Trans Fat 0g
        Total Carbohydrate 20g
          Dietary Fiber 3g
          Total Sugars 8g
          Includes 5g Added Sugars
        Protein 4000 mg
        """
        let parsed = MarkELabelTextParser.parse(singleColumn)
        #expect(!parsed.hasMultipleColumns)
        #expect(parsed.servingSizeText == "1 bar (40g)")
        #expect(parsed.servingsPerContainer == 2)
        #expect(parsed.nutrients == MarkENutrients(
            carbsGrams: 20,
            fatGrams: Decimal(string: "6.5"),
            proteinGrams: 4,
            fiberGrams: 3
        ))
        // Evan takes the full fibre off by hand, so the draft works it out for him.
        #expect(parsed.nutrients.netCarbsGrams == 17)
        #expect(parsed.uncertainFields.isEmpty)

        let dualColumn = """
        Nutrition Facts
        Per Serving    Per Container
        Total Fat 6g   12g
        Total Carbohydrate 20g 40g
        Protein 4g     8g
        """
        let dual = MarkELabelTextParser.parse(dualColumn)
        #expect(dual.hasMultipleColumns)
        #expect(dual.uncertainFields.contains("carbs"))
        #expect(dual.uncertainFields.contains("fat"))
        #expect(dual.uncertainFields.contains("protein"))
        // Always takes the first (per-serving) column as starting suggestion, flagged uncertain.
        #expect(dual.nutrients.carbsGrams == 20)
    }
}

@Suite("Fibre and net carbs") struct MarkEFiberTests {
    @Test("Net carbs take the fibre off, and a missing fibre figure never reads as none") func netCarbs() {
        #expect(MarkENutrients(carbsGrams: 30, fiberGrams: 8).netCarbsGrams == 22)
        // No fibre on the label is unknown, not zero, so the carbs stand unchanged.
        #expect(MarkENutrients(carbsGrams: 30).netCarbsGrams == 30)
        #expect(MarkENutrients(carbsGrams: 30, fiberGrams: 0).netCarbsGrams == 30)
        // Unknown carbs stay unknown rather than becoming a number.
        #expect(MarkENutrients(fiberGrams: 8).netCarbsGrams == nil)
        #expect(MarkENutrients().netCarbsGrams == nil)
        // A label claiming more fibre than carbs must not produce a negative dose.
        #expect(MarkENutrients(carbsGrams: 5, fiberGrams: 9).netCarbsGrams == 0)
    }

    @Test("Scaling a portion scales the fibre with everything else") func fiberScales() {
        let doubled = MarkENutrients(carbsGrams: 20, fatGrams: 6, proteinGrams: 4, fiberGrams: 3)
            .scaled(by: 2)
        #expect(doubled == MarkENutrients(carbsGrams: 40, fatGrams: 12, proteinGrams: 8, fiberGrams: 6))
        #expect(doubled.netCarbsGrams == 34)
        // An unknown fibre stays unknown through scaling.
        #expect(MarkENutrients(carbsGrams: 20).scaled(by: 2).fiberGrams == nil)
    }

    @Test("The label reader takes fibre from its own line, not from the carb or sub-fibre rows") func parsesDietaryFiber() {
        let label = """
        Serving Size 1 cup
        Total Carbohydrate 41g
          Dietary Fiber 10g
            Soluble Fiber 4g
            Insoluble Fiber 6g
          Total Sugars 12g
        Protein 5g
        """
        let parsed = MarkELabelTextParser.parse(label)
        #expect(parsed.nutrients.carbsGrams == 41)
        // Soluble and insoluble are sub-rows of the 10 g and must not be added on top.
        #expect(parsed.nutrients.fiberGrams == 10)
        #expect(parsed.nutrients.netCarbsGrams == 31)
    }

    @Test("A label with no fibre row leaves fibre unknown") func noFiberRow() {
        let parsed = MarkELabelTextParser.parse("""
        Total Carbohydrate 25g
        Protein 3g
        """)
        #expect(parsed.nutrients.carbsGrams == 25)
        #expect(parsed.nutrients.fiberGrams == nil)
        #expect(parsed.nutrients.netCarbsGrams == 25)
    }
}

@Suite("Meal photo estimate rules") struct MarkEMealPhotoTests {
    private func food(_ grams: Decimal, _ carbs: Decimal?, _ fat: Decimal?, _ protein: Decimal?) -> MarkEPhotoFood {
        MarkEPhotoFood(
            name: "food",
            grams: grams,
            nutrients: MarkENutrients(carbsGrams: carbs, fatGrams: fat, proteinGrams: protein)
        )
    }

    @Test("All three macros add up across the foods on the plate") func totals() {
        let total = MarkEMealPhoto.total([food(200, 60, 20, 24), food(100, 5, 0, 1)])
        #expect(total == MarkENutrients(carbsGrams: 65, fatGrams: 20, proteinGrams: 25))
    }

    @Test("One food with an unknown macro leaves that total blank, never too low") func unknownStaysBlank() {
        let total = MarkEMealPhoto.total([food(200, 60, 20, 24), food(100, 5, nil, 1)])
        #expect(total == MarkENutrients(carbsGrams: 65, fatGrams: nil, proteinGrams: 25))
    }

    @Test("A real zero stays zero") func realZero() {
        #expect(MarkEMealPhoto.total([food(100, 0, 0, 0)]) == MarkENutrients(carbsGrams: 0, fatGrams: 0, proteinGrams: 0))
    }

    @Test("Impossible or empty answers are refused") func refused() {
        #expect(MarkEMealPhoto.total([]) == nil)
        #expect(MarkEMealPhoto.total([food(200, -1, 20, 24)]) == nil)
        #expect(MarkEMealPhoto.total([food(0, 0, 0, 0)]) == nil)
        // More macros than food, even when another food on the plate is fine.
        #expect(MarkEMealPhoto.total([food(200, 60, 20, 24), food(50, 40, 20, 5)]) == nil)
        // Every macro unknown is no estimate at all.
        #expect(MarkEMealPhoto.total([food(200, nil, nil, nil)]) == nil)
    }

    @Test("Typed grams keep blank and zero apart") func typedGrams() {
        #expect(MarkENutrients.parseGrams("") == nil)
        #expect(MarkENutrients.parseGrams("0") == 0)
        #expect(MarkENutrients.parseGrams("12,5") == Decimal(string: "12.5"))
        #expect(MarkENutrients.parseGrams("-3") == nil)
    }
}

@Suite("Opening the scanner from Home") struct FoodScanShortcutTests {
    @Test("A request is honoured straight away and then forgotten") func freshRequest() {
        let now = Date()
        #expect(FoodScanShortcut.isFresh(requestedAt: now.timeIntervalSince1970, now: now))
        #expect(FoodScanShortcut.isFresh(requestedAt: now.timeIntervalSince1970, now: now + 9))
        // A tap that was cancelled must not open the camera minutes later.
        #expect(!FoodScanShortcut.isFresh(requestedAt: now.timeIntervalSince1970, now: now + 11))
        #expect(!FoodScanShortcut.isFresh(requestedAt: now.timeIntervalSince1970, now: now + 3600))
    }

    @Test("No request at all never opens the scanner") func noRequest() {
        let now = Date()
        #expect(!FoodScanShortcut.isFresh(requestedAt: 0, now: now))
        // A clock that has moved backwards must not count as a pending request either.
        #expect(!FoodScanShortcut.isFresh(requestedAt: -1, now: now))
    }
}
