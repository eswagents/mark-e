import AVFoundation
import MockKit
import SwiftUI

extension Treatments.StateModel {
    /// AI estimates are for the practice pump only. No pump loaded counts as no.
    var hasSimulatedPump: Bool {
        resolver?.resolve(DeviceDataManager.self)?.pumpManager is MockPumpManager
    }
}

/// Opens the camera, then estimates carbs, fat and protein for food that has no barcode, for review before adding.
@available(iOS 27.0, *) struct MealPhotoView: View {
    let state: Treatments.StateModel

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(AppState.self) private var appState

    @State private var showCamera = false
    @State private var cameraAllowed: Bool?
    @State private var photo: CGImage?
    @State private var detail = ""
    /// The detail behind the numbers on screen, so one typed but not used yet can't be missed.
    @State private var usedDetail = ""
    /// Replaced for each estimate. Its request ID ties an answer to the photo and detail that asked for it.
    @State private var draft: MarkEMealDraft?
    @State private var isEstimating = false
    @State private var summary: String?
    @State private var question: String?
    @State private var message: String?
    @State private var carbs = ""
    @State private var fat = ""
    @State private var protein = ""

    private var isAllowed: Bool { state.hasSimulatedPump }

    var body: some View {
        NavigationStack {
            Form {
                if isAllowed {
                    photoSection
                    if photo != nil {
                        macroSection
                        detailSection
                        addButton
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
            }
            .task(id: draft?.requestID) { await estimate() }
            .task {
                guard isAllowed, cameraAllowed == nil else { return }
                cameraAllowed = await AVCaptureDevice.requestAccess(for: .video)
                showCamera = cameraAllowed == true
            }
            .fullScreenCover(isPresented: $showCamera, onDismiss: {
                // backing out of the camera goes back to the meal
                if photo == nil, message == nil { dismiss() }
            }) {
                MealCamera { use($0) }.ignoresSafeArea()
            }
        }
    }

    // MARK: - Photo and estimate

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
            if let summary { Text(summary) }
            if let message { Text(message) }
        } footer: {
            Text("AI estimate for the practice pump. Check every number, and don't copy it into your real Trio app.")
        }.listRowBackground(Color.chart)
    }

    private func use(_ data: Data?) {
        guard let image = data.flatMap(MealPhotoEstimator.image(from:)) else {
            message = String(localized: "Couldn't use that photo. Take another one.")
            return
        }
        photo = image
        detail = ""
        startEstimate()
    }

    private var trimmedDetail: String { detail.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func startEstimate() {
        (carbs, fat, protein) = ("", "", "")
        (summary, question, message) = (nil, nil, nil)
        usedDetail = trimmedDetail
        draft = MarkEMealDraft(sourceLabel: "Meal photo", baseNutrients: MarkENutrients())
    }

    private func estimate() async {
        guard let photo, let requestID = draft?.requestID else { return }
        isEstimating = true
        do {
            let estimate = try await MealPhotoEstimator.estimate(photo, detail: usedDetail)
            guard draft?.requestID == requestID else { return }
            isEstimating = false
            summary = estimate.summary
            question = estimate.question
            guard draft?.acceptsAsyncUpdate(from: requestID) == true else {
                message = String(localized: "Kept the numbers you typed.")
                return
            }
            draft = MarkEMealDraft(requestID: requestID, sourceLabel: "Meal photo", baseNutrients: estimate.nutrients)
            showPortion()
        } catch {
            guard !Task.isCancelled, draft?.requestID == requestID else { return }
            isEstimating = false
            message = error.localizedDescription
        }
    }

    // MARK: - Checking and adding it

    private var macroSection: some View {
        Section {
            gramsField(Text("Carbs"), $carbs)
            gramsField(state.useFPUconversion ? Text("Fat") : Text("Fat (preview)"), $fat)
            gramsField(state.useFPUconversion ? Text("Protein") : Text("Protein (preview)"), $protein)
            if let draft, draft.baseNutrients != MarkENutrients(), !draft.editedByUser {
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

    private func gramsField(_ title: Text, _ text: Binding<String>) -> some View {
        HStack {
            title
            Spacer()
            // starts typing at the end, so tapping before 38 and typing 45 can't make 4538
            TextFieldWithToolBarString(
                text: Binding(
                    get: { text.wrappedValue },
                    set: { typed in
                        guard typed != text.wrappedValue else { return }
                        text.wrappedValue = typed
                        draft?.editedByUser = true
                    }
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
            if draft?.select(choice) == true { showPortion() }
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(Text("\(title) portions"))
    }

    private func showPortion() {
        guard let nutrients = draft?.computedNutrients() else { return }
        func whole(_ grams: Decimal?) -> String { grams.map { "\($0.rounded(toPlaces: 0))" } ?? "" }
        carbs = whole(nutrients.carbsGrams)
        fat = whole(nutrients.fatGrams)
        protein = whole(nutrients.proteinGrams)
    }

    private var detailSection: some View {
        Section {
            TextField("Add a detail (optional)", text: $detail)
            Button("Update Estimate", action: startEstimate)
                .disabled(isEstimating || trimmedDetail == usedDetail)
        } header: {
            if let question { Text(question).textCase(nil) }
        } footer: {
            if trimmedDetail != usedDetail { Text("Tap Update Estimate to use this detail before adding the meal.") }
        }.listRowBackground(Color.chart)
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

    private var canAdd: Bool { macros != nil && !isEstimating && trimmedDetail == usedDetail }

    private var addButton: some View {
        Button {
            // the pump can change while this sheet is open
            guard let macros, state.hasSimulatedPump else { return }
            state.addToMeal(macros)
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
