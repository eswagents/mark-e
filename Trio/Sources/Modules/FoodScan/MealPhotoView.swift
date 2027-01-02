import AVFoundation
import MockKit
import SwiftUI

extension Treatments.StateModel {
    /// AI estimates are for the practice pump only. No pump loaded counts as no.
    var hasSimulatedPump: Bool {
        resolver?.resolve(DeviceDataManager.self)?.pumpManager is MockPumpManager
    }
}

extension MealPhotoKeys {
    static let geminiKey = "MealPhoto.geminiKey"
    static let usdaKey = "MealPhoto.usdaKey"

    init(_ keychain: Keychain?) {
        gemini = keychain?.getValue(String.self, forKey: Self.geminiKey) ?? ""
        usda = keychain?.getValue(String.self, forKey: Self.usdaKey) ?? ""
    }

    func save(to keychain: Keychain) {
        for (key, value) in [(Self.geminiKey, gemini), (Self.usdaKey, usda)] {
            if value.isEmpty { keychain.removeObject(forKey: key) } else { keychain.setValue(value, forKey: key) }
        }
    }
}

/// Opens the camera, takes an optional note, then estimates carbs, fat and protein for food that has no barcode,
/// for review before adding.
@available(iOS 27.0, *) struct MealPhotoView: View {
    let state: Treatments.StateModel

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(AppState.self) private var appState

    @State private var keys = MealPhotoKeys()
    @State private var showKeys = false
    @State private var showCamera = false
    @State private var cameraAllowed: Bool?
    @State private var photo: CGImage?
    @State private var note = ""
    /// The note behind the numbers on screen, so one typed but not used yet can't be missed.
    @State private var usedNote = ""
    /// Replaced for each estimate. Its request ID ties an answer to the photo and note that asked for it.
    @State private var draft: MarkEMealDraft?
    @State private var isEstimating = false
    @State private var estimate: MealPhotoEstimate?
    @State private var lastTime: MarkESavedMeal?
    @State private var message: String?
    /// True once Evan fixes a weight or a total, which is when the meal is worth remembering.
    @State private var corrected = false
    @State private var subtractFiber = false
    /// Typed weights, one for each food.
    @State private var weights = [String]()
    @State private var carbs = ""
    @State private var fat = ""
    @State private var protein = ""

    private let savedMeals = MarkESavedMealStore(fileURL: MarkESavedMealStore.defaultFileURL)
    private var isAllowed: Bool { state.hasSimulatedPump }
    private var keychain: Keychain? { state.resolver?.resolve(Keychain.self) }
    private var typedTotals: Bool { draft?.editedByUser == true }

    var body: some View {
        NavigationStack {
            Form {
                if isAllowed {
                    photoSection
                    if photo != nil {
                        if draft != nil {
                            lastTimeSection
                            questionSection
                            foodsSection
                            macroSection
                        }
                        noteSection
                        if draft != nil { addButton }
                    }
                } else {
                    Section {
                        Text("Meal photo estimates only work with the Pump Simulator.")
                    }.listRowBackground(Color.chart)
                }
            }
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.immediately)
            .listSectionSpacing(.compact)
            .background(appState.trioBackgroundColor(for: colorScheme).ignoresSafeArea())
            .navigationTitle("Estimate Meal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showKeys = true } label: { Image(systemName: "key") }
                        .accessibilityLabel(Text("Food AI keys"))
                }
            }
            .task(id: draft?.requestID) { await runEstimate() }
            .task {
                keys = MealPhotoKeys(keychain)
                guard isAllowed, cameraAllowed == nil else { return }
                cameraAllowed = await AVCaptureDevice.requestAccess(for: .video)
                showCamera = cameraAllowed == true
            }
            .sheet(isPresented: $showKeys) {
                MealPhotoKeysView(keys: keys) { changed in
                    if let keychain { changed.save(to: keychain) }
                    // read back, so a key that didn't save never looks saved
                    keys = MealPhotoKeys(keychain)
                    if keys != changed { message = String(localized: "Couldn't save the keys on this phone.") }
                }
            }
            .fullScreenCover(isPresented: $showCamera, onDismiss: {
                // backing out of the camera goes back to the meal
                if photo == nil, message == nil { dismiss() }
            }) {
                MealCamera { use($0) }.ignoresSafeArea()
            }
        }
    }

    // MARK: - Photo and note

    private var photoSection: some View {
        Section {
            if let photo {
                Image(decorative: photo, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 140)
            }
            if cameraAllowed == false {
                Text("Camera access is off. Turn it on in Settings to photograph a meal.")
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
            } else {
                Button { showCamera = true } label: {
                    Label(photo == nil ? "Take Photo" : "Retake Photo", systemImage: "camera")
                }
            }
            if isEstimating {
                HStack {
                    ProgressView()
                    Text("Estimating")
                }
            }
            if let estimate {
                if let notice = estimate.notice { Text(notice) }
                Text(estimate.usedGemini ? "Estimated by Google Gemini" : "Estimated by this phone, which is less accurate")
                    .foregroundStyle(.secondary)
            }
            if let message { Text(message) }
        } footer: {
            Text("AI estimate for the practice pump. Check every number, and don't copy it into your real Trio app.")
        }.listRowBackground(Color.chart)
    }

    private var trimmedNote: String { note.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var canEstimate: Bool { !isEstimating && (estimate == nil || trimmedNote != usedNote) }

    private var noteSection: some View {
        Section {
            TextField("Large bowl, extra rice, cooked in butter", text: $note)
                // the keyboard covers the button below
                .submitLabel(.go)
                .onSubmit { if canEstimate { startEstimate() } }
            Button(draft == nil ? "Estimate Meal" : "Update Estimate", action: startEstimate)
                .disabled(!canEstimate)
        } header: {
            Text(estimate?.hint ?? String(localized: "Add a note (optional)")).textCase(nil)
        } footer: {
            if draft != nil, trimmedNote != usedNote {
                Text("Tap Update Estimate to use this note before adding the meal.")
            } else if keys.gemini.isEmpty {
                Text("No Gemini key yet, so this phone will make the guess. Tap the key at the top to add one.")
            } else {
                Text(
                    "Your photo and note go to Google. On the free plan, Google can use them to improve its products and people may see them."
                )
            }
        }.listRowBackground(Color.chart)
    }

    private func use(_ data: Data?) {
        guard let image = data.flatMap(MealPhotoEstimator.image(from:)) else {
            message = String(localized: "Couldn't use that photo. Take another one.")
            return
        }
        photo = image
        note = ""
        reset()
        draft = nil
    }

    private func reset() {
        (carbs, fat, protein, usedNote) = ("", "", "", trimmedNote)
        (estimate, lastTime, message) = (nil, nil, nil)
        (corrected, subtractFiber, isEstimating) = (false, false, false)
        weights = []
    }

    private func startEstimate() {
        reset()
        draft = MarkEMealDraft(sourceLabel: "Meal photo", baseNutrients: MarkENutrients())
    }

    private func runEstimate() async {
        guard let photo, let requestID = draft?.requestID else { return }
        isEstimating = true
        do {
            let result = try await MealPhotoEstimator.estimate(photo, note: usedNote, keys: keys)
            guard draft?.requestID == requestID else { return }
            isEstimating = false
            estimate = result
            weights = result.foods.map { whole($0.grams) }
            do {
                lastTime = try savedMeals.match(result.foods.map(\.databaseName))
            } catch {
                debug(.storage, "Couldn't read corrected meals: \(error)")
            }
            guard draft?.acceptsAsyncUpdate(from: requestID) == true else {
                message = String(localized: "Kept the numbers you typed.")
                return
            }
            showTotals()
        } catch {
            guard !Task.isCancelled, draft?.requestID == requestID else { return }
            isEstimating = false
            message = error.localizedDescription
        }
    }

    // MARK: - Checking and adding it

    @ViewBuilder private var lastTimeSection: some View {
        if let lastTime, !typedTotals {
            Section {
                Button {
                    (carbs, fat, protein) = (
                        whole(lastTime.nutrients.carbsGrams),
                        whole(lastTime.nutrients.fatGrams),
                        whole(lastTime.nutrients.proteinGrams)
                    )
                    draft?.editedByUser = true
                } label: {
                    Text("Same as last time? \(whole(lastTime.nutrients.carbsGrams)) g carbs")
                }
            } footer: {
                Text("You corrected a meal like this on \(lastTime.savedAt.formatted(date: .abbreviated, time: .omitted)).")
            }.listRowBackground(Color.chart)
        }
    }

    @ViewBuilder private var questionSection: some View {
        if let question = estimate?.question, !typedTotals {
            Section {
                ForEach(Array(question.choices.enumerated()), id: \.offset) { _, choice in
                    Button("\(choice.label), about \(whole(choice.grams)) g") {
                        setWeight(whole(choice.grams), at: question.foodIndex)
                        estimate?.question = nil
                    }
                }
            } header: {
                Text(question.text).textCase(nil)
            }.listRowBackground(Color.chart)
        }
    }

    @ViewBuilder private var foodsSection: some View {
        if let estimate {
            Section {
                ForEach(Array(estimate.foods.enumerated()), id: \.offset) { index, food in
                    VStack(alignment: .leading, spacing: 4) {
                        gramsField(Text(food.name), Binding(
                            get: { weights[index] },
                            set: {
                                setWeight($0, at: index)
                                corrected = true
                            }
                        ))
                            .disabled(typedTotals)
                        if let clues = food.clues { Text(clues).font(.caption).foregroundStyle(.secondary) }
                        HStack {
                            Text(food.isFromUSDA ? "Nutrition from USDA" : "Nutrition is an AI guess")
                            if let confidence = food.confidence {
                                Spacer()
                                Text(label(confidence))
                            }
                        }.font(.caption).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Weight of each food")
            } footer: {
                Text("Fix a weight and the totals follow. Use 0 for food you won't eat.")
            }.listRowBackground(Color.chart)
        }
    }

    private func label(_ confidence: MarkEPhotoFood.Confidence) -> LocalizedStringKey {
        switch confidence {
        case .high: "High confidence"
        case .medium: "Medium confidence"
        case .low: "Low confidence"
        }
    }

    private func setWeight(_ text: String, at index: Int) {
        weights[index] = text
        estimate?.foods[index].grams = MarkENutrients.parseGrams(text)
        showTotals()
    }

    private var macroSection: some View {
        Section {
            totalField(Text("Carbs"), $carbs)
            if let total, let fiber = total.fiberGrams, fiber > 0, !typedTotals {
                Button(subtractFiber ? "Use Total Carbs" : "Subtract Fiber") {
                    subtractFiber.toggle()
                    showTotals()
                }
                Text("\(whole(total.carbsGrams)) g total - \(whole(fiber)) g fiber = \(whole(total.netCarbsGrams)) g")
                    .font(.caption).foregroundStyle(.secondary)
            }
            totalField(state.useFPUconversion ? Text("Fat") : Text("Fat (preview)"), $fat)
            totalField(state.useFPUconversion ? Text("Protein") : Text("Protein (preview)"), $protein)
            if total != nil, !typedTotals {
                HStack {
                    portionButton("½", .half)
                    portionButton("1", .one)
                    portionButton("1½", .oneAndHalf)
                    portionButton("2", .two)
                }
            }
        } header: {
            Text("Check these numbers")
        } footer: {
            if !state.useFPUconversion {
                Text("Only carbs will be added. Fat and protein are preview only while conversion is off in Meal Settings.")
            } else if !isEstimating, macros?.fat == nil || macros?.protein == nil {
                Text("A blank number is unknown and won't be added. Fill it in if you know it.")
            }
        }.listRowBackground(Color.chart)
    }

    private func totalField(_ title: Text, _ text: Binding<String>) -> some View {
        gramsField(title, Binding(
            get: { text.wrappedValue },
            set: {
                text.wrappedValue = $0
                draft?.editedByUser = true
                corrected = true
            }
        ))
    }

    private func gramsField(_ title: Text, _ text: Binding<String>) -> some View {
        HStack {
            title
            Spacer()
            // starts typing at the end, so tapping before 38 and typing 45 can't make 4538
            TextFieldWithToolBarString(
                text: Binding(
                    get: { text.wrappedValue },
                    set: { if $0 != text.wrappedValue { text.wrappedValue = $0 } }
                ),
                placeholder: String(localized: "Unknown"),
                keyboardType: .decimalPad,
                maxLength: 4
            )
            .accessibilityLabel(title)
            Text("g").foregroundStyle(.secondary)
        }
    }

    private func portionButton(_ title: String, _ choice: MarkEPortionChoice) -> some View {
        Button(title) {
            if draft?.select(choice) == true { showTotals() }
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(Text("\(title) portions"))
    }

    private func whole(_ grams: Decimal?) -> String { grams.map { "\($0.rounded(toPlaces: 0))" } ?? "" }

    private var total: MarkENutrients? {
        guard let estimate, let draft else { return nil }
        return MarkEMealPhoto.total(estimate.foods)?.scaled(by: draft.selectedMultiplier)
    }

    private func showTotals() {
        carbs = whole(subtractFiber ? total?.netCarbsGrams : total?.carbsGrams)
        fat = whole(total?.fatGrams)
        protein = whole(total?.proteinGrams)
    }

    /// `nil` until carbs are known, so an unknown amount can never be added as 0 g.
    private var macros: ScannedFood.Macros? {
        MarkENutrients.parseGrams(carbs).map {
            ScannedFood.Macros(
                carbs: $0,
                fat: MarkENutrients.parseGrams(fat),
                protein: MarkENutrients.parseGrams(protein)
            ).wholeGrams
        }
    }

    private var canAdd: Bool { macros != nil && !isEstimating && trimmedNote == usedNote }

    private var addButton: some View {
        Button {
            // the pump can change while this sheet is open
            guard let macros, state.hasSimulatedPump else { return }
            state.addToMeal(macros)
            if corrected { remember(macros) }
            dismiss()
        } label: {
            Text("Add to Meal")
                .font(.headline)
                .foregroundStyle(Color.white)
                .frame(maxWidth: .infinity, alignment: .center)
        }
        .disabled(!canAdd)
        .listRowBackground(canAdd ? Color(.systemBlue) : Color(.systemGray3))
    }

    private func remember(_ macros: ScannedFood.Macros) {
        guard let foods = estimate?.foods, !foods.isEmpty else { return }
        do {
            try savedMeals.save(MarkESavedMeal(
                recognizedFoods: foods.map(\.databaseName),
                nutrients: MarkENutrients(carbsGrams: macros.carbs, fatGrams: macros.fat, proteinGrams: macros.protein),
                savedAt: Date()
            ))
        } catch {
            // the meal itself is already added, so this only costs the shortcut next time
            debug(.storage, "Couldn't save a corrected meal: \(error)")
        }
    }
}

/// Where Evan pastes his own free keys. They stay in this phone's Keychain.
private struct MealPhotoKeysView: View {
    @State var keys: MealPhotoKeys
    let save: (MealPhotoKeys) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("Gemini key", text: $keys.gemini)
                } footer: {
                    Text(
                        "Free from aistudio.google.com/apikey. Leave billing off so it can't charge you. On the free plan, Google can use your photos and notes to improve its products and people may see them."
                    )
                }
                Section {
                    SecureField("USDA key", text: $keys.usda)
                } footer: {
                    Text(
                        "Free from fdc.nal.usda.gov/api-key-signup. Without one, lookups run out after a few meals and nutrition goes back to AI guesses."
                    )
                }
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .navigationTitle("Food AI Keys")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        save(MealPhotoKeys(
                            gemini: keys.gemini.trimmingCharacters(in: .whitespacesAndNewlines),
                            usda: keys.usda.trimmingCharacters(in: .whitespacesAndNewlines)
                        ))
                        dismiss()
                    }
                }
            }
        }
    }
}

private struct MealCamera: UIViewControllerRepresentable {
    let didTake: (Data?) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        // the simulator has no camera, so it falls back to the library for testing
        picker.sourceType = UIImagePickerController.isSourceTypeAvailable(.camera) ? .camera : .photoLibrary
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_: UIImagePickerController, context _: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(didTake: didTake, close: { dismiss() })
    }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        private let didTake: (Data?) -> Void
        private let close: () -> Void

        init(didTake: @escaping (Data?) -> Void, close: @escaping () -> Void) {
            self.didTake = didTake
            self.close = close
        }

        func imagePickerController(
            _: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            didTake((info[.originalImage] as? UIImage)?.jpegData(compressionQuality: 0.9))
            close()
        }

        func imagePickerControllerDidCancel(_: UIImagePickerController) {
            close()
        }
    }
}
