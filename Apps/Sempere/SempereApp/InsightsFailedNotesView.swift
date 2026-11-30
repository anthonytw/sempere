import SempereAppCore
import SempereInsights
import SwiftUI

// Settings > Note Insights > "N notes could not be summarized" (docs/design/1.2-note-insights.md D31): which notes the model
// failed on this device, and why, with "Try Again". The list is this device's failure memo (device-local, never synced).

extension InsightsText {
    /// Why a note could not be summarized, in words (the kind, never the model's own error text).
    static func failure(_ kind: InsightsFailureKind) -> String {
        switch kind {
        case .guardrail:
            return String(localized: "Apple's on-device model declined this note: its safety filter may have found content it will not summarize. It is not asked again unless the note changes.",
                          comment: "Note Insights: why a note could not be summarized (guardrail)")
        case .contextTooLong:
            return String(localized: "This note is too long for the on-device model, even in parts. It is not asked again unless the note changes.",
                          comment: "Note Insights: why a note could not be summarized (context window)")
        case .transient:
            return String(localized: "The model could not finish this note (it may have been busy, low on memory or timed out). It is tried again later.",
                          comment: "Note Insights: why a note could not be summarized (temporary)")
        }
    }
}

struct InsightsFailedNotesList: View {
    @AppModelEnvironment private var model

    var body: some View {
        List {
            let failed = model.insights.failedNotes
            if failed.isEmpty {
                Text("Every note this device tried has a summary.", comment: "Note Insights: the list of failed notes is empty")
                    .foregroundStyle(.secondary)
            }
            ForEach(failed) { f in
                VStack(alignment: .leading, spacing: 4) {
                    Button { model.selectedNoteID = f.id } label: {
                        Text(f.title.isEmpty ? String(localized: "Untitled") : f.title).font(.body).multilineTextAlignment(.leading)
                    }
                    .buttonStyle(.plain)
                    Text(InsightsText.failure(f.kind)).font(.footnote).foregroundStyle(.secondary)
                    Button("Try Again", systemImage: "arrow.clockwise") { model.retryInsightsFailures(notes: [f.id]) }
                        .font(.footnote)
                        .disabled(model.insights.mode != .on || model.insightsBusy)
                        .accessibilityIdentifier("insights.failed.retry")
                }
                .padding(.vertical, 2)
            }
            if failed.count > 1 {
                Button("Try All Again", systemImage: "arrow.clockwise") { model.retryInsightsFailures(notes: nil) }
                    .disabled(model.insightsBusy)
                    .accessibilityIdentifier("insights.failed.retryAll")
            }
        }
        .navigationTitle("Notes Not Summarized")
        .navigationBarTitleDisplayMode(.inline)
    }
}
