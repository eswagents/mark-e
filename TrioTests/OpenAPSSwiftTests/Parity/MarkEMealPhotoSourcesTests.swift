import Foundation
import Testing
@testable import Trio

@Suite("Meal photo answers from Gemini") struct MarkEGeminiTests {
    private func reply(_ answer: String, finish: String = "STOP") throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "candidates": [["finishReason": finish, "content": ["parts": [["text": answer]]]]]
        ])
    }

    private func answer(grams: String = "250", low: String = "180", high: String = "320", question: String = "null") -> String {
        """
        {"shows_food":true,"foods":[{"name":"Spaghetti","usda_name":"spaghetti cooked","visual_clues":"Half the plate",
        "grams":\(grams),"lowest_grams":\(low),"highest_grams":\(high),"confidence":"medium",
        "carbs_per_100_grams":30,"fiber_per_100_grams":2,"fat_per_100_grams":1,"protein_per_100_grams":6}],"question":\(question)}
        """
    }

    private let asked = """
    {"text":"How much pasta?","food_name":"Spaghetti","choices":[{"label":"1 cup","grams":140},{"label":"2 cups","grams":280}]}
    """

    @Test("The request is valid JSON, carries the photo and keeps quotes in a note safe") func request() throws {
        let body = try MarkEGemini.body(jpeg: Data([1, 2, 3]), note: #"my "big" bowl"#)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let contents = try #require(json["contents"] as? [[String: Any]])
        let parts = try #require(contents.first?["parts"] as? [[String: Any]])
        #expect((parts[0]["text"] as? String)?.contains(#"my "big" bowl"#) == true)
        #expect((parts[1]["inline_data"] as? [String: String])?["data"] == "AQID")
        let config = try #require(json["generationConfig"] as? [String: Any])
        #expect(config["responseJsonSchema"] is [String: Any])
    }

    @Test("Portion times nutrition per 100 g gives the meal") func worksOut() throws {
        let result = try MarkEGemini.parse(reply(answer()))
        #expect(
            MarkEMealPhoto.total(result.foods)
                == MarkENutrients(carbsGrams: 75, fatGrams: Decimal(string: "2.5"), proteinGrams: 15, fiberGrams: 5)
        )
        #expect(result.foods[0].confidence == .medium)
        #expect(result.question == nil)
    }

    @Test("A weight Gemini can't judge stays blank") func blankWeight() throws {
        let result = try MarkEGemini.parse(reply(answer(grams: "null")))
        #expect(result.foods[0].grams == nil)
        #expect(MarkEMealPhoto.total(result.foods) == nil)
    }

    @Test("It asks only when the size could change the meal by 10 g or more") func question() throws {
        let wide = try MarkEGemini.parse(reply(answer(question: asked)))
        #expect(wide.question?.choices.map(\.grams) == [140, 280])
        #expect(wide.question?.foodIndex == 0)
        let narrow = try MarkEGemini.parse(reply(answer(low: "245", high: "255", question: asked)))
        #expect(narrow.question == nil)
        // With no weight at all there is no range, so the choices themselves decide.
        let unknown = try MarkEGemini.parse(reply(answer(grams: "null", low: "null", high: "null", question: asked)))
        #expect(unknown.question != nil)
    }

    @Test("A cut-off or empty answer is refused, never read as a small meal") func refused() throws {
        #expect(throws: MarkEGemini.Failure.self) { try MarkEGemini.parse(reply(answer(), finish: "MAX_TOKENS")) }
        #expect(throws: MarkEGemini.Failure.self) { try MarkEGemini.parse(reply("")) }
        #expect(throws: MarkEGemini.Failure.self) { try MarkEGemini.parse(Data("{}".utf8)) }
    }
}

@Suite("Matching a food to USDA") struct MarkEUSDATests {
    private func results(_ foods: [(String, Double?, Double, Double, Double)]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["foods": foods.map { name, carbs, fat, protein, fiber in
            [
                "description": name,
                "foodNutrients": [("205", carbs), ("204", fat), ("203", protein), ("291", fiber)].compactMap { number, value in
                    value.map { ["nutrientNumber": number, "unitName": "G", "value": $0] as [String: Any] }
                }
            ] as [String: Any]
        }])
    }

    /// Real USDA results for "cooked white rice" on 2027-01-01, in the order USDA returned them.
    private func rice() throws -> Data {
        try results([
            ("Rice, white, cooked, glutinous", 20.97, 0.19, 2.01, 1),
            ("Rice, white, cooked, as ingredient", 28.98, 0.37, 2.54, 0),
            ("Rice, white, cooked, made with oil", 27.19, 3.12, 2.6, 0.4),
            ("Rice, white, cooked, no added fat", 27.99, 0.28, 2.67, 0.4)
        ])
    }

    @Test("Plain rice skips the sticky rice USDA lists first") func closest() throws {
        let guess = MarkENutrients(carbsGrams: 28, fatGrams: Decimal(string: "0.3"), proteinGrams: Decimal(string: "2.7"))
        let match = try MarkEUSDA.bestMatch(in: rice(), name: "cooked white rice", near: guess)
        #expect(match?.carbsGrams.map { abs($0 - 28) < 1 } == true)
        #expect(match?.fiberGrams != nil)
    }

    @Test("Caesar dressing is never used for a Caesar salad") func wrongFood() throws {
        let data = try results([("Salad dressing, caesar, fat-free", 30.7, 0.23, 1.47, 0.2)])
        let guess = MarkENutrients(carbsGrams: 7, fatGrams: 9, proteinGrams: 5)
        #expect(try MarkEUSDA.bestMatch(in: data, name: "caesar salad", near: guess) == nil)
    }

    @Test("A missing word or a missing macro is not a match") func incomplete() throws {
        let guess = MarkENutrients(carbsGrams: 28, fatGrams: 0, proteinGrams: 3)
        #expect(try MarkEUSDA.bestMatch(in: rice(), name: "brown rice", near: guess) == nil)
        let noCarbs = try results([("Rice, white, cooked", nil, 0, 3, 0)])
        #expect(try MarkEUSDA.bestMatch(in: noCarbs, name: "white rice", near: guess) == nil)
    }
}

@Suite("Same as last time") struct MarkESavedMealTests {
    private func meal(_ foods: [String], _ carbs: Decimal, _ time: TimeInterval = 0) -> MarkESavedMeal {
        MarkESavedMeal(
            recognizedFoods: foods,
            nutrients: MarkENutrients(carbsGrams: carbs),
            savedAt: Date(timeIntervalSince1970: time)
        )
    }

    @Test("The same meal matches through small wording changes, and a different one doesn't") func matching() {
        let pizza = meal(["slices of pepperoni pizza"], 70)
        #expect(pizza.looksLike(["pepperoni pizza"]))
        #expect(pizza.looksLike(["pizza slice, pepperoni"]))
        #expect(!pizza.looksLike(["pepperoni pizza", "caesar salad", "cola"]))
        #expect(!pizza.looksLike([]))
    }

    @Test("Correcting a meal again replaces the old numbers") func replaces() throws {
        let store = MarkESavedMealStore(
            fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)/meals.json")
        )
        defer { try? FileManager.default.removeItem(at: store.fileURL.deletingLastPathComponent()) }
        #expect(try store.match(["oatmeal"]) == nil)
        try store.save(meal(["oatmeal", "banana"], 50, 1))
        try store.save(meal(["pepperoni pizza"], 70, 2))
        try store.save(meal(["banana", "oatmeal"], 58, 3))
        #expect(try store.loadAll().count == 2)
        #expect(try store.match(["oatmeal", "banana"])?.nutrients.carbsGrams == 58)
    }
}
