import DriveAutoSweepCore
import SwiftUI

struct ActivityLogView: View {
    @EnvironmentObject private var appState: AppState

    private static let formatter: DateFormatter = {
        let df = DateFormatter()
        df.dateStyle = .none
        df.timeStyle = .medium
        return df
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Activity Log")
                    .font(.title2.weight(.bold))
                Spacer()
                Button("Clear") {
                    appState.activities.removeAll()
                }
                .disabled(appState.activities.isEmpty)
            }

            if appState.activities.isEmpty {
                VStack {
                    Spacer()
                    Text("No activity recorded in this session yet.")
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(appState.activities) { entry in
                    HStack(alignment: .top, spacing: 10) {
                        Text(Self.formatter.string(from: entry.timestamp))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text(entry.level)
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(badgeColor(entry.level).opacity(0.18))
                            .foregroundStyle(badgeColor(entry.level))
                            .clipShape(Capsule())
                        Text(entry.message)
                            .font(.callout)
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 2)
                }
                .listStyle(.inset)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(20)
    }

    private func badgeColor(_ level: String) -> Color {
        switch level {
        case "ERROR": return .red
        case "WARN": return .orange
        default: return .blue
        }
    }
}
