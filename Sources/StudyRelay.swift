import AppKit
import SwiftUI
import WidgetKit

private let mainRoutes: Set<String> = ["studyrelay://goals"]
private let notebooksRoute = "studyrelay://notebooks/import"
private let notebooksWindowID = "notebooks"
private let quickAddWindowID = "quick-add"
private let quickAddSaved = Notification.Name("StudyRelay.QuickAddSaved")

@main
struct StudyRelay: App {
    var body: some Scene {
        Window("cbox widget", id: "main") {
            RelayView()
                .handlesExternalEvents(preferring: mainRoutes, allowing: mainRoutes)
        }
        .defaultSize(width: 720, height: 565)
        .handlesExternalEvents(matching: mainRoutes)

        quickAddWindow

        Window("Загрузка в Kaggle", id: notebooksWindowID) {
            NotebookWindow()
                .handlesExternalEvents(preferring: [notebooksRoute], allowing: [notebooksRoute])
        }
        .defaultSize(width: 590, height: 515)
        .defaultPosition(.center)
        .handlesExternalEvents(matching: [notebooksRoute])

        Settings { RelaySettings() }
    }

    private var quickAddWindow: some Scene {
        Window("Быстро добавить", id: quickAddWindowID) {
            QuickAddView()
                .handlesExternalEvents(preferring: [QuickAdd.event], allowing: [QuickAdd.event])
        }
        .defaultPosition(.center)
        .windowResizability(.contentSize)
        .handlesExternalEvents(matching: [QuickAdd.event])
    }
}

private struct NotebookWindow: View {
    @State private var focusRequest = UUID()
    @State private var widgetRequest: WidgetWindowPlacement.Request?

    var body: some View {
        NotebookView(focusRequest: focusRequest)
            .frame(minWidth: 480, minHeight: 420)
            .background { WidgetWindowPlacement(request: widgetRequest) }
            .onOpenURL { url in
                guard url.absoluteString == notebooksRoute else { return }
                widgetRequest = WidgetWindowPlacement.Request()
                focusRequest = UUID()
            }
    }
}

private struct WidgetWindowPlacement: NSViewRepresentable {
    struct Request: Equatable {
        let id = UUID()
        let pointer = NSEvent.mouseLocation
    }

    var request: Request?

    func makeNSView(context: Context) -> Anchor { Anchor() }

    func updateNSView(_ view: Anchor, context: Context) { view.request = request }

    final class Anchor: NSView {
        var request: Request? {
            didSet { schedulePresentation() }
        }

        private var shown: UUID?
        private var previousLevel: NSWindow.Level?
        private var previousBehavior: NSWindow.CollectionBehavior?

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow !== window { restoreWindow() }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            schedulePresentation()
        }

        private func schedulePresentation() {
            guard let request, shown != request.id, window != nil else { return }
            Task { @MainActor [weak self] in self?.present(request) }
        }

        private func present(_ request: Request) {
            guard self.request == request, shown != request.id, let window,
                  let screen = NSScreen.screens.first(where: { $0.frame.contains(request.pointer) })
                      ?? window.screen ?? NSScreen.main else { return }
            shown = request.id

            if previousLevel == nil {
                previousLevel = window.level
                previousBehavior = window.collectionBehavior
                NotificationCenter.default.addObserver(
                    self, selector: #selector(windowResignedKey(_:)), name: NSWindow.didResignKeyNotification, object: window
                )
            }
            window.level = .floating
            window.collectionBehavior.remove(.canJoinAllSpaces)
            window.collectionBehavior.insert(.moveToActiveSpace)
            window.setFrameOrigin(widgetWindowOrigin(size: window.frame.size, pointer: request.pointer, within: screen.visibleFrame))
            window.makeKeyAndOrderFront(nil)
        }

        @objc private func windowResignedKey(_ notification: Notification) { restoreWindow() }

        private func restoreWindow() {
            guard let window, let previousLevel, let previousBehavior else { return }
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
            window.level = previousLevel
            window.collectionBehavior = previousBehavior
            self.previousLevel = nil
            self.previousBehavior = nil
        }
    }
}

private func widgetWindowOrigin(size: CGSize, pointer: CGPoint, within screen: CGRect) -> CGPoint {
    let gap: CGFloat = 14
    let above = pointer.y + gap
    let y = above + size.height <= screen.maxY ? above : pointer.y - gap - size.height
    return CGPoint(
        x: max(screen.minX, min(pointer.x - size.width / 2, screen.maxX - size.width)),
        y: max(screen.minY, min(y, screen.maxY - size.height))
    )
}

struct RelayView: View {
    @Environment(\.openWindow) private var openWindow
    @State private var requestedDraft: GoalDraft?

    var body: some View {
        NavigationSplitView {
            List {
                Label("Цели", systemImage: "checklist")
                Button {
                    openWindow(id: notebooksWindowID)
                } label: {
                    Label("Ноутбуки", systemImage: "arrow.up.document")
                }
                .buttonStyle(.plain)
            }
            .navigationTitle("cbox widget")
            .navigationSplitViewColumnWidth(min: 140, ideal: 162, max: 200)
            .safeAreaInset(edge: .bottom) {
                SettingsLink { Label("Настройки", systemImage: "gearshape") }
                    .buttonStyle(.borderless)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(13)
            }
        } detail: {
            GoalsView(requestedDraft: $requestedDraft)
                .navigationTitle("Цели")
        }
        .frame(minWidth: 620, minHeight: 450)
        .onOpenURL { url in
            guard url.scheme == "studyrelay", url.host == "goals" else { return }
            let path = url.path.split(separator: "/")
            guard path.last == "new" else { return }
            if path.count == 2, let goal = UUID(uuidString: String(path[0])) {
                requestedDraft = GoalDraft(kind: .step(goal, nil))
            } else if path.count == 1 {
                requestedDraft = GoalDraft(kind: .goal(nil))
            }
        }
    }
}

struct GoalDraft: Identifiable {
    enum Kind { case goal(UUID?), step(UUID, UUID?) }
    let id = UUID()
    let kind: Kind
    var title = ""

    var heading: String {
        switch kind {
        case .goal(nil): "Новая цель"
        case .goal: "Название цели"
        case .step(_, nil): "Новый шаг"
        case .step: "Название шага"
        }
    }
}

private struct QuickAddView: View {
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var request = QuickAdd.goal
    @State private var draft = GoalDraft(kind: .goal(nil))
    @State private var widgetRequest: WidgetWindowPlacement.Request?

    var body: some View {
        DraftEditor(draft: draft, onSave: { save(request, title: $0) }, onClose: close)
            .id(draft.id)
            .background { WidgetWindowPlacement(request: widgetRequest) }
            .onOpenURL { url in
                guard let request = QuickAdd(url: url) else { close(); return }
                widgetRequest = WidgetWindowPlacement.Request()
                self.request = request
                switch request {
                case .goal: draft = GoalDraft(kind: .goal(nil))
                case .step(let goalID): draft = GoalDraft(kind: .step(goalID, nil))
                }
            }
    }

    private func close() { dismissWindow(id: quickAddWindowID) }

    private func save(_ request: QuickAdd, title: String) -> Bool {
        do {
            let store = try GoalsStore.forApp()
            try store.migrateFromLocal()
            try store.update { try request.add(title, to: &$0) }
            NotificationCenter.default.post(name: quickAddSaved, object: nil)
            WidgetCenter.shared.reloadTimelines(ofKind: GoalsStore.widgetKind)
            return true
        } catch {
            return false
        }
    }
}

private struct GoalsView: View {
    @Binding var requestedDraft: GoalDraft?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var state = GoalsState()
    @State private var expanded: UUID?
    @State private var editor: GoalDraft?
    @State private var goalToRemove: Goal?
    @State private var error: String?
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Цели").font(.largeTitle.weight(.semibold))
                Spacer()
                Button {
                    editor = GoalDraft(kind: .goal(nil))
                } label: { Label("Новая цель", systemImage: "plus") }
                .disabled(!loaded)
            }
            if let error { Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.secondary) }
            if state.goals.isEmpty {
                ContentUnavailableView("Добавь первую цель", systemImage: "checklist",
                                       description: Text("Разбей её на короткие шаги. Прогресс виден в виджете."))
            } else {
                TimelineView(.periodic(from: .now, by: 30 * 60)) { context in
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(state.goals) { goal in
                                card(goal, now: context.date)
                                if goal.id != state.goals.last?.id { Divider() }
                            }
                        }
                        .padding(.horizontal, 14)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                    }
                }
            }
            if loaded { activity }
        }
        .padding(24)
        .task { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: quickAddSaved)) { _ in refresh() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { refresh() } }
        .onChange(of: requestedDraft?.id) { _, _ in
            if let requestedDraft {
                refresh()
                editor = requestedDraft
                self.requestedDraft = nil
            }
        }
        .sheet(item: $editor) { draft in
            DraftEditor(draft: draft) { value in saveDraft(draft.kind, title: value) }
        }
        .alert(item: $goalToRemove) { goal in
            Alert(title: Text("Удалить цель?"), message: Text("«\(goal.title)» и все её шаги будут удалены."),
                  primaryButton: .destructive(Text("Удалить")) {
                      if apply({ $0.removeGoal(goal.id) }), expanded == goal.id { expanded = nil }
                  }, secondaryButton: .cancel(Text("Отмена")))
        }
    }

    private func card(_ goal: Goal, now: Date) -> some View {
        let freshness = goal.freshness(at: now)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                    expanded = expanded == goal.id ? nil : goal.id
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: expanded == goal.id ? "chevron.down" : "chevron.right")
                        .foregroundStyle(.secondary).font(.caption.weight(.semibold)).frame(width: 13)
                    Text(goal.title).font(.headline).lineLimit(2)
                    Spacer(minLength: 8)
                    GoalMeter(value: goal.progress, tint: freshness.tint).frame(width: 66)
                    Text("\(goal.completed)/\(goal.steps.count)")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                .frame(minHeight: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(goal.title), \(goal.completed) из \(goal.steps.count). \(freshness.status)")
            .contextMenu {
                Button("Переименовать") { editor = GoalDraft(kind: .goal(goal.id), title: goal.title) }
                Button("Удалить цель", role: .destructive) { goalToRemove = goal }
            }

            if expanded == goal.id {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(goal.steps) { step in
                        let done = step.completedAt != nil
                        Button {
                            apply { $0.setCompletion(goalID: goal.id, stepID: step.id, completed: !done) }
                        } label: {
                            HStack {
                                StepMark(step: step, tint: .accentColor, size: 16)
                                Text(step.title).foregroundStyle(done ? .secondary : .primary)
                                Spacer(minLength: 0)
                            }
                            .frame(minHeight: 24)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(done ? "Вернуть в работу: \(step.title)" : "Выполнить: \(step.title)")
                        .contextMenu {
                            Button("Переименовать") {
                                editor = GoalDraft(kind: .step(goal.id, step.id), title: step.title)
                            }
                            Button("Удалить шаг", role: .destructive) {
                                apply { $0.removeStep(step.id, from: goal.id) }
                            }
                        }
                    }
                    Button {
                        editor = GoalDraft(kind: .step(goal.id, nil))
                    } label: { Label("Добавить шаг", systemImage: "plus") }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Color.accentColor)
                    .padding(.vertical, 4)
                }
                .padding(.leading, 22)
                .padding(.bottom, 8)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private var activity: some View {
        TimelineView(.periodic(from: .now, by: 300)) { context in
            let calendar = Calendar.current
            let today = calendar.startOfDay(for: context.date)
            let steps = state.goals.flatMap(\.steps)
            let dates = steps.compactMap(\.completedAt)
            let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today
            let titles = steps.filter { step in
                step.completedAt.map { calendar.isDate($0, inSameDayAs: yesterday) } ?? false
            }.map(\.title)
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Вчера").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    Text(titles.isEmpty ? "Без отметок" : titles.joined(separator: " · ")).lineLimit(2)
                    if let last = dates.max() {
                        Text("Последняя отметка · \(last.formatted(.dateTime.day().month().hour().minute()))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                ForEach(Array((-6...0)), id: \.self) { offset in
                    let day = calendar.date(byAdding: .day, value: offset, to: today) ?? today
                    let active = dates.contains { calendar.isDate($0, inSameDayAs: day) }
                    VStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 4).fill(active ? Color.accentColor : Color.secondary.opacity(0.13))
                            .frame(width: 14, height: 15)
                        Text(day.formatted(.dateTime.weekday(.narrow))).font(.caption2).foregroundStyle(.secondary)
                    }
                    .accessibilityLabel(day.formatted(.dateTime.weekday(.wide)))
                    .accessibilityValue(active ? "Есть отметки" : "Нет отметок")
                }
            }
            .padding(14)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 14))
        }
    }

    private func refresh() {
        do {
            let store = try GoalsStore.forApp()
            if !loaded { try store.migrateFromLocal() }
            state = try store.read()
            loaded = true
            error = nil
        } catch {
            self.error = "Не удалось открыть журнал целей. \(error.localizedDescription)"
        }
    }

    @discardableResult
    private func apply(_ action: (inout GoalsState) throws -> Void) -> Bool {
        do {
            state = try GoalsStore.forApp().update(action)
            WidgetCenter.shared.reloadTimelines(ofKind: GoalsStore.widgetKind)
            error = nil
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    private func saveDraft(_ kind: GoalDraft.Kind, title: String) -> Bool {
        var nextExpanded = expanded
        let saved = apply { state in
            switch kind {
            case .goal(nil):
                nextExpanded = try QuickAdd.goal.add(title, to: &state)
            case .goal(let id?):
                guard let index = state.goals.firstIndex(where: { $0.id == id }) else {
                    throw WorkflowError("Цель больше недоступна.")
                }
                state.goals[index].title = title
            case .step(let goalID, let stepID):
                guard let index = state.goals.firstIndex(where: { $0.id == goalID }) else {
                    throw WorkflowError("Цель больше недоступна.")
                }
                if let stepID, let step = state.goals[index].steps.firstIndex(where: { $0.id == stepID }) {
                    state.goals[index].steps[step].title = title
                } else if stepID == nil {
                    try QuickAdd.step(goalID).add(title, to: &state)
                } else {
                    throw WorkflowError("Шаг больше недоступен.")
                }
                nextExpanded = goalID
            }
        }
        if saved { expanded = nextExpanded }
        return saved
    }


}

private struct DraftEditor: View {
    let draft: GoalDraft
    let onSave: (String) -> Bool
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var value = ""
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(draft.heading).font(.headline)
            TextField("Название", text: $value).textFieldStyle(.roundedBorder)
                .focused($focused)
            if failed { Text("Не удалось сохранить изменение.").foregroundStyle(.secondary).font(.caption) }
            HStack {
                Spacer()
                Button("Отмена", action: close).keyboardShortcut(.cancelAction)
                Button("Сохранить") {
                    let title = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !title.isEmpty, onSave(title) { close() } else { failed = true }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 350)
        .task { value = draft.title; focused = true }
    }

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }
}
