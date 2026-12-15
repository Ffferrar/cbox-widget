import SwiftUI

extension Freshness {
    var tint: Color {
        switch self {
        case .fresh: Color(red: 0.18, green: 0.39, blue: 0.48)
        case .aging: Color(red: 0.64, green: 0.39, blue: 0.11)
        case .stale: Color(red: 0.44, green: 0.30, blue: 0.47)
        }
    }
}

struct GoalMeter: View {
    let value: Double
    let tint: Color

    var body: some View {
        GeometryReader { area in
            Capsule().fill(tint.opacity(0.25))
                .overlay(alignment: .leading) {
                    if value > 0 {
                        Capsule().fill(tint).frame(width: area.size.width * value)
                    }
                }
        }
        .frame(height: 5)
        .accessibilityHidden(true)
    }
}

struct StepMark: View {
    let step: GoalStep
    let tint: Color
    var size: CGFloat = 15
    var pendingTint: Color = .secondary
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let done = step.completedAt != nil
        let event = step.celebrationID ?? step.id
        ZStack {
            ZStack {
                if done { Circle().fill(tint.opacity(0.13)) }
                Image(systemName: done ? "checkmark.seal.fill" : "circle")
                    .font(.system(size: size, weight: .medium))
                    .foregroundStyle(done ? tint : pendingTint)
            }
            .id(event)
            .transition(reduceMotion ? .identity : .asymmetric(
                insertion: .scale(scale: 0.35).combined(with: .opacity),
                removal: .identity
            ))
        }
        .frame(width: size + 8, height: size + 8)
        .animation(reduceMotion ? nil : .spring(response: 0.50, dampingFraction: 0.48), value: event)
        .accessibilityHidden(true)
    }
}
