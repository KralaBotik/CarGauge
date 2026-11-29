import CarGaugeCore
import PDFKit
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
struct MaintenanceRecordEditor: View {
    let components: [MaintenanceComponent]
    let recent: [String]
    let suggested: MaintenanceOdometer?
    let commit: MaintenanceCommit
    @State private var draft: MaintenanceRecord
    @State private var isImporting = false
    @State private var pendingImport: AttachmentImport?
    #if DEBUG
    @State private var allowsFixtureCompletion = false
    #endif
    @State private var fileError: String?
    @State private var preview: MaintenanceAttachment?
    @State private var confirmsRemoval = false
    @State private var fileToRemove: MaintenanceAttachment?

    init(record: MaintenanceRecord?, components: [MaintenanceComponent], recent: [String], suggested: MaintenanceOdometer?, commit: @escaping MaintenanceCommit) {
        _draft = State(initialValue: record ?? .init(date: .init(.now), work: [.init(componentID: "")]))
        self.components = components
        self.recent = recent
        self.suggested = suggested
        self.commit = commit
    }

    private struct AttachmentImport: Identifiable {
        enum Source {
            case photo(PhotosPickerItem)
            case file(URL)
            #if DEBUG
            case slowPhotoFixture
            #endif
        }
        let id = UUID()
        let source: Source
    }

    private var photoSelection: Binding<PhotosPickerItem?> {
        Binding {
            if case let .photo(item) = pendingImport?.source { return item }
            return nil
        } set: { item in
            if let item { selectAttachment(.photo(item)) }
        }
    }

    var body: some View {
        MaintenanceEditorForm(title: "Обслуживание", identifier: "maintenance-record-editor",
                              saveIdentifier: "maintenance-save-record", saveBlocked: pendingImport != nil || fileError != nil,
                              save: { try await commit(.saveRecord(draft)) }) {
            Section("Работы") {
                ForEach($draft.work) { $job in
                    MaintenanceWorkEditor(work: $job, components: components, recent: recent)
                }
                .onDelete { draft.work.remove(atOffsets: $0) }
                Button("Добавить ещё работу") { draft.work.append(.init(componentID: "")) }
                    .accessibilityIdentifier("maintenance-add-work")
                    .disabled(draft.work.count >= 64)
            }
            Section("Когда и при каком пробеге") {
                DisclosureGroup(draft.date.value.map { "Дата · " + $0.formatted(date: .abbreviated, time: .omitted)
                    + (draft.date.certainty == .approximate ? " (примерно)" : "") } ?? "Дата неизвестна") {
                    MaintenanceBasisDate(title: "Дата работы", value: $draft.date)
                }
                ServiceMileageField(value: $draft.odometer, suggested: suggested)
                DisclosureGroup("Дополнительно") {
                    if draft.odometer.value != nil {
                        Toggle("Примерный пробег", isOn: Binding(get: { draft.odometer.certainty == .approximate },
                            set: { draft.odometer.certainty = $0 ? .approximate : .exact }))
                    }
                    MaintenanceBasisNumber(title: "Моточасы, ч", value: $draft.engineHours)
                    Picker("Где выполнено", selection: $draft.provider) {
                        ForEach(MaintenanceProvider.allCases) { Text($0.title).tag($0) }
                    }
                    ServiceTextField(title: "Комментарий к записи", text: $draft.comment)
                }
            }
            Section {
                DisclosureGroup("Фото и чеки") {
                    PhotosPicker(selection: photoSelection, matching: .images) {
                        Label("Добавить фото", systemImage: "photo")
                    }
                    .disabled(pendingImport != nil || draft.attachments.count >= 8)
                    Button("Добавить файл") {
                        #if DEBUG
                        if ProcessInfo.processInfo.arguments.contains("--slow-attachment-fixture") {
                            selectAttachment(.slowPhotoFixture)
                            return
                        }
                        #endif
                        isImporting = true
                    }
                    .accessibilityIdentifier("maintenance-import-file")
                    .disabled(pendingImport != nil || draft.attachments.count >= 8)
                    ForEach(draft.attachments) { file in
                        HStack {
                            Button { preview = file } label: {
                                Label(file.filename, systemImage: file.mediaType == "application/pdf" ? "doc" : "photo")
                            }
                            Spacer()
                            Button(role: .destructive) {
                                fileToRemove = file
                                confirmsRemoval = true
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Удалить вложение")
                        }
                    }
                    Text("До 2 МиБ на файл и 8 МиБ на запись. Фото из медиатеки сохраняется как новый JPEG без исходных метаданных. Файлы из «Файлов» сохраняются с именем и метаданными.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("maintenance-attachments")
                if pendingImport != nil {
                    ProgressView("Загрузка вложения")
                        .accessibilityIdentifier("maintenance-import-progress")
                    Button("Отменить добавление") { pendingImport = nil }
                        .accessibilityIdentifier("maintenance-cancel-file")
                    #if DEBUG
                    if case .slowPhotoFixture = pendingImport?.source {
                        Button("Завершить тестовую загрузку") { allowsFixtureCompletion = true }
                            .accessibilityIdentifier("maintenance-complete-file-fixture")
                    }
                    #endif
                }
                if let fileError {
                    Text(fileError).font(.footnote).foregroundStyle(.red)
                    Button("Продолжить без нового вложения") { self.fileError = nil }
                }
            }
        }
        #if DEBUG
        .overlay(alignment: .bottomTrailing) {
            if ProcessInfo.processInfo.arguments.contains("--verify-form-telemetry") {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text(String(DriveMonitor.capturedFixtureFrames))
                        .font(.caption2).monospacedDigit()
                        .accessibilityIdentifier("maintenance-live-frame-count")
                }
            }
        }
        #endif
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.jpeg, .png, .heic, .heif, .pdf]) { result in
            switch result {
            case .success(let url): selectAttachment(.file(url))
            case .failure(let error): fileError = error.localizedDescription
            }
        }
        .task(id: pendingImport?.id) {
            guard let request = pendingImport else { return }
            do {
                let imported = try await readAttachment(request.source)
                try Task.checkCancellation()
                guard pendingImport?.id == request.id else { return }
                try addAttachment(imported)
                pendingImport = nil
            } catch {
                guard pendingImport?.id == request.id else { return }
                if !(error is CancellationError) { fileError = error.localizedDescription }
                pendingImport = nil
            }
        }
        .sheet(item: $preview) { file in
            MaintenanceAttachmentViewer(file: file)
        }
        .confirmationDialog("Удалить вложение?", isPresented: $confirmsRemoval,
                            titleVisibility: .visible, presenting: fileToRemove) { file in
            Button("Удалить", role: .destructive) { draft.attachments.removeAll { $0.id == file.id } }
            Button("Отмена", role: .cancel) {}
        }
    }

    private func selectAttachment(_ source: AttachmentImport.Source) {
        guard pendingImport == nil else { return }
        fileError = nil
        #if DEBUG
        allowsFixtureCompletion = false
        #endif
        pendingImport = AttachmentImport(source: source)
    }

    private func readAttachment(_ source: AttachmentImport.Source) async throws -> MaintenanceAttachment {
        let photo: PreparedMaintenancePhoto
        switch source {
        case .photo(let picker):
            guard let imported = try await picker.loadTransferable(type: PreparedMaintenancePhoto.self) else {
                throw MaintenanceValidationError.invalidFile
            }
            photo = imported
        case .file(let url):
            return try await MaintenanceAttachmentImporter.shared.originalFile(at: url)
        #if DEBUG
        case .slowPhotoFixture:
            while !allowsFixtureCompletion { try await Task.sleep(for: .milliseconds(100)) }
            let bytes = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4b9wBAAPvAbv3XsfSAAAAAElFTkSuQmCC")!
            photo = try await MaintenanceAttachmentImporter.shared.photo(data: bytes)
        #endif
        }
        return .init(filename: "Фото \(draft.attachments.count + 1).jpg", mediaType: "image/jpeg", data: photo.data)
    }

    private func addAttachment(_ file: MaintenanceAttachment) throws {
        guard file.data.count <= MaintenanceLedger.fileByteLimit else { throw MaintenanceValidationError.fileLimit }
        guard draft.attachments.count < 8, draft.attachmentBytes + file.data.count <= MaintenanceLedger.recordFileByteLimit else {
            throw MaintenanceValidationError.recordFileLimit
        }
        guard !file.data.isEmpty, MaintenanceLedger.allowedMedia.contains(file.mediaType) else {
            throw MaintenanceValidationError.invalidFile
        }
        draft.attachments.append(file)
        fileError = nil
    }
}

@MainActor
private struct MaintenanceWorkEditor: View {
    @Binding var work: MaintenanceWork
    let components: [MaintenanceComponent]
    let recent: [String]
    @State private var showDetails: Bool

    init(work: Binding<MaintenanceWork>, components: [MaintenanceComponent], recent: [String]) {
        _work = work
        self.components = components
        self.recent = recent
        _showDetails = State(initialValue: work.wrappedValue.componentID.isEmpty || work.wrappedValue.inspection != nil)
    }

    var body: some View {
        DisclosureGroup(isExpanded: $showDetails) {
            MaintenanceComponentField(selection: $work.componentID, components: components, recent: recent)
            Picker("Вид работы", selection: $work.operation) {
                ForEach(MaintenanceOperation.allCases) { Text($0.title).tag($0) }
            }
            if work.operation == .replacement,
               let component = components.first(where: { $0.id == work.componentID }),
               !component.positionedParts.isEmpty {
                let positions: [MaintenancePosition] = [.all]
                    + ([.front, .rear].filter { axle in
                        component.positionedParts.count > 2
                            && component.positionedParts.contains(axle == .front ? .frontLeft : .rearLeft)
                    }) + component.positionedParts + [.unspecified]
                Picker("Что заменили", selection: Binding(get: {
                    let stored = work.servicePosition
                    return positions.contains(stored) ? stored : (stored == .front || stored == .rear ? .all : .unspecified)
                }, set: { work.position = $0 })) {
                    ForEach(positions) { Text($0.title).tag($0) }
                }
                .onChange(of: work.componentID) { _, _ in work.position = nil }
            }
            if work.inspection != nil {
                MaintenanceInspectionEditor(inspection: Binding(
                    get: { work.inspection ?? .init() }, set: { work.inspection = $0 }
                ), componentID: work.componentID)
                Button("Убрать данные осмотра", role: .destructive) { work.inspection = nil }
            } else {
                Button("Добавить измерения и осмотр") { work.inspection = .init() }
            }
            DisclosureGroup("Запчасти, расходы и комментарий") {
                MaintenanceMoneyField(title: "Стоимость работ, ₽", value: $work.laborCostMinor)
                ServiceTextField(title: "Комментарий к работе", text: $work.comment)
                ForEach($work.parts) { $part in
                    MaintenancePartEditor(part: $part)
                }
                .onDelete { work.parts.remove(atOffsets: $0) }
                Button("Добавить запчасть или жидкость") { work.parts.append(.init()) }
                    .disabled(work.parts.count >= 32)
            }
        } label: {
            Text(components.first { $0.id == work.componentID }?.title ?? "Новая работа").font(.headline)
        }
    }
}

private struct MaintenancePartEditor: View {
    @Binding var part: MaintenancePart
    var body: some View {
        DisclosureGroup(part.maker.isEmpty ? "Запчасть или жидкость" : part.maker) {
            ServiceTextField(title: "Производитель", text: $part.maker)
            ServiceTextField(title: "Артикул", text: $part.partNumber)
            ServiceTextField(title: "Характеристики и допуск", text: $part.specification)
            MaintenanceNumberField(title: "Количество или объём", value: $part.quantity)
            ServiceTextField(title: "Единица измерения", text: $part.unit)
            MaintenanceMoneyField(title: "Стоимость, ₽", value: $part.costMinor)
        }
    }
}

private struct MaintenanceInspectionEditor: View {
    @Binding var inspection: MaintenanceInspection
    let componentID: String

    var body: some View {
        DisclosureGroup("Результат и измерения") {
            Picker("Место осмотра", selection: $inspection.position) {
                ForEach(MaintenancePosition.allCases) { Text($0.title).tag($0) }
            }
            Picker("Заключение осмотра", selection: $inspection.finding) {
                ForEach(MaintenanceFinding.allCases) { finding in
                    Text(finding.title)
                        .accessibilityIdentifier("inspection-finding-" + finding.rawValue)
                        .tag(finding)
                }
            }
            .pickerStyle(.inline)
            Toggle("Назначить повторный осмотр", isOn: Binding(
                get: { inspection.nextCheck != nil },
                set: { inspection.nextCheck = $0 ? (Calendar.current.date(byAdding: .day, value: 1, to: .now) ?? .now) : nil }
            ))
            if inspection.nextCheck != nil {
                DatePicker("Следующая проверка", selection: Binding(
                    get: { inspection.nextCheck ?? .now }, set: { inspection.nextCheck = $0 }
                ), displayedComponents: .date)
            }
            if componentID == "battery" || componentID.hasPrefix("tyre") {
                MaintenanceBasisDate(title: "Дата производства или установки", value: $inspection.manufactureOrInstallation)
            }
            if componentID.hasPrefix("tyre") {
                ServiceTextField(title: "Размер", text: $inspection.dimensions)
                ServiceTextField(title: "Сезон установки", text: $inspection.season)
            }
            ServiceTextField(title: "Поверхность, повреждения, результат теста", text: $inspection.condition)
            ForEach($inspection.measurements) { $measurement in
                Picker("Параметр", selection: $measurement.kind) {
                    ForEach(MaintenanceMeasurementKind.allCases) { Text($0.title).tag($0) }
                }
                MaintenanceNumberField(title: measurement.kind.title, value: Binding(
                    get: { measurement.value.isFinite ? measurement.value : nil },
                    set: { measurement.value = $0 ?? .nan }
                ))
                ServiceTextField(title: measurement.kind == .discLimitMm ? "Источник минимума" : "Оборудование или источник",
                                 text: $measurement.source)
            }
            .onDelete { inspection.measurements.remove(atOffsets: $0) }
            Button("Добавить измерение") {
                let defaults: [String: MaintenanceMeasurementKind] = [
                    "front-pads": .frictionMm, "rear-pads": .frictionMm,
                    "front-discs": .discMm, "rear-discs": .discMm, "battery": .batteryVoltage,
                    "tyres": .tyreTreadMm, "tyre-pressure": .tyrePressureKPa
                ]
                inspection.measurements.append(.init(kind: defaults[componentID] ?? .tyreTreadMm, value: .nan))
            }
            .disabled(inspection.measurements.count >= 24)
        }
    }
}

@MainActor
private struct MaintenanceAttachmentViewer: View {
    let file: MaintenanceAttachment
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if file.mediaType == "application/pdf", let document = PDFDocument(data: file.data) {
                    MaintenancePDFView(document: document)
                } else if let image = UIImage(data: file.data) {
                    ScrollView {
                        Image(uiImage: image).resizable().scaledToFit().accessibilityLabel("Фото обслуживания")
                    }
                } else {
                    ContentUnavailableView("Файл не открывается", systemImage: "doc")
                }
            }
            .navigationTitle(file.filename)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Закрыть") { dismiss() } }
        }
    }
}

@MainActor
private struct MaintenancePDFView: UIViewRepresentable {
    let document: PDFDocument
    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        return view
    }
    func updateUIView(_ uiView: PDFView, context: Context) { uiView.document = document }
}
