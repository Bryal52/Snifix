import SwiftUI
import AppKit
import SnifixCore

/// Bug icon in the status bar. On first launch it wears a gold ring and a hint, until "Got it".
struct BugReportButton: View {
    @Environment(AppModel.self) private var model
    @AppStorage("bugReportHintSeen") private var hintSeen = false
    @UIState private var hint = false
    @UIState private var report = false
    @UIState private var hover = false

    var body: some View {
        Button { report = true } label: {
            Image(systemName: "ladybug")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(hintSeen ? (hover ? Theme.gold : Color.secondary) : Theme.gold)
                .frame(width: 22, height: 22)
                .overlay { if !hintSeen { Circle().strokeBorder(Theme.gold, lineWidth: 1.5) } }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("Report a bug")
        .popover(isPresented: $hint, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Found a bug?").font(.system(size: 13, weight: .semibold))
                Text("Report it here. It takes a minute and helps fix it fast.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Got it") { hint = false }
                }
            }
            .padding(12)
            .frame(width: 240)
            .focusEffectDisabled()
        }
        .onChange(of: hint) { if !hint { hintSeen = true } }
        .task {
            #if DEBUG
            if ProcessInfo.processInfo.environment["SNIFIX_SNAPSHOT_BUGREPORT"] != nil { report = true; return }
            #endif
            guard !hintSeen else { return }
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            hint = true
        }
        .sheet(isPresented: $report) {
            BugReportSheet { report = false }.environment(model)
        }
    }
}

struct BugReportSheet: View {
    @Environment(AppModel.self) private var model
    let close: () -> Void
    @UIState private var what = ""
    @UIState private var steps = ""
    @UIState private var addDetails = true
    @UIState private var missing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "ladybug").font(.system(size: 16, weight: .medium)).foregroundStyle(Theme.goldGradient)
                Text("Report a bug").font(.system(size: 15, weight: .semibold))
            }
            .padding(.bottom, 2)
            field("What happened?", text: $what, height: 72)
            if missing {
                Text("Describe what happened first").font(.system(size: 11)).foregroundStyle(.red)
            }
            field("Steps to repeat (optional)", text: $steps, height: 52)
            Toggle("Add Snifix version, macOS version and the last crash", isOn: $addDetails)
                .toggleStyle(.checkbox).font(.system(size: 12))
            Text("The report opens as a public GitHub issue: press Submit there. Requests, tokens and device data are never added.")
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", action: close)
                Button("Send report", action: send)
                    .buttonStyle(.borderedProminent).tint(Theme.amber)
            }
            .padding(.top, 4)
        }
        .padding(18)
        .frame(width: 440)
        .background(Theme.background)
        .focusEffectDisabled()
        .onChange(of: what) { if missing && !what.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { missing = false } }
    }

    private func field(_ label: String, text: Binding<String>, height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.system(size: 12)).foregroundStyle(.secondary)
            TextEditor(text: text)
                .font(.system(size: 12))
                .scrollContentBackground(.hidden)
                .scrollIndicators(.never)
                .padding(6)
                .frame(height: height)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.12)))
        }
    }

    private func send() {
        guard !what.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { missing = true; return }
        var environment: String?
        var crash: (date: Date, summary: String)?
        if addDetails {
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
            var info = utsname()
            uname(&info)
            let arch = withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            environment = "- Snifix \(version)\n- \(ProcessInfo.processInfo.operatingSystemVersionString) · \(arch)"
            let reports = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports")
            crash = BugReport.latestCrash(in: reports)
        }
        let url = BugReport.issueURL(description: what, steps: steps, environment: environment, crash: crash)
        NSWorkspace.shared.open(url)
        close()
        model.showToast("Finish the report on GitHub: press Submit", symbol: "ladybug.fill")
    }
}
