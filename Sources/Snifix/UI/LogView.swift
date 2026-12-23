import SwiftUI
import AppKit
import SnifixCore

/// Help → Show Log: the encrypted log, opened in memory only.
struct LogView: View {
    @Environment(AppModel.self) private var model
    @UIState private var text = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("No addresses, headers, bodies or tokens are written here. The file on disk is encrypted.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Button("Refresh", action: load)
                Button("Copy") { model.copy(text, note: "Log copied") }.disabled(text.isEmpty)
            }
            .padding(10)
            Divider()
            ScrollView {
                Text(text.isEmpty ? "The log is empty" : text)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .defaultScrollAnchor(.bottom)
        }
        .frame(minWidth: 560, minHeight: 320)
        .background(Theme.background)
        .focusEffectDisabled()
        .onAppear(perform: load)
    }

    private func load() {
        text = model.log.read().map { day in
            var part = ["=== \(day.name) ==="] + day.lines.suffix(5000)
            if day.unreadable > 0 { part.append("(\(day.unreadable) lines could not be decrypted)") }
            return part.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }
}

/// Notes which Snifix windows open and close. Unknown titles may hold a file name, so they are not written.
@MainActor
enum WindowLog {
    private static let known: Set<String> = ["Snifix", "Rules", "Breakpoints", "Edit & Send", "Devices", "Settings", "Log"]
    private static var open: Set<ObjectIdentifier> = []

    static func start(_ log: AppLog) {
        let center = NotificationCenter.default
        center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                guard let w = note.object as? NSWindow, known.contains(w.title), open.insert(ObjectIdentifier(w)).inserted else { return }
                log.write("Window opened: \(w.title)")
            }
        }
        center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                guard let w = note.object as? NSWindow, open.remove(ObjectIdentifier(w)) != nil else { return }
                log.write("Window closed: \(w.title)")
            }
        }
    }
}
