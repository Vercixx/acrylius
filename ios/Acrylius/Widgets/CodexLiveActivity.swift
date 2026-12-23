import ActivityKit
import SwiftUI
import WidgetKit

struct CodexLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: CodexActivity.self) { context in
            summary(context).padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.bottom) {
                    summary(context)
                }
            } compactLeading: {
                Image(systemName: "terminal").accessibilityLabel("Codex")
            } compactTrailing: {
                indicator(context)
            } minimal: {
                indicator(context)
            }
        }
    }

    private func summary(_ context: ActivityViewContext<CodexActivity>) -> some View {
        HStack(spacing: 12) {
            indicator(context).font(.title2).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Codex").font(.headline)
                Text(status(context)).font(.subheadline)
            }
            Spacer(minLength: 4)
            Text(context.state.updated, style: .time)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func status(_ context: ActivityViewContext<CodexActivity>) -> String {
        context.isStale ? String(localized: "Open Acrylius to refresh") : context.state.progress.label
    }

    private func indicator(_ context: ActivityViewContext<CodexActivity>) -> some View {
        let icon: (String, Color) = switch context.state.progress {
        case .working: ("waveform", .cyan)
        case .approval: ("lock.fill", .orange)
        case .question: ("questionmark.bubble.fill", .orange)
        case .completed: ("checkmark.circle.fill", .green)
        case .failed: ("exclamationmark.triangle.fill", .red)
        case .interrupted: ("stop.circle.fill", .orange)
        }
        return Image(systemName: context.isStale ? "clock.badge.exclamationmark" : icon.0)
            .foregroundStyle(context.isStale ? Color.secondary : icon.1)
            .accessibilityLabel(Text(status(context)))
    }
}
