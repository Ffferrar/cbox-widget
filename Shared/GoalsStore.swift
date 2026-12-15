import Darwin
import Foundation

struct GoalStep: Codable, Identifiable, Sendable {
    var id = UUID()
    var title: String
    var completedAt: Date?
    var createdAt: Date?
    var celebrationID: UUID?
}

enum Freshness: Equatable, Sendable {
    case fresh, aging, stale

    var status: String {
        switch self {
        case .fresh: "Свежие шаги"
        case .aging: "Есть открытый шаг старше двух суток"
        case .stale: "Есть открытый шаг старше четырёх суток"
        }
    }
}

enum QuickAdd: Equatable, Sendable {
    static let event = "studyrelay://quick-add/"

    case goal
    case step(UUID)

    var url: URL {
        switch self {
        case .goal: URL(string: Self.event + "goal")!
        case .step(let goalID): URL(string: Self.event + "step/" + goalID.uuidString)!
        }
    }

    init?(url: URL) {
        guard url.scheme == "studyrelay", url.host == "quick-add" else { return nil }
        let parts = url.path.split(separator: "/")
        if parts == ["goal"] {
            self = .goal
        } else if parts.count == 2, parts[0] == "step", let goalID = UUID(uuidString: String(parts[1])) {
            self = .step(goalID)
        } else {
            return nil
        }
    }

    @discardableResult
    func add(_ title: String, to state: inout GoalsState, now: Date = .now) throws -> UUID {
        switch self {
        case .goal:
            let goal = Goal(title: title)
            state.goals.append(goal)
            return goal.id
        case .step(let goalID):
            guard let index = state.goals.firstIndex(where: { $0.id == goalID }) else {
                throw GoalsStore.StoreError.missingGoal
            }
            state.goals[index].steps.append(GoalStep(title: title, createdAt: now))
            return goalID
        }
    }
}

struct Goal: Codable, Identifiable, Sendable {
    var id = UUID()
    var title: String
    var steps: [GoalStep] = []

    var completed: Int { steps.lazy.filter { $0.completedAt != nil }.count }
    var progress: Double { steps.isEmpty ? 0 : Double(completed) / Double(steps.count) }

    func freshness(at now: Date) -> Freshness {
        guard let oldest = steps.lazy.filter({ $0.completedAt == nil }).compactMap(\.createdAt).min()
        else { return .fresh }
        let age = now.timeIntervalSince(oldest)
        if age >= 4 * 86_400 { return .stale }
        if age >= 2 * 86_400 { return .aging }
        return .fresh
    }
}

enum WidgetGoalMode: String, Codable, Sendable {
    case edit
    case confirmRemoval
}

enum WidgetBackground: String, Codable, CaseIterable, Sendable {
    case daily
    case photo
    case plain

    var title: String {
        switch self {
        case .daily: "Фото дня"
        case .photo: "Своё фото"
        case .plain: "Однотонный"
        }
    }
}

struct WidgetPage: Codable, Equatable, Sendable {
    var goalID: UUID?
    var index = 0
    var mode: WidgetGoalMode?

    func items<Item>(_ values: [Item], limit: Int) -> (rows: ArraySlice<Item>, index: Int, pages: Int) {
        let pages = max(1, (values.count + limit - 1) / limit)
        let current = min(max(index, 0), pages - 1)
        let start = current * limit
        return (values[start..<min(values.count, start + limit)], current, pages)
    }
}

struct GoalsState: Codable, Sendable {
    var goals: [Goal] = []
    var page = WidgetPage()
    var removedCompletions: [Date]?
    var background: WidgetBackground?

    func completedThisWeek(now: Date, calendar: Calendar = .current) -> Int {
        let today = calendar.startOfDay(for: now)
        // Calendar.component(.weekday) uses Sunday = 1 regardless of locale.
        let offset = (calendar.component(.weekday, from: today) + 5) % 7
        let monday = calendar.date(byAdding: .day, value: -offset, to: today) ?? today
        let active = goals.lazy.flatMap(\.steps).compactMap(\.completedAt)
        let contains: (Date) -> Bool = { $0 >= monday && $0 <= now }
        return active.filter(contains).count + (removedCompletions ?? []).lazy.filter(contains).count
    }

    @discardableResult
    mutating func recordMissingCreationDates(now: Date = .now) -> Bool {
        var changed = false
        for goalIndex in goals.indices {
            for stepIndex in goals[goalIndex].steps.indices where goals[goalIndex].steps[stepIndex].createdAt == nil {
                // Older data has no creation date. Start aging from migration.
                goals[goalIndex].steps[stepIndex].createdAt = now
                changed = true
            }
        }
        return changed
    }

    mutating func setCompletion(goalID: UUID, stepID: UUID, completed: Bool, now: Date = .now) {
        guard let goal = goals.firstIndex(where: { $0.id == goalID }),
              let step = goals[goal].steps.firstIndex(where: { $0.id == stepID }) else { return }
        if completed {
            guard goals[goal].steps[step].completedAt == nil else { return }
            goals[goal].steps[step].completedAt = now
            goals[goal].steps[step].celebrationID = UUID()
        } else {
            goals[goal].steps[step].completedAt = nil
        }
    }

    mutating func removeStep(_ stepID: UUID, from goalID: UUID) {
        guard let goal = goals.firstIndex(where: { $0.id == goalID }),
              let step = goals[goal].steps.firstIndex(where: { $0.id == stepID }) else { return }
        if let date = goals[goal].steps.remove(at: step).completedAt {
            if removedCompletions == nil { removedCompletions = [] }
            removedCompletions?.append(date)
        }
    }

    mutating func removeGoal(_ goalID: UUID) {
        guard let index = goals.firstIndex(where: { $0.id == goalID }) else { return }
        let dates = goals.remove(at: index).steps.compactMap(\.completedAt)
        if !dates.isEmpty {
            if removedCompletions == nil { removedCompletions = [] }
            removedCompletions?.append(contentsOf: dates)
        }
        if page.goalID == goalID { page = WidgetPage() }
    }

    mutating func removeFromWidget(goalID: UUID, stepID: UUID?) {
        guard page.goalID == goalID else { return }
        if let stepID, page.mode == .edit {
            removeStep(stepID, from: goalID)
        } else if stepID == nil, page.mode == .confirmRemoval {
            removeGoal(goalID)
        }
    }
}

struct GoalsStore: Sendable {
    static let widgetKind = "StudyRelay.Goals"
    static let localRoot = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Study Relay", isDirectory: true)

    let directory: URL
    var widgetPhoto: URL { directory.appendingPathComponent("widget-photo.jpg") }

    static func shared() throws -> GoalsStore {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "StudyRelayGroup") as? String,
              !group.isEmpty,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
        else { throw StoreError.groupUnavailable }
        return GoalsStore(directory: container.appendingPathComponent("Study Relay", isDirectory: true))
    }

    static func forApp() throws -> GoalsStore {
        // A personal development build can run the app before a signing team is configured.
        guard let group = Bundle.main.object(forInfoDictionaryKey: "StudyRelayGroup") as? String,
              !group.isEmpty else { return GoalsStore(directory: localRoot) }
        return try shared()
    }

    func read() throws -> GoalsState {
        try load()
    }

    @discardableResult
    func update(_ change: (inout GoalsState) throws -> Void) throws -> GoalsState {
        try withLock {
            var state = try load()
            try change(&state)
            state.recordMissingCreationDates()
            try save(state)
            return state
        }
    }

    func migrateFromLocal() throws {
        try withLock {
            if let data = try readIfPresent(stateURL) {
                var existing = try JSONDecoder().decode(GoalsState.self, from: data)
                if existing.recordMissingCreationDates() { try save(existing) }
                return
            }
            // Keep the 1.x document and the unsigned build's state as recovery copies.
            let local = GoalsStore(directory: Self.localRoot)
            if directory != local.directory, let data = try readIfPresent(local.stateURL) {
                var existing = try JSONDecoder().decode(GoalsState.self, from: data)
                existing.recordMissingCreationDates()
                try save(existing)
                return
            }
            struct OldActivity: Decodable { let goals: [Goal] }
            if let data = try readIfPresent(Self.localRoot.appendingPathComponent("activity.json")) {
                let goals = try JSONDecoder().decode(OldActivity.self, from: data).goals
                var existing = GoalsState(goals: goals)
                existing.recordMissingCreationDates()
                try save(existing)
            }
        }
    }

    private var stateURL: URL { directory.appendingPathComponent("goals.json") }

    private func load() throws -> GoalsState {
        guard let data = try readIfPresent(stateURL) else { return GoalsState() }
        return try JSONDecoder().decode(GoalsState.self, from: data)
    }

    private func save(_ state: GoalsState) throws {
        try JSONEncoder().encode(state).write(to: stateURL, options: .atomic)
    }

    private func readIfPresent(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    private func withLock<Value>(_ body: () throws -> Value) throws -> Value {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lock = directory.appendingPathComponent("goals.lock")
        let descriptor = open(lock.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw StoreError.lockUnavailable }
        defer { close(descriptor) }
        while flock(descriptor, LOCK_EX) != 0 {
            if errno != EINTR { throw StoreError.lockUnavailable }
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    enum StoreError: LocalizedError {
        case groupUnavailable, lockUnavailable, missingGoal

        var errorDescription: String? {
            switch self {
            case .groupUnavailable: "Общий контейнер виджета недоступен. Проверь подпись приложения."
            case .lockUnavailable: "Не удалось открыть хранилище целей для записи."
            case .missingGoal: "Цель больше недоступна."
            }
        }
    }
}
