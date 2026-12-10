import SwiftUI

struct NetworkDiagnosticView: View {
    @EnvironmentObject private var game: GameManager
    @EnvironmentObject private var call: TableCall
    @State private var report: String?
    @State private var run = UUID()
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let report {
                ScrollView {
                    Text(report)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                ProgressView("Mesure des connexions…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack {
                Button("Actualiser") {
                    report = nil
                    copied = false
                    run = UUID()
                }
                .disabled(report == nil)
                Spacer()
                Button(copied ? "Copié" : "Copier le rapport") {
                    guard let report else { return }
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(report, forType: .string)
                }
                .disabled(report == nil)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(minWidth: 520, minHeight: 340)
        .task(id: run) {
            guard let result = try? await NetworkDiagnostic.collect(game: game, call: call),
                  !Task.isCancelled else { return }
            report = result
        }
    }
}
