import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import WidgetKit

private struct NotebookRow: Identifiable {
    let notebook: Notebook
    var selected: Bool
    var title: String
    var message: String?
    var id: String { notebook.id }
}

private struct DatasetPreviewRequest: Equatable {
    let notebooks: [Notebook]
    let recursive: Bool
}

private struct NotebookUploadPlan {
    let row: NotebookRow
    let key: String
    let reference: String
    let title: String
    let files: [DatasetFile]
    var datasetReference: String { Workflow.datasetReference(for: reference) }
}

struct NotebookView: View {
    var focusRequest: UUID?
    private let workflow = Workflow()
    @AppStorage("kaggleUsername") private var username = ""
    @AppStorage("importParent") private var defaultParent = ""
    @AppStorage("kagglePrefix") private var prefix = ""
    @AppStorage("githubLink") private var input = ""
    @State private var parentOverride: String?
    @State private var rows: [NotebookRow] = []
    @State private var history = TransferHistory()
    @State private var loaded = false
    @State private var folder: URL?
    @State private var busy = false
    @State private var status = ""
    @State private var progress: Double?
    @State private var error: String?
    @State private var latestUpload: Transfer?
    @State private var saved: URL?
    @State private var recursive = false
    @State private var preview: (DatasetPreviewRequest, [String: [DatasetFile]])?
    @State private var previewError: String?
    @FocusState private var sourceFocused: Bool
    @FocusState private var destinationFocused: Bool

    private var profile: String { username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    private var parentText: String { parentOverride ?? defaultParent }
    private var remote: GitHubSource? { try? GitHubSource(input) }
    private var nextRows: [NotebookRow] { rows.filter { $0.selected && history.transfers[key($0)] == nil } }
    private var previewRequest: DatasetPreviewRequest {
        DatasetPreviewRequest(notebooks: rows.map(\.notebook), recursive: recursive)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Ноутбуки").font(.largeTitle.weight(.semibold))
                Spacer()
                SettingsLink { Label("Настройка Kaggle", systemImage: "gearshape") }
            }
            if !Workflow.validUsername(profile) {
                HStack(spacing: 10) {
                    Image(systemName: "person.crop.circle")
                        .font(.title3).foregroundStyle(.secondary)
                    Text("Подключи аккаунт, чтобы отправлять ноутбуки в Kaggle.")
                    Spacer(minLength: 0)
                    SettingsLink { Text("Подключить") }
                }
                .padding(12)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
            source
            if !status.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        if busy && progress == nil { ProgressView().controlSize(.small) }
                        Text(status)
                        if let latestUpload {
                            Spacer(minLength: 0)
                            Link("Открыть в Kaggle", destination: latestUpload.editURL)
                        }
                    }
                    if let progress { ProgressView(value: progress) }
                }
                .font(.subheadline)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.subheadline).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if let folder {
                results(folder)
            } else {
                Spacer()
            }
        }
        .padding(24)
        .task {
            do {
                history = try workflow.readHistory()
                loaded = true
                if focusRequest != nil { sourceFocused = true }
            } catch { self.error = "Не удалось открыть журнал Kaggle. \(error.localizedDescription)" }
        }
        .onChange(of: focusRequest) { _, request in
            if request != nil, loaded, !busy { sourceFocused = true }
        }
        .task(id: previewRequest) { await prepareDatasetPreview(previewRequest) }
    }

    private var source: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField("Ссылка GitHub или путь к .ipynb", text: $input)
                    .textFieldStyle(.roundedBorder)
                    .focused($sourceFocused)
                    .onSubmit {
                        if remote == nil { prepare() } else { destinationFocused = true }
                    }
                    .accessibilityLabel("Источник ноутбука")
                Button {
                    if let file = choose(isFolder: false) { input = file.path }
                } label: { Text("Выбрать файл…") }
                if remote == nil {
                    Button("Проверить", action: prepare)
                        .buttonStyle(.borderedProminent)
                        .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            if let remote {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Куда сохранить папку GitHub").font(.subheadline.weight(.medium))
                    HStack {
                        TextField("Папка на Mac", text: Binding(get: { parentText }, set: { parentOverride = $0 }),
                                  prompt: Text(workflow.defaultImportParent.path))
                            .textFieldStyle(.roundedBorder)
                            .focused($destinationFocused)
                            .onSubmit(prepare)
                        Button("Выбрать папку…") {
                            let startingFolder = try? Workflow.importParent(from: parentText)
                            if let folder = choose(isFolder: true, startingAt: startingFolder) {
                                parentOverride = folder.path
                            }
                        }
                    }
                    switch Result(catching: { try Workflow.importParent(from: parentText) }) {
                    case .success(let parent):
                        let destination = workflow.folder(for: remote, parent: parent).path
                        HStack(spacing: 8) {
                            Text("Сохранится в \(destination)")
                                .font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                                .help(destination)
                            Spacer(minLength: 0)
                            Button("Импортировать", action: prepare).buttonStyle(.borderedProminent)
                        }
                    case .failure(let error):
                        Text(error.localizedDescription).font(.caption).foregroundStyle(.orange)
                    }
                }
            }
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .disabled(busy || !loaded)
        .onChange(of: input) { _, _ in resetRows() }
        .onChange(of: parentOverride) { _, _ in resetRows() }
        .onChange(of: defaultParent) { _, _ in if parentOverride == nil { resetRows() } }
    }

    private func results(_ folder: URL) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Ноутбуки (\(rows.count))").font(.headline)
                Spacer()
                Button("Показать в Finder", systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([folder])
                }.buttonStyle(.borderless)
            }
            if rows.isEmpty {
                Text("Папка сохранена. Файлов .ipynb в ней и подпапках нет.")
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                Toggle("Включить подпапки в Dataset", isOn: $recursive)
                    .toggleStyle(.checkbox).disabled(busy)
                if let previewError {
                    Text(previewError).font(.caption).foregroundStyle(.orange)
                } else if preview?.0 != previewRequest {
                    ProgressView("Проверяю файлы рядом с ноутбуками…")
                        .controlSize(.small).font(.caption)
                }
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach($rows) { $row in
                            notebookRow($row)
                            if row.id != rows.last?.id { Divider() }
                        }
                    }
                    .padding(.horizontal, 12)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
                HStack {
                    if let saved {
                        Button("Показать сохранённую версию") {
                            NSWorkspace.shared.activateFileViewerSelecting([saved])
                        }.buttonStyle(.link)
                    }
                    Spacer()
                    Button("Загрузить выбранные (\(nextRows.count))", action: upload)
                        .buttonStyle(.borderedProminent)
                        .disabled(busy || nextRows.isEmpty || !loaded || preview?.0 != previewRequest)
                }
            }
        }
    }

    private func notebookRow(_ value: Binding<NotebookRow>) -> some View {
        let row = value.wrappedValue
        let key = key(row)
        let transfer = history.transfers[key]
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 9) {
                if transfer == nil {
                    Toggle(isOn: value.selected) {
                        Text(row.notebook.relativeName).lineLimit(1).truncationMode(.middle)
                            .help(row.notebook.relativeName)
                    }
                        .toggleStyle(.checkbox)
                        .disabled(busy)
                } else {
                    Label(row.notebook.relativeName, systemImage: "checkmark.circle")
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if let transfer {
                    Link(destination: transfer.editURL) {
                        Label("Открыть в Kaggle", systemImage: "arrow.up.right")
                    }
                    Button {
                        download(row, transfer: transfer)
                    } label: { Image(systemName: "arrow.down.to.line") }
                    .help("Сохранить версию на Mac")
                    .accessibilityLabel("Сохранить версию на Mac")
                    .disabled(busy)
                }
            }
            if transfer == nil {
                if let pending = history.pending[key] {
                    Link("Проверить отправку в Kaggle", destination: Transfer(reference: pending).editURL)
                        .font(.caption)
                } else {
                    HStack(spacing: 8) {
                        Text("Имя в Kaggle").font(.caption).foregroundStyle(.secondary)
                        TextField("Имя в Kaggle", text: value.title)
                            .textFieldStyle(.roundedBorder)
                            .disabled(busy || !row.selected)
                            .accessibilityLabel("Имя в Kaggle для \(row.notebook.relativeName)")
                    }
                    let slug = Workflow.slug(row.title)
                    if row.selected, !slug.isEmpty, slug != row.title {
                        Text("Имя в ссылке: \(slug)").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                if row.selected, preview?.0 == previewRequest, let files = preview?.1[row.id] {
                    let reference = history.pending[key] ?? "\(profile)/\(Workflow.slug(row.title))"
                    if files.isEmpty {
                        Text("Вспомогательных файлов нет").font(.caption).foregroundStyle(.secondary)
                    } else {
                        let name = Workflow.datasetReference(for: reference)
                        DisclosureGroup("\(name.isEmpty ? "Dataset" : name) · файлов: \(files.count)") {
                            LazyVStack(alignment: .leading, spacing: 2) {
                                ForEach(files) { file in
                                    Text(file.path).lineLimit(1).truncationMode(.middle).help(file.path)
                                }
                            }
                            .padding(.leading, 14)
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if let message = row.message { Text(message).font(.caption).foregroundStyle(.secondary) }
        }
        .padding(.vertical, 9)
    }

    private func key(_ row: NotebookRow) -> String { profile + ":" + row.notebook.id }

    private func prepareDatasetPreview(_ request: DatasetPreviewRequest) async {
        preview = nil
        previewError = nil
        guard !request.notebooks.isEmpty else { return }
        do {
            let files = try await Task.detached { [workflow] in
                try Dictionary(uniqueKeysWithValues: request.notebooks.map { notebook in
                    (notebook.id, try workflow.datasetFiles(for: notebook, recursive: request.recursive))
                })
            }.value
            if !Task.isCancelled { preview = (request, files) }
        } catch {
            if !Task.isCancelled { previewError = error.localizedDescription }
        }
    }

    private func resetRows() {
        guard !busy else { return }
        rows = []
        folder = nil
        error = nil
        status = ""
        progress = nil
        latestUpload = nil
        saved = nil
    }

    private func prepare() {
        guard !busy, loaded else { return }
        resetRows()
        let input = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let remote = remote
        let parent: URL?
        do {
            parent = remote == nil ? nil : try Workflow.importParent(from: parentText)
        } catch {
            self.error = error.localizedDescription
            return
        }
        let prefix = prefix
        busy = true
        status = remote == nil ? "Проверяю файл…" : "Импортирую папку с GitHub…"
        Task {
            defer { busy = false }
            do {
                let selection = try await Task.detached { [workflow] in
                    if let remote { return try workflow.importWeek(remote, parent: parent) }
                    if input.hasPrefix("/") || input.hasPrefix("~/") { return try workflow.localNotebook(input) }
                    throw WorkflowError("Укажи ссылку GitHub или путь к .ipynb на Mac.")
                }.value
                folder = selection.folder
                if remote != nil, let parent { defaultParent = parent.path }
                let titles = Workflow.suggestedTitles(for: selection.items, prefix: prefix, folder: remote?.folderName ?? "")
                rows = zip(selection.items, titles).map { item, title in
                    NotebookRow(notebook: item, selected: item.selectedByDefault, title: title)
                }
                if remote == nil {
                    status = "Файл готов к отправке"
                } else {
                    status = selection.items.isEmpty ? "" : "Папка на Mac · проверь имена перед отправкой"
                }
            } catch {
                status = ""
                self.error = error.localizedDescription
            }
        }
    }

    private func upload() {
        guard !busy, !nextRows.isEmpty, let (request, files) = preview, request == previewRequest else { return }
        let profile = profile
        guard Workflow.validUsername(profile) else {
            error = "Подключи аккаунт Kaggle в настройках."
            return
        }
        let plans = nextRows.map { row in
            let key = key(row)
            return NotebookUploadPlan(row: row, key: key,
                                      reference: history.pending[key] ?? "\(profile)/\(Workflow.slug(row.title))",
                                      title: Workflow.kaggleTitle(row.title), files: files[row.id] ?? [])
        }
        let references = plans.map(\.reference)
        let datasetReferences = plans.filter { !$0.files.isEmpty }.map(\.datasetReference)
        guard Set(references).count == references.count, references.allSatisfy({
            let title = $0.split(separator: "/").last.map(String.init) ?? ""
            return (6...50).contains(title.count) && $0.hasPrefix(profile + "/")
        }), Set(datasetReferences).count == datasetReferences.count else {
            error = "Укажи разные имена длиной 6–50 символов. Используй латиницу, цифры и дефисы."
            return
        }
        error = nil
        latestUpload = nil
        saved = nil
        busy = true
        progress = nil
        Task {
            var uploaded = 0
            var firstFailure: String?
            var lastTransfer: Transfer?
            defer {
                progress = nil
                busy = false
            }
            let existing: [String: Transfer]
            let attached: [String]
            do {
                existing = try await checkNotebookNames(plans)
                attached = try await prepareDatasets(plans, skipping: Set(existing.keys))
                var prepared = history
                prepared.pendingDatasets = prepared.pendingDatasets ?? [:]
                for plan in plans where existing[plan.key] == nil { prepared.pendingDatasets?[plan.key] = attached }
                try workflow.writeHistory(prepared)
                history = prepared
            } catch {
                status = ""
                self.error = error.localizedDescription
                return
            }
            progress = 0
            for (index, plan) in plans.enumerated() {
                let (row, lookup, reference, title) = (plan.row, plan.key, plan.reference, plan.title)
                let item = index + 1
                updateRow(row.id, message: nil)
                do {
                    let transfer: Transfer
                    if let saved = existing[lookup] {
                        transfer = saved
                    } else {
                        var pending = history
                        pending.pending[lookup] = reference
                        try workflow.writeHistory(pending)
                        history = pending
                        status = "Kaggle · \(item) из \(plans.count) · сохраняю приватную версию"
                        transfer = try await Task.detached { [workflow] in
                            try workflow.upload(row.notebook.file, reference: reference, title: title, datasets: attached)
                        }.value
                    }
                    var completed = history
                    completed.transfers[lookup] = transfer
                    completed.pending.removeValue(forKey: lookup)
                    completed.pendingDatasets?.removeValue(forKey: lookup)
                    try workflow.writeHistory(completed)
                    history = completed
                    uploaded += 1
                    lastTransfer = transfer
                } catch {
                    let reason = error.localizedDescription
                    if firstFailure == nil { firstFailure = "\(row.notebook.relativeName) — \(reason)" }
                    if plans.count > 1 { updateRow(row.id, message: reason) }
                }
                progress = Double(item) / Double(plans.count)
            }
            if uploaded == 0 {
                status = ""
                error = "Не удалось загрузить. \(firstFailure ?? "")"
            } else {
                status = "В Kaggle загружено \(uploaded) из \(plans.count)"
                if uploaded == 1 { latestUpload = lastTransfer }
                error = firstFailure
            }
        }
    }

    private func checkNotebookNames(_ plans: [NotebookUploadPlan]) async throws -> [String: Transfer] {
        var existing: [String: Transfer] = [:]
        for plan in plans {
            status = "Kaggle · проверяю имя \(plan.title)"
            let expected = history.pendingDatasets?[plan.key] ?? []
            let transfer = try await Task.detached { [workflow] in
                try workflow.lookup(plan.reference, expecting: expected)
            }.value
            if let transfer {
                guard history.pending[plan.key] != nil else {
                    throw WorkflowError("Имя «\(plan.title)» уже занято в Kaggle. Выбери другое.")
                }
                existing[plan.key] = transfer
            }
        }
        return existing
    }

    private func prepareDatasets(_ plans: [NotebookUploadPlan], skipping: Set<String>) async throws -> [String] {
        var attached: [String: String] = [:]
        for plan in plans {
            for source in history.pendingDatasets?[plan.key] ?? [] {
                attached[source.split(separator: "/").prefix(2).joined(separator: "/")] = source
            }
        }
        for plan in plans where !plan.files.isEmpty && !skipping.contains(plan.key) {
            let reference = plan.datasetReference
            let previous = history.datasets?[reference]
            status = "Kaggle · готовлю файлы для \(plan.title)"
            let receipt = try await Task.detached { [workflow] in
                try await workflow.submitDataset(plan.files, notebook: plan.row.notebook, reference: reference,
                                                 title: plan.title, previous: previous)
            }.value
            var updated = history
            updated.datasets = updated.datasets ?? [:]
            updated.datasets?[reference] = receipt
            try workflow.writeHistory(updated)
            history = updated
            status = "Kaggle · жду готовности Dataset \(reference)"
            _ = try await Task.detached { [workflow] in
                try await workflow.waitForDataset(reference, minimumVersion: receipt.minimumVersion)
            }.value
            attached[reference] = "\(reference)/\(receipt.minimumVersion)"
        }
        return attached.values.sorted()
    }

    private func updateRow(_ id: String, message: String?) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[index].message = message
    }

    private func download(_ row: NotebookRow, transfer: Transfer) {
        busy = true
        latestUpload = nil
        saved = nil
        error = nil
        progress = nil
        status = "Скачиваю сохранённую версию…"
        Task {
            defer { busy = false }
            do {
                saved = try await Task.detached { [workflow] in
                    try workflow.download(transfer, nextTo: row.notebook.file)
                }.value
                status = "Версия сохранена рядом с исходником"
            } catch {
                status = ""
                self.error = error.localizedDescription
            }
        }
    }
}

struct RelaySettings: View {
    private let workflow = Workflow()
    @AppStorage("kaggleUsername") private var username = ""
    @AppStorage("kaggleLastLogin") private var lastLogin = ""
    @AppStorage("importParent") private var parent = ""
    @AppStorage("kagglePrefix") private var prefix = ""
    @State private var installing = false
    @State private var connecting = false
    @State private var cliReady = false
    @State private var message = ""
    @State private var background = WidgetBackground.daily
    @State private var backgroundError: String?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Form {
            Section("Подключение Kaggle") {
                setupStep(
                    cliReady ? "Kaggle CLI установлен" : "Установи Kaggle CLI",
                    detail: "Помощник отправляет ноутбуки из Study Relay в твой аккаунт.",
                    symbol: cliReady ? "checkmark.circle.fill" : "1.circle"
                ) {
                    if !cliReady {
                        Button("Установить", action: install).disabled(installing || connecting)
                    }
                }
                setupStep(
                    lastLogin.isEmpty ? "Войди в Kaggle" : "Последний вход · \(lastLogin)",
                    detail: "Подтверди вход в браузере и вернись сюда. Имя профиля заполнится автоматически.",
                    symbol: lastLogin.isEmpty ? "2.circle" : "checkmark.circle.fill"
                ) {
                    Button("Войти в браузере", action: connect)
                        .disabled(!cliReady || installing || connecting)
                }
                if !message.isEmpty {
                    HStack(spacing: 8) {
                        if installing || connecting { ProgressView().controlSize(.small) }
                        Text(message).foregroundStyle(.secondary)
                    }
                }
            }
            Section("Параметры загрузки") {
                TextField("Имя профиля", text: $username, prompt: Text("Имя из адреса страницы Kaggle"))
                    .disabled(connecting)
                TextField("Префикс имён", text: $prefix, prompt: Text("Необязательно"))
                Text("После входа открой «Ноутбуки», импортируй файл и нажми «Загрузить выбранные». GPU выбирается в редакторе Kaggle.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("Импорт GitHub") {
                Text(parent.isEmpty ? workflow.defaultImportParent.path : parent)
                    .textSelection(.enabled).font(.caption)
                HStack {
                    Button("Выбрать папку…") {
                        if let result = choose(isFolder: true) { parent = result.path }
                    }
                    if !parent.isEmpty { Button("По умолчанию") { parent = "" } }
                }
            }
            Section("Фон виджета") {
                Picker("Фон", selection: Binding(get: { background }, set: { value in selectBackground(value) })) {
                    ForEach(WidgetBackground.allCases, id: \.self) { value in
                        Text(value.title).tag(value)
                    }
                }
                Button("Выбрать фото…", action: selectPhoto)
                if let backgroundError {
                    Text(backgroundError).font(.caption).foregroundStyle(.orange)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 515, height: 457)
        .task {
            cliReady = workflow.kaggleInstalled
            do { background = try GoalsStore.forApp().read().background ?? .daily }
            catch { backgroundError = error.localizedDescription }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { cliReady = workflow.kaggleInstalled }
        }
    }

    private func selectBackground(_ value: WidgetBackground) {
        do {
            let store = try GoalsStore.forApp()
            if value == .photo, !FileManager.default.fileExists(atPath: store.widgetPhoto.path) {
                selectPhoto()
                return
            }
            try saveBackground(value, store: store)
        } catch { backgroundError = error.localizedDescription }
    }

    private func selectPhoto() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try makeWidgetPhoto(from: url)
            try saveBackground(.photo, store: GoalsStore.forApp(), photo: data)
        } catch { backgroundError = error.localizedDescription }
    }

    private func saveBackground(_ value: WidgetBackground, store: GoalsStore, photo: Data? = nil) throws {
        try store.migrateFromLocal()
        try store.update {
            if let photo { try photo.write(to: store.widgetPhoto, options: .atomic) }
            $0.background = value
        }
        background = value
        backgroundError = nil
        WidgetCenter.shared.reloadTimelines(ofKind: GoalsStore.widgetKind)
    }

    private func setupStep<Action: View>(_ title: String, detail: String, symbol: String,
                                         @ViewBuilder action: () -> Action) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).font(.system(size: 19)).foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 3)
            action()
        }
        .padding(.vertical, 3)
    }

    private func install() {
        installing = true
        message = "Устанавливаю Kaggle CLI…"
        Task {
            defer { installing = false }
            do {
                try await Task.detached { [workflow] in try workflow.installCLI() }.value
                cliReady = workflow.kaggleInstalled
                message = cliReady ? "Kaggle CLI установлен." : "CLI установлен в нестандартное место."
            } catch { message = error.localizedDescription }
        }
    }

    private func connect() {
        connecting = true
        message = "Подтверди вход в браузере."
        Task {
            defer { connecting = false }
            do {
                let connected = try await Task.detached { [workflow] in try workflow.connect() }.value
                username = connected
                lastLogin = connected
                message = "Подключён профиль \(username)."
            } catch { message = error.localizedDescription }
        }
    }
}

private func makeWidgetPhoto(from url: URL) throws -> Data {
    let options = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: 1_280
    ] as CFDictionary
    let data = NSMutableData()
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options),
          let output = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
    else { throw WorkflowError("Не удалось прочитать изображение. Попробуй другое фото.") }
    CGImageDestinationAddImage(output, thumbnail, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
    guard CGImageDestinationFinalize(output) else { throw WorkflowError("Не удалось подготовить фотографию для виджета.") }
    return data as Data
}

@MainActor
private func choose(isFolder: Bool, startingAt: URL? = nil) -> URL? {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = isFolder
    panel.canChooseFiles = !isFolder
    panel.canCreateDirectories = isFolder
    panel.directoryURL = startingAt
    if !isFolder, let type = UTType(filenameExtension: "ipynb") { panel.allowedContentTypes = [type] }
    return panel.runModal() == .OK ? panel.url : nil
}
