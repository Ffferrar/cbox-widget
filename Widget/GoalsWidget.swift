import AppIntents
import ImageIO
import SwiftUI
import WidgetKit

struct ChangeWidgetPage: AppIntent {
    static let title: LocalizedStringResource = "Перелистнуть цели или шаги"
    @Parameter(title: "Цель") var goal: String
    @Parameter(title: "Страница") var page: Int
    @Parameter(title: "Действие") var mode: String?

    init() {}
    init(goal: UUID?, page: Int, mode: WidgetGoalMode? = nil) {
        self.goal = goal?.uuidString ?? ""
        self.page = page
        self.mode = mode?.rawValue
    }

    func perform() async throws -> some IntentResult {
        try GoalsStore.shared().update {
            let goalID = UUID(uuidString: goal)
            if let goalID, !$0.goals.contains(where: { $0.id == goalID }) { return }
            $0.page = WidgetPage(goalID: goalID, index: max(0, page), mode: mode.flatMap(WidgetGoalMode.init(rawValue:)))
        }
        return .result()
    }
}

struct RemoveWidgetItem: AppIntent {
    static let title: LocalizedStringResource = "Удалить цель или шаг"
    @Parameter(title: "Цель") var goal: String
    @Parameter(title: "Шаг") var step: String?

    init() {}
    init(goal: UUID, step: UUID? = nil) {
        self.goal = goal.uuidString
        self.step = step?.uuidString
    }

    func perform() async throws -> some IntentResult {
        guard let goalID = UUID(uuidString: goal) else { return .result() }
        let stepID = step.flatMap(UUID.init(uuidString:))
        guard step == nil || stepID != nil else { return .result() }
        try GoalsStore.shared().update { $0.removeFromWidget(goalID: goalID, stepID: stepID) }
        return .result()
    }
}

struct ChangeStepCompletion: AppIntent {
    static let title: LocalizedStringResource = "Отметить шаг"
    @Parameter(title: "Цель") var goal: String
    @Parameter(title: "Шаг") var step: String
    @Parameter(title: "Выполнен") var completed: Bool

    init() {}
    init(goal: UUID, step: UUID, completed: Bool) {
        self.goal = goal.uuidString
        self.step = step.uuidString
        self.completed = completed
    }

    func perform() async throws -> some IntentResult {
        guard let goalID = UUID(uuidString: goal), let stepID = UUID(uuidString: step) else { return .result() }
        try GoalsStore.shared().update { $0.setCompletion(goalID: goalID, stepID: stepID, completed: completed) }
        return .result()
    }
}

struct GoalsEntry: TimelineEntry {
    var date = Date()
    var state = GoalsState()
    var error: String?
}

struct GoalsProvider: TimelineProvider {
    func placeholder(in context: Context) -> GoalsEntry {
        GoalsEntry(state: GoalsState(goals: [
            Goal(title: "Разобраться с CUDA", steps: [
                GoalStep(title: "Проверить окружение", completedAt: .now),
                GoalStep(title: "Запустить пример")
            ]),
            Goal(title: "Прочитать три главы", steps: [GoalStep(title: "Открыть книгу")])
        ]))
    }

    func getSnapshot(in context: Context, completion: @escaping (GoalsEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : current())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<GoalsEntry>) -> Void) {
        let entry = current()
        let calendar = Calendar.current
        let midnight = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: entry.date))
        let refresh = entry.date.addingTimeInterval(30 * 60)
        completion(Timeline(entries: [entry], policy: .after(min(refresh, midnight ?? refresh))))
    }

    private func current() -> GoalsEntry {
        do {
            return GoalsEntry(state: try GoalsStore.shared().read())
        } catch {
            return GoalsEntry(error: error.localizedDescription)
        }
    }
}

struct WidgetPhotoTone {
    let dark: Bool
    let opacity: Double

    init(image: CGImage) {
        let size = 24
        let colors = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                      bytesPerRow: size * 4, space: colors,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let data = context.data else {
            dark = false
            opacity = 0.80
            return
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        let samples = (0..<(size * size)).map { offset in
            let pixel = offset * 4
            return SIMD3(Double(bytes[pixel]), Double(bytes[pixel + 1]), Double(bytes[pixel + 2])) / 255
        }
        // The text and controls use different tints. Use the least contrasting tint in each palette.
        let lightText = Self.luminance(SIMD3(0.99, 0.87, 0.89))
        let darkText = Self.luminance(SIMD3(0.15, 0.33, 0.41))
        let darkestWithDarkText = 4.5 * (darkText + 0.05) - 0.05
        let brightestWithLightText = (lightText + 0.05) / 4.5 - 0.05

        for alpha in stride(from: 0.08, through: 0.88, by: 0.04) {
            if samples.allSatisfy({ Self.luminance($0 * (1 - alpha)) <= brightestWithLightText }) {
                dark = true
                opacity = alpha
                return
            }
            if samples.allSatisfy({
                Self.luminance($0 * (1 - alpha) + SIMD3(repeating: alpha)) >= darkestWithDarkText
            }) {
                dark = false
                opacity = alpha
                return
            }
        }
        dark = false
        opacity = 0.88
    }

    private static func luminance(_ rgb: SIMD3<Double>) -> Double {
        func linear(_ channel: Double) -> Double {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(rgb.x) + 0.7152 * linear(rgb.y) + 0.0722 * linear(rgb.z)
    }
}

struct WidgetPhoto {
    let image: CGImage
    let tone: WidgetPhotoTone

    init?(url: URL) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        self.image = image
        tone = WidgetPhotoTone(image: image)
    }
}

struct WidgetBackdrop: View {
    var date: Date = .now
    var background: WidgetBackground = .daily
    var custom: WidgetPhoto?

    private var dailyImage: String {
        let names = ["WidgetBackdrop", "WidgetShore", "WidgetHills"]
        let day = Calendar.current.ordinality(of: .day, in: .era, for: date) ?? 0
        // Keep the picture stable across timeline reloads during the same local day.
        var generator = UInt64(day) &* 2_654_435_761
        generator ^= generator >> 16
        return names[Int(generator % UInt64(names.count))]
    }

    private var photo: Image? {
        switch background {
        case .daily: return Image(dailyImage)
        case .photo: return custom.map { Image(decorative: $0.image, scale: 1) }
        case .plain: return nil
        }
    }

    var body: some View {
        GeometryReader { area in
            ZStack {
                Color(red: 0.96, green: 0.95, blue: 0.92)
                if let photo {
                    photo
                        .resizable()
                        .scaledToFill()
                        .frame(width: area.size.width, height: area.size.height, alignment: .bottom)
                        .clipped()
                        .overlay {
                            if let tone = custom?.tone {
                                (tone.dark ? Color.black : Color.white).opacity(tone.opacity)
                            } else {
                                LinearGradient(colors: [.white.opacity(0.60), .white.opacity(0.18)],
                                               startPoint: .topLeading, endPoint: .bottomTrailing)
                            }
                        }
                }
            }
        }
        .accessibilityHidden(true)
    }
}

struct GoalsWidgetView: View {
    let entry: GoalsEntry
    private let customPhoto: WidgetPhoto?
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var rendering
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var limit: Int { family == .systemLarge ? 6 : 2 }
    private var activeGoal: Goal? { entry.state.goals.first { $0.id == entry.state.page.goalID } }
    private let appURL = URL(string: "studyrelay://goals")!

    init(entry: GoalsEntry) {
        self.entry = entry
        if entry.state.background == .photo, let store = try? GoalsStore.shared() {
            customPhoto = WidgetPhoto(url: store.widgetPhoto)
        } else {
            customPhoto = nil
        }
    }

    private var darkPhoto: Bool { rendering == .fullColor && customPhoto?.tone.dark == true }
    private var ink: Color {
        guard rendering == .fullColor else { return .primary }
        return darkPhoto ? .white : Color(red: 0.11, green: 0.19, blue: 0.23)
    }
    private var quiet: Color {
        guard rendering == .fullColor else { return .secondary }
        return darkPhoto ? Color(red: 0.92, green: 0.94, blue: 0.96) : Color(red: 0.19, green: 0.28, blue: 0.33)
    }
    private var accent: Color {
        guard rendering == .fullColor else { return .primary }
        return darkPhoto ? Color(red: 0.83, green: 0.93, blue: 0.98) : Color(red: 0.15, green: 0.33, blue: 0.41)
    }
    private var destructive: Color {
        guard rendering == .fullColor else { return .primary }
        return darkPhoto ? Color(red: 0.99, green: 0.87, blue: 0.89) : Color(red: 0.55, green: 0.10, blue: 0.14)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let error = entry.error {
                heading("Прогресс недоступен")
                Text(error).font(.system(size: 13)).foregroundStyle(quiet).lineLimit(2)
                Link("Открыть Study Relay", destination: appURL).font(.system(size: 13, weight: .semibold))
            } else if let goal = activeGoal {
                details(goal)
                    .transition(.push(from: .bottom))
            } else {
                overview
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(ink)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.26), value: activeGoal?.id)
        .containerBackground(for: .widget) {
            if rendering == .fullColor {
                WidgetBackdrop(date: entry.date, background: entry.state.background ?? .daily, custom: customPhoto)
            }
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 20, weight: .semibold, design: .serif))
            .lineLimit(1)
            .minimumScaleFactor(0.88)
            .accessibilityAddTraits(.isHeader)
    }

    private var overview: some View {
        let info = WidgetPage(index: entry.state.page.goalID == nil ? entry.state.page.index : 0)
            .items(entry.state.goals, limit: limit)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                heading("Цели")
                Spacer(minLength: 4)
                notebookLink
                addLink(to: nil)
            }
            .frame(minHeight: 26)
            if info.rows.isEmpty {
                Text("Добавь первую цель через +").font(.system(size: 14)).foregroundStyle(quiet)
            }
            ForEach(info.rows) { goal in
                Button(intent: ChangeWidgetPage(goal: goal.id, page: 0)) {
                    HStack(spacing: 7) {
                        Text(goal.title).font(.system(size: 15, weight: .medium)).lineLimit(1)
                        Spacer(minLength: 4)
                        progress(goal)
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(quiet)
                    }
                    .modifier(WidgetRow(dark: darkPhoto))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(goal.title), \(goal.completed) из \(goal.steps.count). \(goal.freshness(at: entry.date).status)")
            }
            HStack(spacing: 5) {
                Text("Закрыто за неделю: \(entry.state.completedThisWeek(now: entry.date))")
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(quiet)
                Spacer(minLength: 4)
                pager(info.index, info.pages, goal: nil)
            }
        }
    }

    private func details(_ goal: Goal) -> some View {
        let info = entry.state.page.items(goal.steps, limit: limit)
        let overviewPage = (entry.state.goals.firstIndex(where: { $0.id == goal.id }) ?? 0) / limit
        let mode = entry.state.page.mode
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                arrow("chevron.left", label: "Все цели", goal: nil, page: overviewPage)
                heading(goal.title)
                Spacer(minLength: 4)
                progress(goal)
                if mode != .confirmRemoval {
                    arrow(mode == .edit ? "checkmark" : "ellipsis",
                          label: mode == .edit ? "Готово" : "Управление целью",
                          goal: goal.id, page: info.index, mode: mode == .edit ? nil : .edit)
                }
            }
            .frame(minHeight: 26)
            if mode == .confirmRemoval {
                Text("Удалить цель и все её шаги?").font(.system(size: 14, weight: .medium))
                HStack(spacing: 12) {
                    Button(intent: ChangeWidgetPage(goal: goal.id, page: info.index, mode: .edit)) {
                        Text("Отмена").foregroundStyle(ink)
                    }
                    .buttonStyle(.plain)
                    Button(intent: RemoveWidgetItem(goal: goal.id)) {
                        Text("Удалить цель").foregroundStyle(destructive)
                    }
                    .buttonStyle(.plain)
                }
                .font(.system(size: 13, weight: .semibold))
            } else {
                if info.rows.isEmpty {
                    Text(mode == .edit ? "Шагов пока нет" : "Добавь первый шаг через +")
                        .font(.system(size: 14)).foregroundStyle(quiet)
                }
                ForEach(info.rows) { step in
                    if mode == .edit {
                        HStack(spacing: 8) {
                            stepTitle(step)
                            Button(intent: RemoveWidgetItem(goal: goal.id, step: step.id)) {
                                icon("minus", tint: destructive)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Удалить шаг: \(step.title)")
                        }
                        .modifier(WidgetRow(dark: darkPhoto))
                    } else {
                        let done = step.completedAt != nil
                        Button(intent: ChangeStepCompletion(goal: goal.id, step: step.id, completed: !done)) {
                            stepTitle(step).modifier(WidgetRow(dark: darkPhoto))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(done ? "Вернуть в работу: \(step.title)" : "Выполнить: \(step.title)")
                    }
                }
                HStack(spacing: 5) {
                    if mode == .edit {
                        Button(intent: ChangeWidgetPage(goal: goal.id, page: info.index, mode: .confirmRemoval)) {
                            Label("Удалить цель", systemImage: "trash")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .buttonStyle(.plain)
                    } else {
                        addLink(to: goal.id)
                    }
                    Spacer(minLength: 4)
                    pager(info.index, info.pages, goal: goal.id, mode: mode)
                }
            }
        }
    }

    private func stepTitle(_ step: GoalStep) -> some View {
        HStack(spacing: 8) {
            StepMark(step: step, tint: accent, pendingTint: quiet)
            Text(step.title).font(.system(size: 15, weight: .medium)).lineLimit(1)
                .foregroundStyle(step.completedAt == nil ? ink : quiet)
            Spacer(minLength: 0)
        }
    }

    private func progress(_ goal: Goal) -> some View {
        let freshness = goal.freshness(at: entry.date)
        let tint: Color = switch (rendering, darkPhoto, freshness) {
        case (.fullColor, true, .fresh): accent
        case (.fullColor, true, .aging): Color(red: 0.99, green: 0.80, blue: 0.54)
        case (.fullColor, true, .stale): Color(red: 0.90, green: 0.77, blue: 0.97)
        case (.fullColor, false, _): freshness.tint
        default: .primary
        }
        return HStack(spacing: 5) {
            GoalMeter(value: goal.progress, tint: tint)
                .frame(width: 40)
            Text("\(goal.completed)/\(goal.steps.count)")
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(quiet)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(goal.completed) из \(goal.steps.count). \(freshness.status)")
    }

    private func arrow(_ icon: String, label: String, goal: UUID?, page: Int, mode: WidgetGoalMode? = nil) -> some View {
        Button(intent: ChangeWidgetPage(goal: goal, page: page, mode: mode)) {
            self.icon(icon, tint: accent)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func addLink(to goal: UUID?) -> some View {
        let request = goal.map(QuickAdd.step) ?? .goal
        return Link(destination: request.url) {
            icon("plus", tint: accent)
        }
        .accessibilityLabel(goal == nil ? "Добавить цель" : "Добавить шаг к этой цели")
    }

    private var notebookLink: some View {
        Link(destination: URL(string: "studyrelay://notebooks/import")!) {
            icon("arrow.up.document", tint: accent)
        }
        .accessibilityLabel("Загрузить ноутбук")
    }

    private func icon(_ name: String, tint: Color) -> some View {
        Image(systemName: name)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 24, height: 24)
            .background(darkPhoto ? Color.black.opacity(0.25) : tint.opacity(0.10), in: Circle())
            .contentShape(Rectangle())
    }

    @ViewBuilder
    private func pager(_ index: Int, _ pages: Int, goal: UUID?, mode: WidgetGoalMode? = nil) -> some View {
        if pages > 1 {
            HStack(spacing: 5) {
                if index > 0 { arrow("chevron.left", label: "Предыдущая страница", goal: goal, page: index - 1, mode: mode) }
                Text("\(index + 1)/\(pages)").foregroundStyle(quiet).font(.system(size: 12).monospacedDigit())
                if index + 1 < pages { arrow("chevron.right", label: "Следующая страница", goal: goal, page: index + 1, mode: mode) }
            }
        }
    }
}

private struct WidgetRow: ViewModifier {
    @Environment(\.widgetRenderingMode) private var rendering
    let dark: Bool

    func body(content: Content) -> some View {
        let background = dark ? Color.black.opacity(0.25) : Color.white.opacity(0.57)
        content
            .padding(.horizontal, 8)
            .frame(minHeight: 28)
            .background((rendering == .fullColor ? background : Color.primary.opacity(0.08)),
                        in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
    }
}

@main
struct StudyRelayGoalsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: GoalsStore.widgetKind, provider: GoalsProvider()) { entry in
            GoalsWidgetView(entry: entry)
        }
        .configurationDisplayName("Прогресс целей")
        .description("Цели, короткие шаги и отметки выполнения.")
        .supportedFamilies([.systemMedium, .systemLarge])
    }
}
