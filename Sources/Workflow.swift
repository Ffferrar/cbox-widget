import CryptoKit
import Foundation

struct WorkflowError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct GitHubSource: Sendable {
    let owner: String
    let repository: String
    let location: [String]
    let requestedNotebook: String?

    var remote: String { "https://github.com/\(owner)/\(repository).git" }
    var folderName: String { location.last! }
    var key: String { "\(owner.lowercased())/\(repository.lowercased())/\(location.joined(separator: "/"))" }

    init(_ input: String) throws {
        let invalid = WorkflowError("Вставь HTTPS-ссылку на папку или .ipynb на GitHub.")
        guard let url = URLComponents(string: input.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https", url.host?.lowercased() == "github.com",
              url.user == nil, url.password == nil, url.port == nil else { throw invalid }
        let parts = try url.percentEncodedPath.split(separator: "/").map { part in
            guard let value = part.removingPercentEncoding,
                  !value.contains("\\"), !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  !value.split(separator: "/", omittingEmptySubsequences: false).contains(where: {
                      $0.isEmpty || $0 == "." || $0 == ".."
                  }) else { throw invalid }
            return value
        }
        guard parts.count >= 5, ["tree", "blob"].contains(parts[2]),
              parts[0].range(of: #"^[A-Za-z0-9][A-Za-z0-9-]*$"#, options: .regularExpression) != nil,
              parts[1].range(of: #"^[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil,
              !parts[3].hasPrefix("-"),
              parts.enumerated().allSatisfy({ $0.offset == 3 || !$0.element.contains("/") })
        else { throw invalid }
        let isFile = parts[2] == "blob"
        if isFile && (parts.count < 6 || (parts.last! as NSString).pathExtension.lowercased() != "ipynb") {
            throw invalid
        }
        owner = parts[0]
        repository = parts[1]
        location = Array(parts[3..<(parts.count - (isFile ? 1 : 0))])
        requestedNotebook = isFile ? parts.last : nil
    }
}

struct Notebook: Identifiable, Hashable, Sendable {
    let file: URL
    let relativeName: String
    let selectedByDefault: Bool
    var id: String { file.path }
}

struct NotebookSelection: Sendable {
    let folder: URL
    let items: [Notebook]
}

private enum WorkflowStageError: Error {
    case cliFailed(String)
}

struct Transfer: Codable, Sendable {
    let reference: String

    var editURL: URL { URL(string: "https://www.kaggle.com/code/\(reference)/edit")! }
}

struct TransferHistory: Codable {
    var transfers: [String: Transfer] = [:]
    var pending: [String: String] = [:]
    var pendingDatasets: [String: [String]]?
    var datasets: [String: DatasetReceipt]?
}

struct DatasetReceipt: Codable, Sendable {
    let notebookPath: String
    let digest: String
    let minimumVersion: Int
}

struct DatasetFile: Identifiable, Sendable {
    let url: URL
    let path: String
    var id: String { path }
}

struct Workflow: Sendable {
    let root: URL
    let cliOverride: URL?
    private var fm: FileManager { FileManager() }
    private let git = URL(fileURLWithPath: "/usr/bin/git")
    private let stampName = ".study-relay-source"

    init(root: URL = GoalsStore.localRoot, cliOverride: URL? = nil) {
        self.root = root
        self.cliOverride = cliOverride
    }

    var defaultImportParent: URL { root.appendingPathComponent("Imports", isDirectory: true) }

    static func importParent(from input: String) throws -> URL? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return nil }
        let path = (value as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else {
            throw WorkflowError("Укажи папку на Mac: абсолютный путь или путь с ~/.")
        }
        var directory: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &directory), !directory.boolValue {
            throw WorkflowError("В качестве места сохранения нужна папка.")
        }
        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }

    func readHistory() throws -> TransferHistory {
        let url = root.appendingPathComponent("transfers.json")
        guard fm.fileExists(atPath: url.path) else {
            let legacy = root.appendingPathComponent("activity.json")
            guard fm.fileExists(atPath: legacy.path) else { return TransferHistory() }
            struct OldHistory: Decodable { let transfers: [String: Transfer] }
            return TransferHistory(transfers: try JSONDecoder().decode(OldHistory.self, from: Data(contentsOf: legacy)).transfers)
        }
        return try JSONDecoder().decode(TransferHistory.self, from: Data(contentsOf: url))
    }

    func writeHistory(_ history: TransferHistory) throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(history).write(to: root.appendingPathComponent("transfers.json"), options: .atomic)
    }

    func folder(for source: GitHubSource, parent: URL?) -> URL {
        if let parent { return parent.appendingPathComponent(source.folderName, isDirectory: true) }
        let ref = source.location[0].addingPercentEncoding(
            withAllowedCharacters: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        )!
        let repo = root.appendingPathComponent("Library").appendingPathComponent(source.owner)
            .appendingPathComponent(source.repository).appendingPathComponent(ref)
        let legacy = source.location.dropFirst().reduce(repo) { $0.appendingPathComponent($1) }
        if fm.fileExists(atPath: legacy.path) { return legacy }
        return defaultImportParent.appendingPathComponent(source.folderName, isDirectory: true)
    }

    func localNotebook(_ path: String) throws -> NotebookSelection {
        let path = (path.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else { throw WorkflowError("Укажи абсолютный путь к .ipynb или выбери файл.") }
        let file = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard file.pathExtension.lowercased() == "ipynb",
              (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw WorkflowError("По этому пути нет файла .ipynb.")
        }
        return NotebookSelection(folder: file.deletingLastPathComponent(), items: [
            Notebook(file: file, relativeName: file.lastPathComponent, selectedByDefault: true)
        ])
    }

    func importWeek(_ source: GitHubSource, parent: URL?) throws -> NotebookSelection {
        let destination = folder(for: source, parent: parent)
        let stamp = destination.appendingPathComponent(stampName)
        if fm.fileExists(atPath: destination.path) {
            let existing = try? String(contentsOf: stamp, encoding: .utf8)
            let isLegacy = parent == nil && destination != defaultImportParent.appendingPathComponent(source.folderName, isDirectory: true)
            guard existing == source.key || (existing == nil && isLegacy) else {
                throw WorkflowError("Здесь уже есть папка с таким именем. Выбери другое место импорта.")
            }
        } else {
            let temporary = try temporaryDirectory()
            defer { try? fm.removeItem(at: temporary) }
            let checkout = temporary.appendingPathComponent("checkout")
            let folder: [String]
            do {
                let (ref, path) = try resolve(source)
                folder = path
                _ = try runGit(["clone", "--no-checkout", "--depth", "1", "--filter=blob:none",
                                "--single-branch", "--branch", ref, "--", source.remote, checkout.path])
                _ = try runGit(["-C", checkout.path, "sparse-checkout", "set", "--cone", "--",
                                folder.joined(separator: "/")])
                _ = try runGit(["-C", checkout.path, "checkout", "--detach", "HEAD"])
            } catch let error as WorkflowError {
                throw error
            } catch {
                throw WorkflowError("GitHub не отдал папку. Проверь публичную ссылку, ветку и интернет.")
            }
            let downloaded = folder.reduce(checkout) { $0.appendingPathComponent($1) }
            guard (try? downloaded.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  downloaded.resolvingSymlinksInPath().pathComponents.starts(with: checkout.resolvingSymlinksInPath().pathComponents)
            else { throw WorkflowError("В этой ветке нет такой папки.") }

            let parent = destination.deletingLastPathComponent()
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            let staging = parent.appendingPathComponent(".import-\(UUID().uuidString)")
            defer { try? fm.removeItem(at: staging) }
            try fm.copyItem(at: downloaded, to: staging)
            try Data(source.key.utf8).write(to: staging.appendingPathComponent(stampName), options: .withoutOverwriting)
            do { try fm.moveItem(at: staging, to: destination) }
            catch {
                guard (try? String(contentsOf: stamp, encoding: .utf8)) == source.key else { throw error }
            }
        }
        let paths = try notebooks(in: destination)
        if let requested = source.requestedNotebook, !paths.contains(requested) {
            throw WorkflowError("В папке нет ноутбука из ссылки. Вставь ссылку на папку, чтобы выбрать другой.")
        }
        return NotebookSelection(folder: destination, items: paths.map { path in
            Notebook(file: destination.appendingPathComponent(path).resolvingSymlinksInPath(),
                     relativeName: path, selectedByDefault: source.requestedNotebook == nil || source.requestedNotebook == path)
        })
    }

    private func resolve(_ source: GitHubSource) throws -> (String, [String]) {
        if source.location.count == 2 || source.location[0].contains("/") {
            return (source.location[0], Array(source.location.dropFirst()))
        }
        let listing = try runGit(["ls-remote", "--refs", "--heads", "--tags", source.remote])
        let refs = Set(listing.split(separator: "\n").compactMap { line -> String? in
            guard let ref = line.split(separator: "\t").last else { return nil }
            if ref.hasPrefix("refs/heads/") { return String(ref.dropFirst(11)) }
            if ref.hasPrefix("refs/tags/") { return String(ref.dropFirst(10)) }
            return nil
        })
        for length in (1..<source.location.count).reversed() {
            let ref = source.location.prefix(length).joined(separator: "/")
            if refs.contains(ref) { return (ref, Array(source.location.dropFirst(length))) }
        }
        throw WorkflowError("В репозитории не найдена ветка из ссылки.")
    }

    static func slug(_ title: String) -> String {
        title.lowercased().replacingOccurrences(of: #"[^a-z0-9]+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    static func suggestedTitles(for items: [Notebook], prefix: String, folder: String) -> [String] {
        var used = Set<String>()
        return items.map { item in
            let stem = (item.relativeName as NSString).deletingPathExtension
            let joined = [prefix, folder, stem].filter { !$0.isEmpty }.joined(separator: "-")
            var base = slug(joined)
            if base.count < 6 { base = slug("notebook-" + base) }
            base = String(base.prefix(50)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            var title = base
            var version = 1
            while !used.insert(title).inserted {
                version += 1
                let suffix = "-\(version)"
                let prefix = String(base.prefix(50 - suffix.count)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
                title = prefix + suffix
            }
            return title
        }
    }

    static func kaggleTitle(_ input: String) -> String {
        let title = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.range(of: #"^[a-zA-Z0-9]+(?:[ -][a-zA-Z0-9]+)*$"#, options: .regularExpression) != nil,
           title.count <= 50 { return title }
        return slug(title)
    }

    static func validUsername(_ name: String) -> Bool {
        name.range(of: #"^[a-z0-9][a-z0-9_-]*$"#, options: .regularExpression) != nil
    }

    func lookup(_ reference: String, expecting datasets: [String] = []) throws -> Transfer? {
        let cli = try kaggleCLI()
        let temporary = try temporaryDirectory()
        defer { try? fm.removeItem(at: temporary) }
        do {
            var args = ["kernels", "pull", reference, "-p", temporary.path]
            if !datasets.isEmpty { args.append("--metadata") }
            let output = try run(cli, args)
            if try notebooks(in: temporary).count == 1 {
                if !datasets.isEmpty {
                    struct Metadata: Decodable { let dataset_sources: [String] }
                    let metadataURL = temporary.appendingPathComponent("kernel-metadata.json")
                    let metadata = try? JSONDecoder().decode(Metadata.self, from: Data(contentsOf: metadataURL))
                    let actual = Set(metadata?.dataset_sources ?? [])
                    guard Set(datasets).isSubset(of: actual) else {
                        throw WorkflowError("Ноутбук уже сохранён. Проверь подключение всех Dataset в редакторе Kaggle.")
                    }
                }
                return Transfer(reference: reference)
            }
            if Self.isMissing(output) { return nil }
        } catch WorkflowStageError.cliFailed(let output) {
            if Self.isMissing(output) { return nil }
            if Self.hasKaggleStatus(403, in: output) {
                let existing = try lookupInOwnNotebooks(reference, cli: cli)
                if existing != nil, !datasets.isEmpty {
                    throw WorkflowError("Ноутбук найден. Kaggle не дал проверить его Dataset. Открой редактор и проверь источники.")
                }
                return existing
            }
            throw Self.kaggleError(output, fallback: "Не удалось проверить имя на Kaggle. Проверь вход и интернет.")
        }
        throw WorkflowError("Kaggle не подтвердил, что имя свободно. Проверь его в браузере.")
    }

    private func lookupInOwnNotebooks(_ reference: String, cli: URL) throws -> Transfer? {
        struct ListedNotebook: Decodable { let ref: String }

        let tokenPrefix = "Next Page Token = "
        let owner = reference.split(separator: "/").first.map(String.init)
        var seenTokens = Set<String>()
        var pageToken: String?
        repeat {
            var args = ["--no-warn", "kernels", "list", "--mine", "--page-size", "100", "--format", "json(ref)"]
            if let pageToken { args += ["--page-token", pageToken] }
            let output: String
            do { output = try run(cli, args) }
            catch WorkflowStageError.cliFailed(let response) {
                if Self.hasKaggleStatus(403, in: response) {
                    throw WorkflowError("Kaggle вернул HTTP 403 при запросе списка твоих ноутбуков. Проверь доступ CLI к профилю.")
                }
                throw Self.kaggleError(response, fallback: "Не удалось получить список твоих ноутбуков в Kaggle.")
            }
            var lines = output.split(whereSeparator: \.isNewline)
            pageToken = nil
            if let first = lines.first, first.hasPrefix(tokenPrefix) {
                let token = String(first.dropFirst(tokenPrefix.count))
                guard !token.isEmpty, seenTokens.insert(token).inserted else {
                    throw WorkflowError("Kaggle повторил страницу списка. Проверить имя не удалось.")
                }
                pageToken = token
                lines.removeFirst()
            }
            let body = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if body == "Not found" { continue }
            guard let notebooks = try? JSONDecoder().decode([ListedNotebook].self, from: Data(body.utf8)) else {
                throw WorkflowError("Не удалось прочитать список ноутбуков Kaggle. Имя не проверено.")
            }
            guard notebooks.allSatisfy({ $0.ref.lowercased().split(separator: "/").first.map(String.init) == owner }) else {
                throw WorkflowError("Kaggle CLI подключён к другому профилю. Проверь имя профиля в настройках.")
            }
            if notebooks.contains(where: { $0.ref.lowercased() == reference }) { return Transfer(reference: reference) }
        } while pageToken != nil
        return nil
    }

    static func datasetReference(for notebook: String) -> String {
        let parts = notebook.split(separator: "/")
        guard parts.count == 2 else { return "" }
        let slug = parts[1]
        if slug.count <= 44 { return "\(parts[0])/\(slug)-files" }
        let suffix = SHA256.hash(data: Data(slug.utf8)).prefix(4)
            .map { String(format: "%02x", $0) }.joined()
        return "\(parts[0])/\(slug.prefix(35))-\(suffix)-files"
    }

    func datasetFiles(for notebook: Notebook, recursive: Bool) throws -> [DatasetFile] {
        let folder = notebook.file.deletingLastPathComponent().resolvingSymlinksInPath()
        let base = folder.pathComponents
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        var traversalError: Error?
        var options: FileManager.DirectoryEnumerationOptions = [.skipsHiddenFiles, .skipsPackageDescendants]
        if !recursive { options.insert(.skipsSubdirectoryDescendants) }
        guard let files = fm.enumerator(at: folder, includingPropertiesForKeys: Array(keys), options: options,
                                       errorHandler: { _, error in traversalError = error; return false }) else {
            throw WorkflowError("Не удалось прочитать папку ноутбука.")
        }
        var result: [DatasetFile] = []
        for case let file as URL in files {
            let properties = try file.resourceValues(forKeys: keys)
            if properties.isDirectory == true {
                if ["Kaggle versions", "__pycache__", "node_modules", "venv"].contains(file.lastPathComponent) {
                    files.skipDescendants()
                }
                continue
            }
            let resolved = file.resolvingSymlinksInPath()
            let components = resolved.pathComponents
            guard properties.isRegularFile == true, properties.isSymbolicLink != true,
                  components.starts(with: base),
                  !["ipynb", "pem", "key", "p12", "pfx"].contains(file.pathExtension.lowercased()),
                  !["kaggle.json", "credentials.json", "id_rsa", "id_ed25519"].contains(file.lastPathComponent.lowercased())
            else { continue }
            result.append(DatasetFile(url: resolved, path: components.dropFirst(base.count).joined(separator: "/")))
        }
        if let traversalError { throw traversalError }
        return result.sorted { $0.path < $1.path }
    }

    func submitDataset(_ files: [DatasetFile], notebook: Notebook, reference: String, title: String,
                       previous: DatasetReceipt?) async throws -> DatasetReceipt {
        let cli = try kaggleCLI()
        if let previous, previous.notebookPath != notebook.id {
            throw WorkflowError("Имя Dataset уже связано с другим ноутбуком. Выбери другое имя.")
        }
        let temporary = try temporaryDirectory()
        defer { try? fm.removeItem(at: temporary) }
        let content = temporary.appendingPathComponent("content", isDirectory: true)
        let upload = temporary.appendingPathComponent("upload", isDirectory: true)
        try fm.createDirectory(at: upload, withIntermediateDirectories: false)
        var digest = SHA256()
        for file in files {
            try Task.checkCancellation()
            let resource = try file.url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard resource.isRegularFile == true, resource.isSymbolicLink != true,
                  file.url == file.url.resolvingSymlinksInPath() else {
                throw WorkflowError("Файл изменился после предпросмотра: \(file.path)")
            }
            let staged = content.appendingPathComponent(file.path)
            try fm.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: file.url, to: staged)
            let input = try FileHandle(forReadingFrom: staged)
            defer { try? input.close() }
            var fileDigest = SHA256()
            while let chunk = try input.read(upToCount: 1_048_576), !chunk.isEmpty { fileDigest.update(data: chunk) }
            digest.update(data: Data(file.path.utf8))
            digest.update(data: [0])
            digest.update(data: Data(fileDigest.finalize()))
        }
        let fingerprint = digest.finalize().map { String(format: "%02x", $0) }.joined()
        if let previous, previous.digest == fingerprint { return previous }
        let version: Int
        if let previous {
            _ = try await waitForDataset(reference, minimumVersion: previous.minimumVersion)
            version = try currentDatasetVersion(reference, cli: cli) + 1
        } else {
            version = 1
        }
        let archive = upload.appendingPathComponent("files.zip")
        _ = try run(URL(fileURLWithPath: "/usr/bin/zip"), ["-q", "-r", archive.path, "."], directory: content)
        let name = String(title.prefix(44)).trimmingCharacters(in: .whitespacesAndNewlines) + " Files"
        let metadata: [String: Any] = ["id": reference, "title": name, "licenses": [["name": "unknown"]]]
        try JSONSerialization.data(withJSONObject: metadata)
            .write(to: upload.appendingPathComponent("dataset-metadata.json"))
        var args = ["--no-warn", "datasets", previous == nil ? "create" : "version", "-p", upload.path, "--keep-tabular"]
        if previous != nil { args += ["--message", "Files from Study Relay"] }
        let response: String
        do { response = try run(cli, args) }
        catch WorkflowStageError.cliFailed(let output) {
            throw Self.kaggleError(output, fallback: "Kaggle отклонил загрузку Dataset \(reference).",
                                   forbidden: "при отправке файлов Dataset \(reference)")
        }
        if response.localizedCaseInsensitiveContains("already in use") {
            throw WorkflowError("Dataset \(reference) уже существует. Выбери другое имя ноутбука.")
        }
        let accepted = previous == nil ? "Your private Dataset is being created." : "Dataset version is being created."
        guard response.contains(accepted) else {
            throw Self.kaggleError(response, fallback: "Kaggle не подтвердил создание Dataset \(reference).",
                                   forbidden: "при создании или обновлении Dataset \(reference)")
        }
        return DatasetReceipt(notebookPath: notebook.id, digest: fingerprint, minimumVersion: version)
    }

    func waitForDataset(_ reference: String, minimumVersion: Int, attempts: Int = 30) async throws -> Int {
        struct DatasetStatus: Decodable { let status: String }
        let cli = try kaggleCLI()
        for attempt in 0..<attempts {
            try Task.checkCancellation()
            if attempt > 0 { try await Task.sleep(for: .seconds(2)) }
            do {
                let response = try run(cli, ["--no-warn", "datasets", "status", reference, "--format", "json(status)"])
                guard let status = try? JSONDecoder().decode(DatasetStatus.self, from: Data(response.utf8)) else {
                    throw WorkflowError("Не удалось прочитать статус Dataset \(reference).")
                }
                if status.status == "ready" {
                    // Creating the dataset established version 1. Its status can be read separately from its metadata.
                    if minimumVersion == 1 { return 1 }
                    let version = try currentDatasetVersion(reference, cli: cli)
                    if version >= minimumVersion { return version }
                }
                if ["failed", "deleted"].contains(status.status) {
                    throw WorkflowError("Kaggle не смог подготовить Dataset \(reference).")
                }
            } catch WorkflowStageError.cliFailed(let output) {
                if Self.isMissing(output) { continue }
                throw Self.kaggleError(output, fallback: "Не удалось проверить статус Dataset \(reference).",
                                       forbidden: "при проверке готовности Dataset \(reference)")
            }
        }
        throw WorkflowError("Kaggle ещё готовит Dataset \(reference). Повтори отправку чуть позже.")
    }

    private func currentDatasetVersion(_ reference: String, cli: URL) throws -> Int {
        struct Version: Decodable { let current_version_number: Int }
        let fallback = "Не удалось узнать номер версии Dataset \(reference)."
        let response: String
        do {
            response = try run(cli, ["--no-warn", "datasets", "status", reference, "--format", "json(current_version_number)"])
        } catch WorkflowStageError.cliFailed(let output) {
            throw Self.kaggleError(output, fallback: fallback, forbidden: "при запросе номера версии Dataset \(reference)")
        }
        guard let version = try? JSONDecoder().decode(Version.self, from: Data(response.utf8)),
              version.current_version_number > 0 else { throw WorkflowError(fallback) }
        return version.current_version_number
    }

    func upload(_ notebook: URL, reference: String, title: String? = nil, datasets: [String] = []) throws -> Transfer {
        let cli = try kaggleCLI()
        let temporary = try temporaryDirectory()
        defer { try? fm.removeItem(at: temporary) }
        let codeFile = "notebook.ipynb"
        let identifier = reference.split(separator: "/").last.map(String.init) ?? ""
        let displayTitle = title.flatMap { Self.slug($0) == identifier ? $0 : nil } ?? identifier
        try fm.copyItem(at: notebook, to: temporary.appendingPathComponent(codeFile))
        let metadata: [String: Any] = [
            "id": reference, "title": displayTitle,
            "code_file": codeFile, "language": "python", "kernel_type": "notebook",
            "is_private": true, "enable_gpu": false, "enable_internet": true,
            "dataset_sources": datasets
        ]
        try JSONSerialization.data(withJSONObject: metadata)
            .write(to: temporary.appendingPathComponent("kernel-metadata.json"))
        let response: String
        do {
            response = try run(cli, ["kernels", "push", "-p", temporary.path, "--no-run"])
        } catch WorkflowStageError.cliFailed(let output) {
            throw Self.kaggleError(output, fallback: "Kaggle не подтвердил загрузку. Проверь сохранённую ссылку.",
                                   forbidden: "при сохранении ноутбука")
        }
        if response.localizedCaseInsensitiveContains("not valid dataset sources") {
            throw WorkflowError("Kaggle не подключил один или несколько Dataset. Проверь источники в редакторе.")
        }
        let line = response.split(separator: "\n").first {
            $0.contains("successfully saved without running.") && $0.contains("See ")
        }
        guard let address = line?.components(separatedBy: "See ").last?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: address, relativeTo: URL(string: "https://www.kaggle.com")!)?.absoluteURL,
              url.scheme == "https", ["www.kaggle.com", "kaggle.com"].contains(url.host ?? ""),
              url.user == nil, url.password == nil, url.port == nil else {
            throw Self.kaggleError(response, fallback: "Kaggle не подтвердил загрузку. Проверь сохранённую ссылку.")
        }
        let parts = url.path.split(separator: "/")
        guard parts.count >= 3, parts[0] == "code", "\(parts[1])/\(parts[2])".lowercased() == reference else {
            throw WorkflowError("Kaggle вернул другую ссылку. Проверь ноутбук в «Your Work».")
        }
        return Transfer(reference: reference)
    }

    func download(_ transfer: Transfer, nextTo notebook: URL) throws -> URL {
        let cli = try kaggleCLI()
        let temporary = try temporaryDirectory()
        defer { try? fm.removeItem(at: temporary) }
        do {
            _ = try run(cli, ["kernels", "pull", transfer.reference, "-p", temporary.path])
        } catch WorkflowStageError.cliFailed(let output) {
            throw Self.kaggleError(output, fallback: "Не удалось загрузить сохранённую версию.")
        }
        let files = try notebooks(in: temporary)
        guard files.count == 1 else { throw WorkflowError("Kaggle не вернул .ipynb. Сделай Quick Save и повтори.") }
        let archive = notebook.deletingLastPathComponent().appendingPathComponent("Kaggle versions")
        try fm.createDirectory(at: archive, withIntermediateDirectories: true)
        let stamp = Date.now.formatted(.iso8601).replacingOccurrences(of: ":", with: "-")
        let name = notebook.deletingPathExtension().lastPathComponent
        let target = archive.appendingPathComponent("\(name)-\(stamp)-\(UUID().uuidString.prefix(6)).ipynb")
        try Data(contentsOf: temporary.appendingPathComponent(files[0])).write(to: target, options: .atomic)
        return target
    }

    var kaggleInstalled: Bool { (try? kaggleCLI()) != nil }

    func installCLI() throws {
        guard let uv = executable("uv") else {
            throw WorkflowError("Не найден uv. Установи его, затем вернись к настройке Kaggle.")
        }
        do { _ = try run(uv, ["tool", "install", "--with", "six", "kaggle==2.2.5"]) }
        catch { throw WorkflowError("Не удалось установить Kaggle CLI. Проверь интернет и доступность uv.") }
    }

    func connect() throws -> String {
        let cli = try kaggleCLI()
        let output: String
        do {
            output = try run(cli, ["auth", "login"])
        } catch WorkflowStageError.cliFailed(let reply) {
            guard reply.contains("already logged-in") else {
                throw WorkflowError("Вход в Kaggle не завершён. Повтори вход и подтверди его в браузере.")
            }
            output = reply
        }
        if let line = output.split(separator: "\n").first(where: {
            $0.contains("logged in as [") || $0.contains("logged-in to Kaggle as [")
        }), let start = line.firstIndex(of: "["), let end = line[start...].firstIndex(of: "]") {
            let name = line[line.index(after: start)..<end].lowercased()
            if Self.validUsername(name) { return name }
        }
        throw WorkflowError("Вход завершён. Имя профиля можно указать вручную.")
    }

    private func notebooks(in directory: URL) throws -> [String] {
        let directory = directory.resolvingSymlinksInPath()
        let base = directory.pathComponents
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
        var fileError: Error?
        guard let urls = fm.enumerator(at: directory, includingPropertiesForKeys: keys,
                                       options: [.skipsHiddenFiles], errorHandler: { _, error in
                                           fileError = error
                                           return false
                                       }) else { throw WorkflowError("Не удалось открыть папку.") }
        let results = try urls.compactMap { item -> String? in
            guard let url = item as? URL, url.pathExtension.lowercased() == "ipynb" else { return nil }
            let props = try url.resourceValues(forKeys: Set(keys))
            guard props.isRegularFile == true, props.isSymbolicLink == false else { return nil }
            let components = url.resolvingSymlinksInPath().pathComponents
            let relative = components.dropFirst(base.count)
            guard components.starts(with: base), !relative.contains("Kaggle versions") else { return nil }
            return relative.joined(separator: "/")
        }
        if let fileError { throw fileError }
        return results.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private func temporaryDirectory() throws -> URL {
        let url = fm.temporaryDirectory.appendingPathComponent("study-relay-\(UUID().uuidString)")
        try fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return url
    }

    private func executable(_ name: String) -> URL? {
        let user = fm.homeDirectoryForCurrentUser
        let directories = [user.appendingPathComponent(".local/bin").path, "/opt/homebrew/bin", "/usr/local/bin"]
            + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
                .filter { $0.hasPrefix("/") }.map(String.init)
        return directories.map { URL(fileURLWithPath: $0).appendingPathComponent(name) }
            .first { fm.isExecutableFile(atPath: $0.path) }
    }

    private func kaggleCLI() throws -> URL {
        guard let cli = cliOverride ?? executable("kaggle") else {
            throw WorkflowError("Установи Kaggle CLI в настройках приложения.")
        }
        return cli
    }

    private static func isMissing(_ output: String) -> Bool {
        output.range(of: #"(?i)\b404\b[^\n]*(error|not found)|(?:error|not found)[^\n]*\b404\b"#,
                     options: .regularExpression) != nil
    }

    private static func hasKaggleStatus(_ code: Int, in output: String) -> Bool {
        output.range(of: "\\b\(code)\\b[^\\n]*(?:client error|forbidden|unauthorized)|(?:status|code)[\\s:=]+\(code)\\b",
                     options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func kaggleError(_ output: String, fallback: String, forbidden: String? = nil) -> WorkflowError {
        if output.contains("unrecognized arguments: --no-run") {
            return WorkflowError("Обнови Kaggle CLI до версии 2.2.5 или новее.")
        }
        let lower = output.lowercased()
        if ["failed to resolve", "nameresolutionerror", "nodename nor servname", "name resolution",
            "network is unreachable", "connecttimeout", "connection refused", "connection timed out"]
            .contains(where: lower.contains) {
            return WorkflowError("Не удалось связаться с Kaggle. Проверь подключение к интернету и повтори.")
        }
        if Self.hasKaggleStatus(403, in: output) {
            if let forbidden { return WorkflowError("Kaggle вернул HTTP 403 \(forbidden).") }
            return WorkflowError("Kaggle вернул HTTP 403 и отказал в доступе к операции. Проверь разрешения профиля.")
        }
        if Self.hasKaggleStatus(401, in: output) ||
            ["unauthenticated", "login", "authenticate", "unauthorized"].contains(where: lower.contains) {
            return WorkflowError("Kaggle отклонил авторизацию (HTTP 401 или нет активной сессии CLI). Войди через настройки.")
        }
        return WorkflowError(fallback)
    }

    private func runGit(_ args: [String]) throws -> String {
        try run(git, ["-c", "core.hooksPath=/dev/null"] + args, git: true)
    }

    private func run(_ executable: URL, _ args: [String], git: Bool = false, directory: URL? = nil) throws -> String {
        let process = Process()
        process.executableURL = executable
        process.arguments = args
        process.currentDirectoryURL = directory
        var environment = ProcessInfo.processInfo.environment
        if git {
            environment["GIT_TERMINAL_PROMPT"] = "0"
            environment["GIT_HTTP_LOW_SPEED_LIMIT"] = "100"
            environment["GIT_HTTP_LOW_SPEED_TIME"] = "30"
        }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else { throw WorkflowStageError.cliFailed(output) }
        return output
    }
}
