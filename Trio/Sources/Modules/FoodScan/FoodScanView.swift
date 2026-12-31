import AVFoundation
import CoreData
import SwiftUI
import VisionKit

/// Scans a food barcode, asks how much was eaten, and adds the macros to the meal being entered.
struct FoodScanView: View {
    @Bindable var state: Treatments.StateModel

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var moc
    @Environment(AppState.self) private var appState

    private enum Phase: Equatable {
        case scanning
        case loading
        case failed(String)
        case found(ScannedFood)
    }

    @State private var phase = Phase.scanning
    @State private var barcode: String?
    @State private var typedBarcode = ""
    @State private var cameraAllowed: Bool?
    @State private var amount: Decimal = 0
    @State private var saveAsPreset = false
    @State private var showLabelEditor = false
    private let labelStore = MarkEVerifiedLabelStore(fileURL: MarkEVerifiedLabelStore.defaultFileURL)

    private var amountFormatter: NumberFormatter {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 1
        return formatter
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if phase == .scanning, cameraAllowed == true, FoodBarcodeCamera.isAvailable {
                    FoodBarcodeCamera { barcode = $0 }
                        .frame(height: 280)
                        .accessibilityLabel(Text("Camera. Point it at a food barcode."))
                }
                Form {
                    switch phase {
                    case .scanning:
                        cameraHelp
                        typedBarcodeSection
                    case .loading:
                        HStack {
                            ProgressView()
                            Text("Looking up food")
                        }.listRowBackground(Color.chart)
                    case let .failed(message):
                        Section {
                            Text(message)
                            if let barcode, MarkEBarcode.normalize(barcode) != nil || !FoodLookup.codes(for: barcode).isEmpty {
                                Button("Enter & Save Nutrition Label") { showLabelEditor = true }
                            }
                        }.listRowBackground(Color.chart)
                    case let .found(food):
                        foundSections(food)
                    }
                }
                .scrollContentBackground(.hidden)
                .listSectionSpacing(.compact)
                .contentMargins(.top, 8, for: .scrollContent)
            }
            .background(appState.trioBackgroundColor(for: colorScheme).ignoresSafeArea())
            .navigationTitle("Scan Food")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close") { dismiss() }
                }
                if barcode != nil {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Scan Again", action: scanAgain)
                    }
                }
            }
            .task { cameraAllowed = await AVCaptureDevice.requestAccess(for: .video) }
            .task(id: barcode) { await lookUp() }
            .sheet(isPresented: $showLabelEditor) {
                if let activeBarcode = barcode,
                   let canonical = FoodLookup.codes(for: activeBarcode).first.flatMap(MarkEBarcode.normalize) ?? MarkEBarcode
                   .normalize(activeBarcode)
                {
                    LocalLabelEditorSheet(
                        canonicalBarcode: canonical,
                        existing: try? labelStore.lookup(barcode: canonical),
                        onSave: { saved in
                            do {
                                try labelStore.save(saved)
                                if let food = FoodLookup.fromLocalLabel(saved) {
                                    amount = food.defaultAmount
                                    phase = .found(food)
                                }
                            } catch {
                                phase = .failed("Could not save the label on this phone.")
                            }
                        }
                    )
                }
            }
        }
    }

    // MARK: - Finding the food

    private func lookUp() async {
        guard let requested = barcode else { return }
        phase = .loading
        do {
            let food = try await FoodLookup.food(barcode: requested, labelStore: labelStore)
            guard !Task.isCancelled, barcode == requested else { return }
            amount = food.defaultAmount
            phase = .found(food)
        } catch {
            guard !Task.isCancelled, barcode == requested else { return }
            phase = .failed(error.localizedDescription)
        }
    }

    private func scanAgain() {
        barcode = nil
        typedBarcode = ""
        amount = 0
        saveAsPreset = false
        phase = .scanning
    }

    @ViewBuilder private var cameraHelp: some View {
        if cameraAllowed == false {
            Section {
                Text("Camera access is off. Turn it on in Settings, or type the barcode below.")
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
            }.listRowBackground(Color.chart)
        } else if cameraAllowed == true, !FoodBarcodeCamera.isAvailable {
            Section {
                Text("The camera can't scan right now. Type the barcode below.")
            }.listRowBackground(Color.chart)
        }
    }

    private var typedBarcodeSection: some View {
        Section(header: Text("Or type the barcode")) {
            HStack {
                TextField("Numbers under the barcode", text: $typedBarcode)
                    .keyboardType(.numberPad)
                    .onSubmit {
                        let cleaned = typedBarcode.filter { !$0.isWhitespace }
                        if !cleaned.isEmpty { barcode = cleaned }
                    }
                Button("Look Up") { barcode = typedBarcode.filter { !$0.isWhitespace } }
                    .buttonStyle(.borderless)
                    .disabled(typedBarcode.isEmpty)
            }
        }.listRowBackground(Color.chart)
    }

    // MARK: - Checking and adding it

    @ViewBuilder private func foundSections(_ food: ScannedFood) -> some View {
        Section {
            HStack {
                Text(food.name).font(.headline)
                Spacer()
                if food.source == .localLabel {
                    Text("Saved label")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.green)
                }
            }
            if let serving = food.serving {
                let heading = food.isPerServingMode
                    ? Text("Per serving\(food.servingLabel.map { ", \($0)" } ?? "")")
                    : Text("Per serving, \(serving.formatted()) \(food.unit)")
                macroRow(heading, food.macros(for: serving))
            }
            if !food.isPerServingMode {
                macroRow(Text("Per 100 \(food.unit)"), food.macros(for: 100))
            }
            if food.canonicalBarcode != nil {
                Button(food.source == .localLabel ? "Edit Saved Label" : "Save Corrected Label") {
                    showLabelEditor = true
                }
                if food.source == .localLabel, let code = food.canonicalBarcode {
                    Button("Forget Saved Label", role: .destructive) {
                        try? labelStore.forget(barcode: code)
                        Task { await lookUp() }
                    }
                }
            }
        } footer: {
            Text(
                food.source == .localLabel
                    ? "Loaded from your verified per-serving label saved on this phone (works offline)."
                    : "Anyone can edit this database. Check these numbers against the label."
            )
        }.listRowBackground(Color.chart)

        Section(header: Text("How much did you eat?")) {
            HStack {
                Text(food.isPerServingMode ? "Servings" : "Amount")
                Spacer()
                TextFieldWithToolBar(
                    text: $amount,
                    placeholder: "0",
                    numberFormatter: amountFormatter,
                    unitsText: food.isPerServingMode ? "servings" : food.unit,
                    spokenLabel: food.isPerServingMode ? String(localized: "Servings") : String(localized: "Amount")
                )
            }
            if let serving = food.serving {
                HStack {
                    servingButton("½", serving / 2)
                    servingButton("1", serving)
                    servingButton("1½", serving * Decimal(string: "1.5")!)
                    servingButton("2", serving * 2)
                    if let whole = food.wholePackageAmount {
                        servingButton("All", whole)
                    }
                }
            }
        }.listRowBackground(Color.chart)

        let macros = food.macros(for: amount).wholeGrams
        let isComplete = !state.useFPUconversion || (macros.fat != nil && macros.protein != nil)

        Section {
            macroRow(Text("This adds"), macros, previewOnlyFatProtein: !state.useFPUconversion).fontWeight(.semibold)
            if isComplete {
                Toggle("Save as Preset", isOn: $saveAsPreset)
            }
        } footer: {
            if !state.useFPUconversion {
                Text(
                    "Only carbs will be added. Fat and protein are preview only while conversion is off in Meal Settings."
                )
            } else if !isComplete {
                Text("The database is missing a macro. Enter it by hand from the label after adding this.")
            }
        }.listRowBackground(Color.chart)

        Button {
            add(food, macros)
        } label: {
            Text("Add to Meal")
                .font(.headline)
                .foregroundStyle(Color.white)
                .frame(maxWidth: .infinity, alignment: .center)
        }
        .disabled(amount <= 0)
        .listRowBackground(amount <= 0 ? Color(.systemGray3) : Color(.systemBlue))
    }

    private func servingButton(_ title: String, _ value: Decimal) -> some View {
        Button(title) { amount = value }
            .buttonStyle(.bordered)
            .accessibilityLabel(Text("\(title) servings"))
    }

    private func macroRow(_ title: Text, _ macros: ScannedFood.Macros, previewOnlyFatProtein: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            title.font(.footnote).foregroundStyle(.secondary)
            HStack {
                macro(Text("Carbs"), macros.carbs)
                macro(previewOnlyFatProtein ? Text("Fat (preview)") : Text("Fat"), macros.fat)
                macro(previewOnlyFatProtein ? Text("Protein (preview)") : Text("Protein"), macros.protein)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func macro(_ title: Text, _ grams: Decimal?) -> some View {
        VStack(alignment: .leading) {
            title.font(.caption)
            if let grams {
                Text("\(grams.formatted()) g")
            } else {
                Text("No data").foregroundStyle(.orange)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func add(_ food: ScannedFood, _ macros: ScannedFood.Macros) {
        state.carbs += macros.carbs
        // Saved fat and protein turn into extra carbs even while their fields are hidden, so never fill hidden fields.
        if state.useFPUconversion {
            state.fat += macros.fat ?? 0
            state.protein += macros.protein ?? 0
        }
        if saveAsPreset {
            savePreset(named: "\(food.name), \(amount.formatted()) \(food.unit)", macros)
        }
        dismiss()
    }

    private func savePreset(named dish: String, _ macros: ScannedFood.Macros) {
        let request = MealPresetStored.fetchRequest() as NSFetchRequest<MealPresetStored>
        request.predicate = NSPredicate(format: "dish == %@", dish)
        do {
            let preset = try moc.fetch(request).first ?? MealPresetStored(context: moc)
            preset.dish = dish
            preset.carbs = macros.carbs as NSDecimalNumber
            if state.useFPUconversion {
                preset.fat = macros.fat as NSDecimalNumber?
                preset.protein = macros.protein as NSDecimalNumber?
            }
            try moc.save()
        } catch {
            warning(.treatments, "Saving scanned food as meal preset failed", error: error)
        }
    }
}

/// Reports the first grocery barcode the camera sees.
private struct FoodBarcodeCamera: UIViewControllerRepresentable {
    let didScan: (String) -> Void

    static var isAvailable: Bool {
        DataScannerViewController.isSupported && DataScannerViewController.isAvailable
    }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.ean13, .ean8, .upce])],
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context _: Context) {
        if !scanner.isScanning {
            try? scanner.startScanning()
        }
    }

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator _: Coordinator) {
        scanner.stopScanning()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(didScan: didScan)
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private let didScan: (String) -> Void
        private var handled = false

        init(didScan: @escaping (String) -> Void) {
            self.didScan = didScan
        }

        func dataScanner(
            _ scanner: DataScannerViewController,
            didAdd addedItems: [RecognizedItem],
            allItems _: [RecognizedItem]
        ) {
            guard !handled else { return }
            for item in addedItems {
                guard case let .barcode(barcode) = item,
                      let code = barcode.payloadStringValue,
                      !FoodLookup.codes(for: code).isEmpty
                else { continue }
                handled = true
                scanner.stopScanning()
                didScan(code)
                return
            }
        }
    }
}

/// Saves verified per-serving label values locally by barcode (never stores chosen meal portion or images).
private struct LocalLabelEditorSheet: View {
    let canonicalBarcode: String
    let onSave: (MarkEVerifiedLabel) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var productName: String
    @State private var servingSize: String
    @State private var servingsPerContainer: String
    @State private var carbs: String
    @State private var fat: String
    @State private var protein: String

    init(canonicalBarcode: String, existing: MarkEVerifiedLabel?, onSave: @escaping (MarkEVerifiedLabel) -> Void) {
        self.canonicalBarcode = canonicalBarcode
        self.onSave = onSave
        _productName = State(initialValue: existing?.productName ?? "")
        _servingSize = State(initialValue: existing?.servingSizeText ?? "")
        _servingsPerContainer = State(initialValue: existing?.servingsPerContainer.map { $0.formatted() } ?? "")
        _carbs = State(initialValue: existing?.perServing.carbsGrams.map { $0.formatted() } ?? "")
        _fat = State(initialValue: existing?.perServing.fatGrams.map { $0.formatted() } ?? "")
        _protein = State(initialValue: existing?.perServing.proteinGrams.map { $0.formatted() } ?? "")
    }

    private func parseDecimal(_ raw: String) -> Decimal? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        guard !cleaned.isEmpty, let val = Decimal(string: cleaned, locale: Locale(identifier: "en_US_POSIX")), val >= 0 else {
            return nil
        }
        return val
    }

    private var parsedCarbs: Decimal? { parseDecimal(carbs) }

    var body: some View {
        NavigationStack {
            Form {
                Section(header: Text("Product")) {
                    TextField("Product name", text: $productName)
                    TextField("Serving size (e.g. 1 bar)", text: $servingSize)
                    TextField("Servings per container (optional)", text: $servingsPerContainer)
                        .keyboardType(.decimalPad)
                }
                Section(
                    header: Text("Per serving (grams)"),
                    footer: Text(
                        "Leave fat or protein blank if missing on the label. Canceling keeps any saved product unchanged."
                    )
                ) {
                    TextField("Total Carbohydrate (g)", text: $carbs).keyboardType(.decimalPad)
                    TextField("Total Fat (g, optional)", text: $fat).keyboardType(.decimalPad)
                    TextField("Protein (g, optional)", text: $protein).keyboardType(.decimalPad)
                }
            }
            .navigationTitle("Save Label")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard let carbVal = parsedCarbs else { return }
                        onSave(MarkEVerifiedLabel(
                            canonicalBarcode: canonicalBarcode,
                            productName: productName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : productName
                                .trimmingCharacters(in: .whitespacesAndNewlines),
                            servingSizeText: servingSize.trimmingCharacters(in: .whitespacesAndNewlines)
                                .isEmpty ? nil : servingSize.trimmingCharacters(in: .whitespacesAndNewlines),
                            servingsPerContainer: parseDecimal(servingsPerContainer),
                            perServing: MarkENutrients(
                                carbsGrams: carbVal,
                                fatGrams: parseDecimal(fat),
                                proteinGrams: parseDecimal(protein)
                            ),
                            updatedAt: Date()
                        ))
                        dismiss()
                    }
                    .disabled(parsedCarbs == nil)
                }
            }
        }
    }
}
