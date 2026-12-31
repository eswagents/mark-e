import CoreGraphics
import Foundation
import FoundationModels
import ImageIO

struct MealPhotoEstimate {
    /// What the model thinks it saw, so a wrong guess is easy to spot.
    let summary: String
    let nutrients: MarkENutrients
    /// Set only when the answer could change the carbs enough to matter.
    let question: String?
}

/// Estimates a meal's macros from a photo with Apple's on-device model. The photo never leaves the phone.
///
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

    static func estimate(_ image: CGImage, detail: String) async throws -> MealPhotoEstimate {
        guard SystemLanguageModel.default.isAvailable else { throw Failure.unavailable }
        let detail = detail.trimmingCharacters(in: .whitespacesAndNewlines)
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
                let grams = food.count * food.gramsEach
                foods.append(MarkEPhotoFood(
                    name: food.count == 1 ? food.name : "\(food.count) × \(food.name)",
                    grams: grams,
                    nutrients: MarkENutrients(
                        carbsGrams: per100g.carbs,
                        fatGrams: per100g.fat,
                        proteinGrams: per100g.protein
                    ).scaled(by: grams / 100)
                ))
            }
        } catch let failure as Failure {
            throw failure
        } catch {
            try Task.checkCancellation()
            throw Failure.failed
        }
        guard let total = MarkEMealPhoto.total(foods) else { throw Failure.failed }
        return MealPhotoEstimate(
            summary: foods.map { "\($0.name), about \(total.displayRounded($0.grams)) g" }.joined(separator: "\n"),
            nutrients: total,
            question: MarkEPhotoClarifier.singleQuestion(
                questionText: String(localized: "How much of this will you eat, or what is in it?"),
                alternatives: [answer.lowestCarbs, answer.highestCarbs].map {
                    MarkEPhotoAlternative(label: "", nutrients: MarkENutrients(carbsGrams: $0))
                }
            )
        )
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
