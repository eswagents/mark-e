import CoreGraphics
import Foundation
import FoundationModels
import ImageIO

struct MealPhotoEstimate {
    var foods: [MarkEPhotoFood]
    /// One tap-to-answer question about size, from Gemini only.
    var question: MarkEPortionQuestion?
    /// A question for the note box, from the phone model, which can't offer sizes to tap.
    var hint: String?
    let usedGemini: Bool
    /// Why Gemini was not used even though there is a key.
    var notice: String?
}

struct MealPhotoKeys: Equatable {
    var gemini = ""
    /// Blank uses USDA's shared key, which has a small daily limit.
    var usda = ""
}

/// Estimates a meal's macros from a photo. Gemini when there is a key, otherwise Apple's on-device model.
///
/// Gemini gets only the photo, without its location or other details, and the typed note. USDA gets only food names.
/// Also compiled on the Mac by `scripts/meal_photo_eval.swift`, so the accuracy test runs this exact prompt.
@available(iOS 27.0, macOS 27.0, *) enum MealPhotoEstimator {
    enum Failure: LocalizedError {
        case unavailable
        case notFood
        case failed

        var errorDescription: String? {
            switch self {
            case .unavailable:
                return String(
                    localized: "Apple Intelligence isn't ready on this phone. Check it is on in Settings, or type the numbers below."
                )
            case .notFood:
                return String(localized: "No food found in this photo. Try another one, or type the numbers below.")
            case .failed:
                return String(localized: "Couldn't estimate this meal. Try another photo, or type the numbers below.")
            }
        }
    }

    private struct BadStatus: Error { let code: Int }

    @Generable struct Food {
        @Guide(description: "Short food name, such as slice of pepperoni pizza") var name: String
        @Guide(description: "How many pieces of it") var count: Decimal
        @Guide(description: "Weight in grams of one whole piece, as in a nutrition table") var gramsEach: Decimal
    }

    @Generable struct Nutrition {
        @Guide(description: "Typical grams of carbohydrate in 100 g of this food") var carbs: Decimal?
        @Guide(description: "Typical grams of fat in 100 g of this food") var fat: Decimal?
        @Guide(description: "Typical grams of protein in 100 g of this food") var protein: Decimal?
    }

    @Generable struct Answer {
        @Guide(description: "True only if the photo shows food or drink") var showsFood: Bool
        @Guide(description: "Each separate food or drink, listed once", .maximumCount(8)) var foods: [Food]
        @Guide(description: "Lowest believable carbohydrate total for the meal, in grams") var lowestCarbs: Decimal
        @Guide(description: "Highest believable carbohydrate total for the meal, in grams") var highestCarbs: Decimal
    }

    static let photoInstructions = """
    You estimate how much food is in a photo. For each food, count the pieces and judge the weight of one \
    from the size of the plate, cutlery or packaging. Include sauces, oil and drinks.
    """

    static let nutritionInstructions = """
    You recall nutrition values from standard food tables. Give carbohydrate, fat and protein, \
    and leave one out only if you cannot tell what the food is.
    """

    /// False on phones that can never run the model.
    static var isSupported: Bool {
        if case .unavailable(.deviceNotEligible) = SystemLanguageModel.default.availability { return false }
        return SystemLanguageModel.default.capabilities.contains(.vision)
    }

    static func estimate(_ image: CGImage, note: String, keys: MealPhotoKeys) async throws -> MealPhotoEstimate {
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        var estimate: MealPhotoEstimate
        if keys.gemini.isEmpty {
            estimate = try await onPhone(image, detail: note)
        } else {
            do {
                estimate = try await gemini(image, note: note, key: keys.gemini)
            } catch Failure.notFood {
                throw Failure.notFood
            } catch {
                try Task.checkCancellation()
                let notice = notice(for: error)
                do {
                    estimate = try await onPhone(image, detail: note)
                } catch Failure.unavailable {
                    // the phone can't help either, so the Gemini problem is the one worth fixing
                    throw GeminiProblem(errorDescription: notice)
                }
                estimate.notice = notice
            }
        }
        guard !estimate.foods.isEmpty, estimate.foods.allSatisfy(MarkEMealPhoto.isPossible) else { throw Failure.failed }
        estimate.foods = await withUSDA(estimate.foods, key: keys.usda)
        try Task.checkCancellation()
        return estimate
    }

    // MARK: - Gemini

    private struct GeminiProblem: LocalizedError { let errorDescription: String? }

    private static func gemini(_ image: CGImage, note: String, key: String) async throws -> MealPhotoEstimate {
        let body = try MarkEGemini.body(jpeg: jpeg(from: image), note: note)
        let answer = try MarkEGemini.parse(await post(body, to: MarkEGemini.url, header: "x-goog-api-key", key: key, timeout: 90))
        guard answer.showsFood else { throw Failure.notFood }
        return MealPhotoEstimate(foods: answer.foods, question: answer.question, usedGemini: true)
    }

    private static func notice(for error: Error) -> String {
        switch (error as? BadStatus)?.code {
        case 429:
            return String(localized: "Gemini's free limit is used up for now, so try again later.")
        case 400,
             401,
             403:
            return String(localized: "Gemini refused the request. Check the key.")
        default:
            return String(localized: "Couldn't get an answer from Gemini.")
        }
    }

    // MARK: - USDA

    /// Swaps in USDA nutrition where there is a good match. Any miss or error keeps the AI's numbers, marked as a guess.
    private static func withUSDA(_ foods: [MarkEPhotoFood], key: String) async -> [MarkEPhotoFood] {
        await withTaskGroup(of: (Int, MarkENutrients?).self) { group in
            for (index, food) in foods.enumerated() {
                group.addTask {
                    guard let body = try? MarkEUSDA.body(name: food.databaseName),
                          let data = try? await post(
                              body,
                              to: MarkEUSDA.url,
                              header: "X-Api-Key",
                              key: key.isEmpty ? MarkEUSDA.demoKey : key,
                              timeout: 10
                          )
                    else { return (index, nil) }
                    return (index, try? MarkEUSDA.bestMatch(in: data, name: food.databaseName, near: food.per100g))
                }
            }
            var foods = foods
            for await (index, match) in group {
                guard let match else { continue }
                foods[index].per100g = match
                foods[index].isFromUSDA = true
            }
            return foods
        }
    }

    /// Keys go in a header, never the address, and nothing is cached on disk.
    private static func post(_ body: Data, to url: URL, header: String, key: String, timeout: TimeInterval) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: header)
        request.httpBody = body
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw BadStatus(code: code) }
        return data
    }

    // MARK: - Phone model

    private static func onPhone(_ image: CGImage, detail: String) async throws -> MealPhotoEstimate {
        guard SystemLanguageModel.default.isAvailable else { throw Failure.unavailable }
        let answer: Answer
        var foods = [MarkEPhotoFood]()
        do {
            answer = try await LanguageModelSession(instructions: photoInstructions).respond(
                generating: Answer.self,
                options: GenerationOptions(samplingMode: .greedy)
            ) {
                Attachment(image)
                // Rules about eating part of a meal go only with a detail. Otherwise the model undercounts a full plate.
                if detail.isEmpty {
                    "Estimate everything in the photo."
                } else {
                    """
                    Estimate only what the person will eat. They say: "\(detail)"
                    Their words override the photo, for the food's name as well as the amount. \
                    If they will eat 1 of 3 pieces, the count is 1. For half a piece it is 0.5, and for 4 pieces it is 4.
                    """
                }
            }.content
            guard answer.showsFood else { throw Failure.notFood }

            // Asked apart from the photo, and multiplied here, because the model is worse at both in one go.
            for food in answer.foods {
                let per100g = try await LanguageModelSession(instructions: nutritionInstructions).respond(
                    to: "Nutrition for \(food.name).",
                    generating: Nutrition.self,
                    options: GenerationOptions(samplingMode: .greedy)
                ).content
                foods.append(MarkEPhotoFood(
                    name: food.count == 1 ? food.name : "\(food.count) × \(food.name)",
                    databaseName: food.name,
                    grams: MarkEMealPhoto.plausibleGrams(food.count * food.gramsEach),
                    per100g: MarkENutrients(carbsGrams: per100g.carbs, fatGrams: per100g.fat, proteinGrams: per100g.protein)
                ))
            }
        } catch let failure as Failure {
            throw failure
        } catch {
            try Task.checkCancellation()
            throw Failure.failed
        }
        return MealPhotoEstimate(
            foods: foods,
            hint: MarkEPhotoClarifier.singleQuestion(
                questionText: String(localized: "How much of this will you eat, or what is in it?"),
                alternatives: [answer.lowestCarbs, answer.highestCarbs].map {
                    MarkEPhotoAlternative(label: "", nutrients: MarkENutrients(carbsGrams: $0))
                }
            ),
            usedGemini: false
        )
    }

    // MARK: - Photo

    /// Re-encoded from pixels alone, so location, time and camera details are left behind.
    private static func jpeg(from image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else {
            throw Failure.failed
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw Failure.failed }
        return data as Data
    }

    /// Upright and small enough for the model, whatever the camera produced.
    static func image(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1536
        ] as CFDictionary)
    }
}
