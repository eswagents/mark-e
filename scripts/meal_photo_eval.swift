// Scores mark-e's meal photo estimate against meals with known macros, using the app's own prompt and rules.
// Keep the photos and CSV outside this repo. The CSV has a header line, then: photo file name,carbs,fat,protein
//
//   xcrun swiftc -target arm64-apple-macos27.0 -parse-as-library -o "$TMPDIR/meal_eval" \
//     Trio/Sources/APS/OpenAPSSwift/MarkEMealDraft.swift Trio/Sources/APS/OpenAPSSwift/MarkEMealPhotoSources.swift \
//     Trio/Sources/Modules/FoodScan/MealPhotoEstimator.swift scripts/meal_photo_eval.swift
//   "$TMPDIR/meal_eval" ~/meal-photo-test/meals.csv
//
// Set GEMINI_API_KEY to score Gemini, or leave it out to score the phone model. USDA_API_KEY is optional.
// For the version before Gemini, build this script from commit b2009af1a and use the same photos.
import Foundation

/// The bar Evan approved on 2026-12-31. Do not loosen it after seeing results.
enum Bar {
    static let meals = 10
    static let carbsNeeded = 8
    static let fatProteinNeeded = 7
    static let mostCarbsOver: Decimal = 20

    /// A blank estimate is a miss.
    static func isClose(_ estimate: Decimal?, _ known: Decimal, percent: Decimal) -> Bool {
        guard let estimate else { return false }
        return abs(estimate - known) <= max(10, known * percent / 100)
    }

    static func selfCheck() {
        precondition(isClose(60, 50, percent: 20) && !isClose(61, 50, percent: 20))
        precondition(isClose(120, 100, percent: 20) && !isClose(79, 100, percent: 20))
        precondition(!isClose(nil, 0, percent: 20))
    }
}

@available(macOS 27.0, *) @main enum MealPhotoEval {
    static func main() async throws {
        Bar.selfCheck()
        guard CommandLine.arguments.count == 2 else { fatalError("Usage: meal_eval meals.csv") }
        let csv = URL(fileURLWithPath: CommandLine.arguments[1])
        let rows = try String(contentsOf: csv, encoding: .utf8).split(whereSeparator: \.isNewline).dropFirst()

        let environment = ProcessInfo.processInfo.environment
        let keys = MealPhotoKeys(gemini: environment["GEMINI_API_KEY"] ?? "", usda: environment["USDA_API_KEY"] ?? "")
        print(keys.gemini.isEmpty ? "Scoring the phone model" : "Scoring \(MarkEGemini.model)")

        var fellBack = 0
        var carbsClose = 0, fatClose = 0, proteinClose = 0, worstOver: Decimal = 0
        for row in rows {
            let cells = row.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard cells.count == 4, let carbs = MarkENutrients.parseGrams(cells[1]),
                  let fat = MarkENutrients.parseGrams(cells[2]), let protein = MarkENutrients.parseGrams(cells[3])
            else { fatalError("Bad row: \(row)") }
            let photo = csv.deletingLastPathComponent().appendingPathComponent(cells[0])
            guard let image = MealPhotoEstimator.image(from: try Data(contentsOf: photo)) else {
                fatalError("Can't open \(cells[0])")
            }

            let start = Date()
            var got = MarkENutrients()
            var note = ""
            do {
                let estimate = try await MealPhotoEstimator.estimate(image, note: "", keys: keys)
                if !keys.gemini.isEmpty, !estimate.usedGemini { fellBack += 1 }
                got = MarkEMealPhoto.total(estimate.foods) ?? MarkENutrients()
                note = estimate.foods.map {
                    "\($0.name) \($0.grams.map { "\($0) g" } ?? "no weight") \($0.isFromUSDA ? "USDA" : "AI")"
                }.joined(separator: "; ")
                if let question = estimate.question?.text ?? estimate.hint { note += " | asks: \(question)" }
                if let notice = estimate.notice { note += " | \(notice)" }
            } catch {
                note = error.localizedDescription
                if !keys.gemini.isEmpty, !(error is MealPhotoEstimator.Failure) { fellBack += 1 }
            }

            if Bar.isClose(got.carbsGrams, carbs, percent: 20) { carbsClose += 1 }
            if Bar.isClose(got.fatGrams, fat, percent: 30) { fatClose += 1 }
            if Bar.isClose(got.proteinGrams, protein, percent: 30) { proteinClose += 1 }
            worstOver = max(worstOver, (got.carbsGrams ?? 0) - carbs)

            func pair(_ estimate: Decimal?, _ known: Decimal) -> String { "\(estimate.map { "\($0)" } ?? "blank")/\(known)" }
            print(
                cells[0], "carbs", pair(got.carbsGrams, carbs), "fat", pair(got.fatGrams, fat),
                "protein", pair(got.proteinGrams, protein), String(format: "%.1fs", Date().timeIntervalSince(start)), "|", note
            )
        }

        print(
            "\nestimate/known. Close: carbs \(carbsClose), fat \(fatClose), protein \(proteinClose) of \(rows.count).",
            "Most carbs over: \(worstOver) g."
        )
        guard rows.count == Bar.meals else { return print("NOT SCORED: the test needs exactly \(Bar.meals) meals.") }
        guard fellBack == 0 else { return print("NOT SCORED: Gemini didn't answer for \(fellBack) meals. Run it again later.") }
        let passed = carbsClose >= Bar.carbsNeeded && worstOver <= Bar.mostCarbsOver
            && fatClose >= Bar.fatProteinNeeded && proteinClose >= Bar.fatProteinNeeded
        print(passed ? "PASS" : "FAIL")
    }
}
