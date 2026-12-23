import SwiftUI
import SnifixCore
import UniformTypeIdentifiers

struct MainView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 190, ideal: 230, max: 340)
        } detail: {
            VStack(spacing: 0) {
                if let error = model.proxyError {
                    ErrorBanner(text: error)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                ForEach(model.untrustedDevices.sorted(by: { $0.key < $1.key }), id: \.key) { address, name in
                    UntrustedBanner(address: address, name: name)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                FilterBar()
                Divider()
                VSplitView {
                    FlowTable()
                        .frame(minHeight: 160, idealHeight: 340)
                    DetailView()
                        .frame(minHeight: 200, idealHeight: 360)
                }
                Divider()
                StatusBar()
            }
            .background(Theme.background)
        }
        .overlay(alignment: .bottom) {
            if let toast = model.toast {
                ToastView(toast: toast)
                    .padding(.bottom, 44)
                    .transition(.move(edge: .bottom).combined(with: .opacity).combined(with: .scale(scale: 0.9)))
                    .id(toast.id)
            }
        }
        .toolbar { MainToolbar() }
        // The system line under the toolbar ran past the sidebar divider and left a step at their corner
        .toolbarBackground(.hidden, for: .windowToolbar)
        // A device asking for access gets a window of its own, one device at a time
        .sheet(item: Binding(get: {
            model.accessRequests.sorted(by: { $0.key < $1.key }).first.map { AccessPrompt(address: $0.key, name: $0.value) }
        }, set: { _ in })) { prompt in
            AccessRequestSheet(prompt: prompt).environment(model)
        }
        .sheet(item: Binding(get: { model.comparePair }, set: { model.comparePair = $0 })) { pair in
            if let a = model.flows[pair.a], let b = model.flows[pair.b] {
                CompareView(a: a, b: b) { model.comparePair = nil }.environment(model)
            }
        }
        .alert("Note", isPresented: Binding(get: { model.noteEditingID != nil }, set: { if !$0 { model.noteEditingID = nil } })) {
            NoteAlertFields()
        } message: {
            Text("Shown on the request in the list and in its details. Also found by search.")
        }
        .sheet(isPresented: Binding(get: { model.showDonate }, set: { model.showDonate = $0 })) {
            DonateView().environment(model).tint(Theme.gold)
        }
        .navigationTitle("Snifix")
        .navigationSubtitle(model.recording ? "Recording · \(model.rows.count)" : "Paused · \(model.rows.count)")
        .onAppear {
            BreakpointWindowOpener.open = { openWindow(id: "breakpoints") }
            BreakpointWindowOpener.openWindow = { openWindow(id: $0) }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: model.proxyError)
    }
}

struct ErrorBanner: View {
    let text: String
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
            Text(text).font(.system(size: 12))
            Spacer()
            SettingsLink { Text("Settings") }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Color.red.opacity(0.12))
    }
}

/// Another device on the network wants to use the proxy; nothing goes through until the user allows it.
struct AccessPrompt: Identifiable {
    let address: String
    let name: String
    var id: String { address }
}

/// "Allow this device?" — a window over the main one instead of a thin bar, so it is not missed.
/// Allow has no Return shortcut: a key pressed by chance must never let an unknown device in.
struct AccessRequestSheet: View {
    let prompt: AccessPrompt
    @Environment(AppModel.self) private var model

    var body: some View {
        let others = model.accessRequests.count - 1 + model.waitingAccess.count
        VStack(spacing: 16) {
            ZStack {
                Circle().fill(Theme.gold.opacity(0.14)).frame(width: 76, height: 76)
                Image(systemName: prompt.name == "Android" ? "candybarphone" : prompt.name == "Device" ? "network" : "iphone")
                    .font(.system(size: 34, weight: .medium))
                    .foregroundStyle(Theme.goldGradient)
            }
            .padding(.top, 6)
            VStack(spacing: 6) {
                Text("Allow this device?").font(.system(size: 18, weight: .bold))
                Text("\(prompt.name == "Device" ? "A device" : prompt.name) at \(prompt.address) wants to use Snifix.")
                    .font(.system(size: 13)).multilineTextAlignment(.center)
                Text("Allow it only if it is your device. Until you answer, its requests are refused.")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            HStack(spacing: 10) {
                Button { model.denyDevice(prompt.address) } label: { Text("Deny").frame(maxWidth: .infinity) }
                    .controlSize(.large)
                Button { model.allowDevice(prompt.address) } label: { Text("Allow").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).tint(Theme.amber)
                    .controlSize(.large)
            }
            if others > 0 {
                Divider()
                HStack {
                    Text(others == 1 ? "1 more device is waiting" : "\(others) more devices are waiting")
                        .font(.system(size: 11.5)).foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                    Spacer()
                    Button("Deny All Others") { model.denyOtherDevices(than: prompt.address) }
                        .buttonStyle(.borderless).font(.system(size: 11.5))
                }
            }
        }
        .padding(24)
        .frame(width: 380)
        .background(Theme.background)
        .focusEffectDisabled()
        .interactiveDismissDisabled()
    }
}

/// A phone refuses the certificate for every host: almost always the trust switch on the phone is off.
struct UntrustedBanner: View {
    let address: String
    let name: String
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @UIState private var glow = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 22))
                .foregroundStyle(Theme.goldGradient)
                .scaleEffect(glow ? 1.08 : 0.95)
                .onAppear { withAnimation(.easeInOut(duration: 1).repeatForever()) { glow = true } }
            VStack(alignment: .leading, spacing: 4) {
                Text("\(name) (\(address)) does not trust the Snifix certificate — HTTPS is not decrypted")
                    .font(.system(size: 12.5, weight: .semibold))
                if name == "Android" {
                    Text("Install the certificate as a “CA certificate”. The app must allow user certificates (network_security_config) — ask for a QA build.")
                        .font(.system(size: 11.5)).foregroundStyle(.secondary)
                } else {
                    Text("“Not Verified” on the profile is normal. Full trust must be turned on too: **Settings → General → About → Certificate Trust Settings → Snifix CA**. Then click Retry.")
                        .font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 6) {
                Button("Retry") { model.retryTrust(address) }
                    .buttonStyle(.borderedProminent).tint(Theme.amber)
                Button("How To") { openWindow(id: "devices") }.buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Theme.gold.opacity(0.10))
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.gold.opacity(0.35)).frame(height: 1) }
    }
}

struct MainToolbar: ToolbarContent {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            RecordButton()
            Button { withAnimation { model.clear() } } label: { Image(systemName: "trash") }
                .help("Clear (⌘K)")
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if model.settings.macCapture { MacProxyButton() }
            ScenarioMenu()
            Menu {
                ForEach(RulesTool.allCases) { tool in
                    Button { open(tool) } label: { Label(tool.title, systemImage: tool.symbol) }
                }
            } label: {
                Label("Rules", systemImage: "slider.horizontal.3")
            } primaryAction: { open(.mapLocal) }
            .labelStyle(.titleAndIcon)
            .help("Map Local, Map Remote, Rewrite, Breakpoints, Scripting…")
            DevicesToolbarButton()
        }
    }

    private func open(_ tool: RulesTool) {
        RulesState.shared.tool = tool
        openWindow(id: "rules")
    }
}

/// Gold glowing capsule while the Mac's traffic goes through Snifix; switching runs in the background.
/// Devices: a list of connected phones, with "+" to connect another (the setup window).
struct DevicesToolbarButton: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @UIState private var shown = false

    var body: some View {
        Button { shown.toggle() } label: { Label("Devices", systemImage: "iphone.gen3.radiowaves.left.and.right") }
            .labelStyle(.titleAndIcon)
            .help("Connected devices")
            .popover(isPresented: $shown, arrowEdge: .bottom) {
                DevicesPopover { shown = false; openWindow(id: "devices") }
                    .environment(model)
            }
            #if DEBUG
            .task {
                guard ProcessInfo.processInfo.environment["SNIFIX_SNAPSHOT_DEVICES"] != nil else { return }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                shown = true
            }
            #endif
    }
}

struct DevicesPopover: View {
    @Environment(AppModel.self) private var model
    let add: () -> Void

    private struct Entry: Identifiable {
        let id: String
        let name: String
        let address: String
        let icon: DeviceIcon
        let symbol: String
        let count: Int
        let last: Date?
        let allowed: Bool
    }

    /// Only devices connected right now (requests in the last 2 minutes); no history, the Mac itself is not listed.
    private func entries(at now: Date) -> [Entry] {
        let allowed = Set(model.settings.approvedClients)
        return model.deviceTree
            .filter { $0.key != "Mac" && now.timeIntervalSince($0.last) < 120 }
            .map {
                Entry(id: $0.key, name: $0.name, address: $0.key == "USB" ? "USB cable" : $0.key, icon: $0.icon, symbol: $0.symbol,
                      count: $0.count, last: $0.last, allowed: allowed.contains($0.key))
            }
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 5)) { context in
            let list = entries(at: context.date)
            VStack(alignment: .leading, spacing: 0) {
                Text("Connected Devices").font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 8)
                if list.isEmpty {
                    Text("No devices connected right now. Press + to connect an iPhone or Android.")
                        .font(.system(size: 11.5)).foregroundStyle(.secondary)
                        .padding(.horizontal, 14).padding(.bottom, 12)
                } else {
                    ScrollView {
                        VStack(spacing: 2) {
                            ForEach(list) { e in row(e) }
                        }
                        .padding(.horizontal, 6)
                    }
                    .frame(maxHeight: 320)
                }
                Divider()
                Button(action: add) {
                    Label("Add Device", systemImage: "plus")
                        .font(.system(size: 12, weight: .medium))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.gold)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .help("Set up another iPhone or Android")
            }
            .frame(width: 320)
        }
    }

    private func row(_ e: Entry) -> some View {
        HStack(spacing: 10) {
            DeviceIconView(icon: e.icon, autoSymbol: e.symbol, size: 16).frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(e.name).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                Text(detail(e)).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Circle().fill(Color.green).frame(width: 7, height: 7).help("Connected")
            if e.allowed {
                Button { model.removeApprovedDevice(e.id) } label: {
                    Image(systemName: "minus.circle").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Remove access: the device is asked again on its next request")
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.04)))
    }

    private func detail(_ e: Entry) -> String {
        var parts = [e.address]
        if e.count > 0 { parts.append(e.count == 1 ? "1 request" : "\(e.count) requests") }
        return parts.joined(separator: " · ")
    }
}

/// Same capsule as the buttons on the right, no animation: a red dot while recording, grey when paused.
struct RecordButton: View {
    @Environment(AppModel.self) private var model
    @UIState private var hover = false

    var body: some View {
        let on = model.recording
        Button { model.recording.toggle() } label: {
            HStack(spacing: 5) {
                Circle().fill(on ? Color.red : Color.secondary.opacity(0.6))
                    .frame(width: 8, height: 8)
                    .frame(width: 18, height: 16)
                Text(on ? "Recording" : "Paused").font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(on ? Color.primary : Color.secondary)
            .padding(.leading, 6)
            .padding(.trailing, 10)
            .padding(.vertical, 4)
            .background { Capsule().fill(Color.primary.opacity(hover ? 0.1 : 0.05)) }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(on ? "Stop recording (⌘R)" : "Start recording (⌘R)")
    }
}

struct MacProxyButton: View {
    @Environment(AppModel.self) private var model
    @UIState private var hover = false

    var body: some View {
        let on = model.systemProxyEnabled
        Button { model.setSystemProxy(!on) } label: {
            HStack(spacing: 5) {
                ZStack {
                    if model.systemProxySwitching {
                        ProgressView().controlSize(.small).scaleEffect(0.6)
                    } else {
                        Image(systemName: on ? "macbook.and.iphone" : "macbook")
                            .font(.system(size: 12, weight: .medium))
                            .contentTransition(.symbolEffect(.replace))
                    }
                }
                .frame(width: 18, height: 16)
                Text(on ? "Mac: On" : "Mac: Off").font(.system(size: 12, weight: on ? .semibold : .regular))
            }
            .foregroundStyle(on ? Color.black.opacity(0.85) : Color.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background {
                Capsule().fill(on ? AnyShapeStyle(Theme.goldGradient) : AnyShapeStyle(Color.primary.opacity(hover ? 0.1 : 0.05)))
            }
            .shadow(color: on ? Theme.amber.opacity(0.55) : .clear, radius: 7)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(model.systemProxySwitching)
        .onHover { hover = $0 }
        .animation(.spring(response: 0.35, dampingFraction: 0.75), value: on)
        .help(on ? "Mac traffic goes through Snifix — click to turn off (⇧⌘P)" : "Mac traffic goes direct — click to capture it (⇧⌘P)")
    }
}

struct FilterBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 10) {
            CategoryStrip(selection: $model.category)
                .layoutPriority(1)
            Spacer(minLength: 6)
            FilterIconButton(symbol: model.starredOnly ? "star.fill" : "star", on: model.starredOnly,
                             help: model.starredOnly ? "Show all requests" : "Show starred requests only") { model.starredOnly.toggle() }
            FilterIconButton(symbol: model.checkResponses ? "exclamationmark.triangle.fill" : "exclamationmark.triangle", on: model.checkResponses,
                             help: model.checkResponses ? "Responses that look wrong are marked — click to stop" : "Check responses: mark errors, 4xx/5xx and broken JSON") { model.checkResponses.toggle() }
            FilterIconButton(symbol: model.hideNoise ? "eye.slash.fill" : "eye.slash", on: model.hideNoise,
                             help: model.hideNoise ? "Noisy domains are hidden (analytics, Apple…) — click to show them" : "Hide noisy domains (analytics, Apple…)") { model.hideNoise.toggle() }
            SearchField(text: $model.search)
                .layoutPriority(2)
            StatusFilterMenu(selection: $model.statusFilter)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }
}

/// Type filters: as many as fit in the bar, the rest under "More" — nothing is cut off at the edge.
struct CategoryStrip: View {
    @Binding var selection: CategoryFilter
    private let all = CategoryFilter.allCases

    var body: some View {
        ViewThatFits(in: .horizontal) {
            ForEach(Array((1...all.count).reversed()), id: \.self) { shown in strip(shown) }
        }
    }

    private func strip(_ shown: Int) -> some View {
        HStack(spacing: 6) {
            GoldSegments(items: Array(all.prefix(shown)), selection: $selection) { $0.rawValue }
            if shown < all.count { MoreCategories(items: Array(all.dropFirst(shown)), selection: $selection) }
        }
        .fixedSize()
        .padding(.vertical, 1)
    }
}

/// The type filters that did not fit; shows the picked one in gold when it is among them.
struct MoreCategories: View {
    let items: [CategoryFilter]
    @Binding var selection: CategoryFilter

    var body: some View {
        let picked = items.contains(selection)
        Menu {
            ForEach(items) { c in
                Button { selection = c } label: {
                    if c == selection { Label(c.rawValue, systemImage: "checkmark") } else { Text(c.rawValue) }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(picked ? selection.rawValue : "More").font(.system(size: 11.5, weight: picked ? .semibold : .regular))
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
            }
            .foregroundStyle(picked ? Color.black.opacity(0.85) : Color.secondary)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(Capsule().fill(picked ? AnyShapeStyle(Theme.goldGradient) : AnyShapeStyle(Color.primary.opacity(0.05))))
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
    }
}

/// Round icon toggle in the filter bar (starred only, hide noise).
struct FilterIconButton: View {
    let symbol: String
    let on: Bool
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11, weight: .medium))
                .foregroundStyle(on ? Theme.gold : Color.secondary)
                .frame(width: 26, height: 22)
                .background(Capsule().fill(Color.primary.opacity(on ? 0.1 : 0.06)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

/// Star toggle and note marker in the first column of the list.
/// The model is passed in, not read from the environment: macOS sometimes builds Table cells before the
/// environment reaches them, and a missing AppModel there crashes the app.
struct StarCell: View {
    let row: FlowRow
    let model: AppModel

    var body: some View {
        HStack(spacing: 3) {
            Button { model.toggleStar([row.id]) } label: {
                Image(systemName: row.starred ? "star.fill" : "star")
                    .font(.system(size: 10))
                    .foregroundStyle(row.starred ? Theme.gold : Color.secondary.opacity(0.35))
            }
            .buttonStyle(.plain)
            .help(row.starred ? "Remove star" : "Star")
            if !row.note.isEmpty {
                Image(systemName: "note.text").font(.system(size: 10)).foregroundStyle(Theme.gold).help(row.note)
            }
            if model.checkResponses, let problem = model.problem(row.id) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10)).foregroundStyle(.orange).help(problem)
            }
        }
    }
}

/// Text field of the note alert, prefilled with the current note.
struct NoteAlertFields: View {
    @Environment(AppModel.self) private var model
    @UIState private var text = ""

    var body: some View {
        TextField("What to remember about this request", text: $text)
            .onAppear { text = model.noteEditingID.flatMap { model.flows[$0]?.note } ?? "" }
        Button("Save") {
            if let id = model.noteEditingID { model.setNote(id, text) }
            model.noteEditingID = nil
        }
        Button("Cancel", role: .cancel) { model.noteEditingID = nil }
    }
}

/// Scenarios (rule groups marked as one) in the toolbar: one click switches a scenario on, the others off.
struct ScenarioMenu: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let active = model.activeScenario
        Menu {
            if model.scenarios.isEmpty {
                Text("No scenarios yet")
                Text("In Rules, right-click a group → Use as Scenario")
            } else {
                Button { model.activateScenario(nil) } label: {
                    if active == nil { Label("Off", systemImage: "checkmark") } else { Text("Off") }
                }
                Divider()
                ForEach(model.scenarios) { g in
                    Button { model.activateScenario(g.id) } label: {
                        if g.id == active?.id { Label(g.name, systemImage: "checkmark") } else { Text(g.name) }
                    }
                }
            }
            Divider()
            Button("Manage in Rules…") { openWindow(id: "rules") }
        } label: {
            Label(active.map { "Scenario: \($0.name)" } ?? "Scenario", systemImage: active == nil ? "theatermasks" : "theatermasks.fill")
        }
        .labelStyle(.titleAndIcon)
        .help("Switch a set of mocks on in one click")
    }
}

/// Always-open filter field in the filter bar (the toolbar search field folded into an icon whose
/// close arrow did not work). ⌘F focuses it, Esc clears it.
struct SearchField: View {
    @Binding var text: String
    @Environment(AppModel.self) private var model
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 11, weight: .medium))
                .foregroundStyle(focused || !text.isEmpty ? Theme.gold : .secondary)
            TextField("Filter: URL, method, status", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($focused)
                .onExitCommand { text = ""; focused = false }
            Button { model.searchBodies.toggle() } label: {
                Text("Bodies").font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .foregroundStyle(model.searchBodies ? Color.black.opacity(0.85) : Color.secondary)
                    .background(Capsule().fill(model.searchBodies ? AnyShapeStyle(Theme.goldGradient) : AnyShapeStyle(Color.primary.opacity(0.08))))
            }
            .buttonStyle(.plain)
            .help(model.searchBodies ? "Searching request and response bodies too" : "Also search inside bodies (matches are highlighted)")
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .frame(minWidth: 150, idealWidth: 290, maxWidth: 290)
        .background(Capsule().fill(Color.primary.opacity(0.06)))
        .overlay(Capsule().strokeBorder(focused ? Theme.gold.opacity(0.6) : Color.clear, lineWidth: 1))
        .background {
            Button("") { focused = true }.keyboardShortcut("f").opacity(0).allowsHitTesting(false)
        }
    }
}

/// Status code filter styled like the category capsules: dark capsule, gold when a filter is active.
struct StatusFilterMenu: View {
    @Binding var selection: StatusFilter
    @UIState private var hover = false

    var body: some View {
        let active = selection != .all
        Menu {
            ForEach(StatusFilter.allCases) { f in
                Button {
                    selection = f
                } label: {
                    if f == selection { Label(f.rawValue, systemImage: "checkmark") } else { Text(f.rawValue) }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Circle().fill(active ? Theme.statusColor(Self.sample(selection)) : Color.secondary.opacity(0.6)).frame(width: 6, height: 6)
                Text(selection.rawValue).font(.system(size: 11.5, weight: active ? .semibold : .regular))
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
            }
            .foregroundStyle(active ? Color.black.opacity(0.85) : Color.secondary)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(Capsule().fill(active ? AnyShapeStyle(Theme.goldGradient) : AnyShapeStyle(Color.primary.opacity(hover ? 0.09 : 0.05))))
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hover = $0 }
    }

    private static func sample(_ f: StatusFilter) -> Int {
        switch f {
        case .all: return 0
        case .ok: return 200
        case .redirect: return 300
        case .client: return 400
        case .server: return 500
        }
    }
}

/// "192.168.1.5:9090" in the status bar: a click copies the address without the port (it also reaches the
/// iPhone through Universal Clipboard, for its Wi-Fi proxy settings).
struct AddressLabel: View {
    @Environment(AppModel.self) private var model
    @UIState private var hover = false

    var body: some View {
        let address = model.localAddress
        let port = String(model.settings.port)
        Button {
            model.copy(address, note: "\(address) copied", toOtherDevices: true)
        } label: {
            HStack(spacing: 4) {
                Text(address).foregroundStyle(hover ? Theme.gold : .secondary)
                Text(":" + port).foregroundStyle(.tertiary)
                Image(systemName: "doc.on.doc").font(.system(size: 9)).foregroundStyle(Theme.gold)
                    .opacity(hover ? 1 : 0)
            }
            .monospacedDigit()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("Click to copy the address without the port")
        .contextMenu {
            Button("Copy Address") { model.copy(address, note: "\(address) copied", toOtherDevices: true) }
            Button("Copy Address and Port") { model.copy("\(address):\(port)", note: "\(address):\(port) copied", toOtherDevices: true) }
            Button("Copy Port") { model.copy(port, note: "Port \(port) copied", toOtherDevices: true) }
        }
    }
}

struct StatusBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 14) {
            HStack(spacing: 5) {
                Circle().fill(model.proxyError == nil ? Color.green : Color.red).frame(width: 7, height: 7)
                AddressLabel()
            }
            if model.settings.macCapture {
                Label(model.systemProxyEnabled ? "Mac: capturing" : "Mac: Off", systemImage: "macbook")
                    .foregroundStyle(model.systemProxyEnabled ? Theme.gold : .secondary)
            }
            if !model.iPhonesOnUSB.isEmpty {
                Label(model.iPhonesOnUSB[0], systemImage: "iphone").foregroundStyle(Theme.gold)
                    .transition(.scale.combined(with: .opacity))
            }
            ForEach(model.androidDevices.filter(\.proxied)) { d in
                Label(d.model, systemImage: "cable.connector").foregroundStyle(Theme.gold)
                    .transition(.scale.combined(with: .opacity))
            }
            if model.settings.macCapture && !model.caTrustedOnMac {
                Label("Certificate not installed on this Mac", systemImage: "exclamationmark.shield").foregroundStyle(Theme.amber)
            }
            Spacer()
            Text("\(model.visibleRows.count) of \(model.rows.count)").monospacedDigit()
                .contentTransition(.numericText())
            BugReportButton()
            DonateButton(isPresented: Binding(get: { model.showDonate }, set: { model.showDonate = $0 }))
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .frame(height: 26)
        .background(Theme.surface.opacity(0.6))
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: model.iPhonesOnUSB)
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: model.androidDevices)
        .animation(.default, value: model.rows.count)
    }
}

// MARK: - Sidebar

extension View {
    /// Makes the whole row clickable, not only the disclosure arrow. Simultaneous, so the list still
    /// selects the row: a plain tap gesture lost the click to the list's own selection handling.
    func rowTap(_ action: @escaping () -> Void) -> some View {
        contentShape(Rectangle())
            .simultaneousGesture(TapGesture().onEnded(action))
    }
}

struct DeviceIconView: View {
    let icon: DeviceIcon
    let autoSymbol: String
    var size: CGFloat = 15

    var body: some View {
        Group {
            if icon == .android || (icon == .auto && autoSymbol == "candybarphone") {
                ZStack {
                    AndroidLogo().fill(Theme.goldGradient, style: FillStyle(eoFill: true))
                    AndroidAntennas().stroke(Theme.goldGradient, style: StrokeStyle(lineWidth: max(1, size * 0.08), lineCap: .round))
                }
                .frame(width: size, height: size * 0.9)
            } else {
                Image(systemName: icon.symbol ?? autoSymbol)
                    .font(.system(size: size))
                    .foregroundStyle(Theme.goldGradient)
            }
        }
        .contentTransition(.symbolEffect(.replace))
    }
}

/// The Android robot head: half-dome with antennas and two eyes cut out.
struct AndroidLogo: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let w = r.width, h = r.height
        let dome = CGRect(x: r.minX, y: r.minY + h * 0.28, width: w, height: h * 1.32)
        p.move(to: CGPoint(x: dome.minX, y: dome.midY))
        p.addArc(center: CGPoint(x: dome.midX, y: dome.midY), radius: w / 2,
                 startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
        p.closeSubpath()
        // Eyes
        let eye = w * 0.12
        for x in [0.32, 0.68] {
            p.addEllipse(in: CGRect(x: r.minX + w * x - eye / 2, y: r.minY + h * 0.62, width: eye, height: eye))
        }
        return p
    }
}

struct AndroidAntennas: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        for (x, dx) in [(0.3, -0.1), (0.7, 0.1)] {
            p.move(to: CGPoint(x: r.minX + r.width * x, y: r.minY + r.height * 0.42))
            p.addLine(to: CGPoint(x: r.minX + r.width * (x + dx), y: r.minY + r.height * 0.1))
        }
        return p
    }
}

/// Title of a sidebar section as an ordinary row, with its controls always visible. A real Section header gets a
/// second arrow from macOS that appears only under the pointer, and collapsible(false) does not remove it.
struct SidebarHeader<Controls: View>: View {
    let title: String
    @Binding var collapsed: Bool
    @ViewBuilder var controls: Controls

    var body: some View {
        HStack(spacing: 10) {
            Text(title).font(.system(size: 11, weight: .semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { collapsed.toggle() }
            controls
            Button { collapsed.toggle() } label: {
                Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 12, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(collapsed ? "Expand \(title)" : "Collapse \(title)")
        }
        .foregroundStyle(.secondary)
        .selectionDisabled()
    }
}

/// Proxyman-style tree: device → its apps → their domains, plus the device's domains.
struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("sidebarExpanded") private var expandedRaw = "Mac"
    @UIState private var renaming: SidebarDevice?
    @AppStorage("devicesCollapsed") private var devicesCollapsed = false
    @AppStorage("pinnedCollapsed") private var pinnedCollapsed = false
    @UIState private var renameText = ""

    var body: some View {
        @Bindable var model = model
        List(selection: $model.sidebar) {
            Section {
                row("All Requests", "tray.full", model.rows.count).tag(SidebarItem.all)
                if !model.pinnedHosts.isEmpty {
                    row("Pinned", "pin.fill", nil).tag(SidebarItem.pinned)
                }
            }
            if !model.pinnedHosts.isEmpty {
                Section {
                    SidebarHeader(title: "Pinned", collapsed: $pinnedCollapsed) { EmptyView() }
                    ForEach(pinnedCollapsed ? [] : model.pinnedHosts, id: \.self) { h in
                        row(h, "globe", nil).tag(SidebarItem.host(h))
                            .contextMenu { Button("Unpin") { model.pinnedHosts.removeAll { $0 == h } } }
                    }
                }
            }
            Section {
                SidebarHeader(title: "Devices", collapsed: $devicesCollapsed) {
                    Menu {
                        Picker("Sort", selection: $model.sidebarSort) {
                            ForEach(SidebarSort.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.inline)
                        Divider()
                        Button("Expand All") { expandAll(true) }
                        Button("Collapse All") { expandAll(false) }
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease.circle").foregroundStyle(Theme.gold)
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .fixedSize()
                }
                // With Mac capture off Snifix is for phones: its own Edit & Send requests stay in All Requests only
                let devices = model.settings.macCapture ? model.deviceTree : model.deviceTree.filter { $0.key != "Mac" }
                if devices.isEmpty && !devicesCollapsed {
                    Text("No requests yet").font(.system(size: 11.5)).foregroundStyle(.tertiary)
                }
                ForEach(devicesCollapsed ? [] : devices) { device in
                    // Device → its domains. App names come from User-Agent and say little ("Dart" for every Flutter app)
                    DisclosureGroup(isExpanded: expanded(device.key)) {
                        ForEach(device.hosts) { h in hostRow(h, tag: .deviceHost(device.key, h.name)) }
                    } label: {
                        deviceRow(device).tag(SidebarItem.device(device.key))
                            .rowTap { activate(.device(device.key), expanding: device.key) }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .alert("Device Name", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("e.g. Test iPhone", text: $renameText)
            Button("Save") {
                if let d = renaming {
                    let name = renameText.trimmingCharacters(in: .whitespaces)
                    model.updateDevice(d.key) { $0.name = name.isEmpty ? nil : name }
                }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        } message: {
            if let d = renaming { Text(d.detail.isEmpty ? "This Mac" : "Address \(d.detail)") }
        }
        #if DEBUG
        // SNIFIX_SNAPSHOT_SIDEBAR_TAP=key presses that row's label after 3 s, the same call a click makes
        .task {
            guard let key = ProcessInfo.processInfo.environment["SNIFIX_SNAPSHOT_SIDEBAR_TAP"] else { return }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            toggle(key)
        }
        #endif
        // No SwiftUI animations on the list itself: the outline view animates opening and closing on its own,
        // and an extra animation that overlaps the live count and order updates leaves old rows drawn over new ones
    }

    private func deviceRow(_ d: SidebarDevice) -> some View {
        HStack(spacing: 8) {
            DeviceIconView(icon: d.icon, autoSymbol: d.symbol, size: 15)
                .frame(width: 18)
            HStack(spacing: 5) {
                Text(d.name).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                if d.pinned {
                    Image(systemName: "pin.fill").font(.system(size: 8)).foregroundStyle(Theme.gold)
                        .transition(.scale.combined(with: .opacity))
                }
                if !d.detail.isEmpty {
                    Text(d.detail).font(.system(size: 10.5)).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer()
            if model.iPhonesOnUSB.isEmpty == false && d.symbol == "iphone" {
                Image(systemName: "cable.connector").font(.system(size: 9)).foregroundStyle(Theme.gold)
            }
            countBadge(d.count)
        }
        .contextMenu {
            Button("Rename…") { startRename(d) }
            Menu("Icon") {
                ForEach(DeviceIcon.allCases) { icon in
                    Button {
                        model.updateDevice(d.key) { $0.icon = icon }
                    } label: {
                        if let s = icon == .auto ? d.symbol : icon.symbol { Label(icon.title, systemImage: s) }
                        else { Label(icon.title, systemImage: "a.circle") }
                    }
                }
            }
            Button(d.pinned ? "Unpin" : "Pin to Top") { model.updateDevice(d.key) { $0.pinned.toggle() } }
            Divider()
            Button("Show Only This Device") { model.sidebar = .device(d.key) }
            Button("Expand") { setExpanded(d.key, true) }
            if model.deviceProfiles[d.key] != nil {
                Divider()
                Button("Reset Name and Icon") { model.updateDevice(d.key) { $0 = DeviceProfile() } }
            }
        }
    }

    private func startRename(_ d: SidebarDevice) {
        renameText = d.name
        renaming = d
    }

    private func hostRow(_ h: SidebarLeaf, tag: SidebarItem) -> some View {
        HStack {
            Label { Text(h.name).lineLimit(1).truncationMode(.middle) } icon: {
                Image(systemName: "globe").foregroundStyle(Theme.gold.opacity(0.8))
            }
            Spacer()
            countBadge(h.count)
        }
        .tag(tag)
        .contextMenu {
            Button(model.pinnedHosts.contains(h.name) ? "Unpin" : "Pin") {
                if model.pinnedHosts.contains(h.name) { model.pinnedHosts.removeAll { $0 == h.name } }
                else { model.pinnedHosts.append(h.name) }
            }
            Button("Bypass SSL") {
                if !model.rules.sslBypass.contains(h.name) { model.rules.sslBypass.append(h.name) }
                model.showToast("\(h.name) added to SSL Bypass")
            }
            Button("Copy") { model.copy(h.name) }
            Button("Hide Domain") { model.hideDomain(h.name) }
        }
    }

    private func countBadge(_ n: Int) -> some View {
        Text("\(n)")
            .font(.system(size: 10.5, weight: .medium)).monospacedDigit()
            .foregroundStyle(.secondary)
            .contentTransition(.numericText())
    }

    private func row(_ title: String, _ symbol: String, _ count: Int?) -> some View {
        HStack {
            Label { Text(title).lineLimit(1).truncationMode(.middle) } icon: {
                Image(systemName: symbol).foregroundStyle(Theme.goldGradient)
            }
            Spacer()
            if let count { countBadge(count) }
        }
    }

    // Expanded nodes are kept between launches
    private var expandedSet: Set<String> { Set(expandedRaw.split(separator: "|").map(String.init)) }

    private func expanded(_ key: String) -> Binding<Bool> {
        Binding(get: { expandedSet.contains(key) }, set: { setExpanded(key, $0) })
    }

    private func setExpanded(_ key: String, _ on: Bool) {
        var set = expandedSet
        if on { set.insert(key) } else { set.remove(key) }
        expandedRaw = set.sorted().joined(separator: "|")
    }

    /// A click on the name works like the arrow: opens or closes the row, and selects it.
    private func activate(_ item: SidebarItem, expanding key: String, also extra: String? = nil) {
        if model.sidebar != item { model.sidebar = item }
        let open = !expandedSet.contains(key)
        setExpanded(key, open)
        if open, let extra, !expandedSet.contains(extra) { setExpanded(extra, true) }
    }

    private func toggle(_ key: String) { setExpanded(key, !expandedSet.contains(key)) }

    private func expandAll(_ on: Bool) {
        if !on { expandedRaw = ""; return }
        var set = expandedSet
        for d in model.deviceTree {
            set.insert(d.key)
        }
        expandedRaw = set.sorted().joined(separator: "|")
    }
}

// MARK: - Table

struct FlowTable: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var model = model
        Group {
            if model.rows.isEmpty {
                EmptyState(symbol: "dot.radiowaves.left.and.right",
                           title: model.recording ? "Waiting for requests…" : "Recording paused",
                           subtitle: model.settings.macCapture
                               ? "Mac traffic goes through Snifix while capturing is on. To connect an iPhone or Android, open Devices."
                               : "Connect an iPhone or Android in Devices — their requests appear here.")
            } else {
                Table(model.visibleRows, selection: $model.selection, sortOrder: $model.sortOrder) {
                    TableColumn("#", value: \.id) { r in
                        HStack(spacing: 4) {
                            StarCell(row: r, model: model)
                            Text("\(r.id)").foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                    .width(min: 58, ideal: 72, max: 100)
                    TableColumn("", value: \.statusCode) { r in StatusIcon(row: r) }
                        .width(22)
                    TableColumn("URL", value: \.url) { r in
                        HStack(spacing: 5) {
                            if r.isSSL { Image(systemName: "lock.fill").font(.system(size: 9)).foregroundStyle(Theme.gold.opacity(0.8)) }
                            Text(r.url).lineLimit(1).truncationMode(.middle)
                                .foregroundStyle(r.isTunnel ? .secondary : .primary)
                            if !r.ruleNames.isEmpty { Badge(text: r.ruleNames) }
                        }
                        .help(r.errorText.isEmpty ? r.url : r.errorText)
                    }
                    .width(min: 200, ideal: 520)
                    TableColumn("Host", value: \.host) { r in
                        Text(r.host).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    }
                    .width(min: 80, ideal: 160)
                    TableColumn("Method", value: \.method) { r in
                        Text(r.method).font(.system(size: 11, weight: .semibold, design: .rounded))
                            .foregroundStyle(Theme.methodColor(r.method))
                    }
                    .width(min: 44, ideal: 60, max: 80)
                    TableColumn("Protocol", value: \.protocolName) { r in
                        Text(r.protocolName).font(.system(size: 10.5, weight: .medium, design: .rounded))
                            .foregroundStyle(r.protocolName.hasPrefix("h2") ? Theme.gold : .secondary)
                    }
                    .width(min: 40, ideal: 56, max: 80)
                    TableColumn("Status", value: \.statusCode) { r in
                        Text(r.statusText).monospacedDigit()
                            .foregroundStyle(Theme.statusColor(r.statusCode, failed: r.isFailed))
                    }
                    .width(min: 40, ideal: 58, max: 110)
                    TableColumn("Time", value: \.startedAt) { r in
                        Text(timeFormatter.string(from: r.startedAt)).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .width(min: 70, ideal: 90, max: 110)
                    TableColumn("Duration", value: \.duration) { r in
                        Text(formatDuration(r.duration)).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .width(min: 50, ideal: 66, max: 100)
                    TableColumn("Size", value: \.responseSize) { r in
                        Text(formatBytes(r.responseSize)).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .width(min: 50, ideal: 70, max: 100)
                }
                .contextMenu(forSelectionType: Int.self) { ids in
                    FlowContextMenu(ids: ids)
                } primaryAction: { ids in
                    if let id = ids.first, let f = model.flows[id], ComposeState.shared.load(f) {
                        openWindow(id: "compose")
                    }
                }
                .tableStyle(.inset(alternatesRowBackgrounds: true))
                .scrollContentBackground(.hidden)
                .onDeleteCommand { model.remove(model.selection) }
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.3), value: model.rows.isEmpty)
    }
}

struct StatusIcon: View {
    let row: FlowRow

    var body: some View {
        // Every state uses the same 14 pt box, centered in the column
        ZStack {
            if row.isFailed {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
            } else if row.isPaused {
                Image(systemName: "pause.circle.fill").foregroundStyle(Theme.gold).symbolEffect(.pulse)
            } else if row.isWebSocket {
                Image(systemName: "bolt.circle.fill").foregroundStyle(.purple)
            } else if row.isTunnel {
                Image(systemName: "lock.circle").foregroundStyle(.secondary)
            } else if row.isActive {
                ProgressView().controlSize(.mini).scaleEffect(0.75)
            } else {
                Circle().fill(Theme.statusColor(row.statusCode)).frame(width: 7, height: 7)
            }
        }
        .font(.system(size: 12))
        .frame(width: 14, height: 14)
        .frame(maxWidth: .infinity, alignment: .center)
    }
}

struct FlowContextMenu: View {
    let ids: Set<Int>
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let flows = ids.compactMap { model.flows[$0] }.sorted { $0.id < $1.id }
        if let f = flows.first {
            Button("Copy URL") { model.copy(flows.map(\.request.url).joined(separator: "\n")) }
            Button("Copy as cURL") { model.copy(Export.curl(f.request), note: "cURL copied") }
            Button("Copy for Jira") { model.copyForJira(f) }
            Button("Open in Postix") { model.openInPostix(f) }
            if let res = f.response {
                Button("Copy Response Body") {
                    model.copy(String(decoding: BodyCodec.decoded(res.body, headers: res.headers), as: UTF8.self))
                }
            }
            Divider()
            Button("Repeat") { model.repeatRequest(flows) }
            Button("Edit & Send…") {
                if ComposeState.shared.load(f) { openWindow(id: "compose") }
            }
            Menu("Simulate") {
                ForEach(AppModel.Simulation.allCases) { s in
                    Button(s.title) { model.simulate(s, for: f) }
                }
                if model.isSimulating(f) {
                    Divider()
                    Button("Stop Simulating") { model.stopSimulating(f) }
                }
            }
            Button("Mock Sequence (500, Then This Response)…") {
                let rule = model.makeSequenceRule(from: f)
                model.addRule(rule)
                RulesState.shared.tool = RulesTool(kind: .mapLocal)
                RulesState.shared.selectedRule = rule.id
                openWindow(id: "rules")
            }
            Menu("Scenario") {
                Button { model.activateScenario(nil) } label: {
                    if model.activeScenario == nil { Label("Off", systemImage: "checkmark") } else { Text("Off") }
                }
                ForEach(model.scenarios) { g in
                    Button { model.activateScenario(g.id) } label: {
                        if g.id == model.activeScenario?.id { Label(g.name, systemImage: "checkmark") } else { Text(g.name) }
                    }
                }
                Divider()
                Menu("Mock This Response in") {
                    ForEach(model.scenarios) { g in
                        Button(g.name) { model.addMock(from: f, to: g.id) }
                    }
                    Button("New Scenario…") { model.addMock(from: f, to: model.newScenario()) }
                }
            }
            Button("Script for This Request…") { create(.script, f) }
            Button("Map Local (Mock Response)…") { create(.mapLocal, f) }
            Divider()
            Menu("Create Rule") {
                Button("Map Local") { create(.mapLocal, f) }
                Button("Map Remote") { create(.mapRemote, f) }
                Button("Rewrite") { create(.rewrite, f) }
                Button("Breakpoint") { create(.breakpoint, f) }
                Button("Script") { create(.script, f) }
                Button("Block") { create(.block, f) }
                Button("Network Conditions") { create(.throttle, f) }
            }
            Divider()
            Button(flows.allSatisfy { $0.starred == true } ? "Remove Star" : "Star") { model.toggleStar(Set(flows.map(\.id))) }
            Button((f.note ?? "").isEmpty ? "Add Note…" : "Edit Note…") { model.noteEditingID = f.id }
            if flows.count == 2 {
                Button("Compare") { model.comparePair = ComparePair(a: flows[0].id, b: flows[1].id) }
            }
            Button("Hide \(f.request.host)") { model.hideDomain(f.request.host) }
            Button(model.searchBodies ? "Stop Searching Inside Bodies" : "Search Inside Bodies") { model.searchBodies.toggle() }
            Button(model.checkResponses ? "Stop Checking Responses" : "Check Responses") { model.checkResponses.toggle() }
            Divider()
            Button(model.pinnedHosts.contains(f.request.host) ? "Unpin Domain" : "Pin Domain") {
                if model.pinnedHosts.contains(f.request.host) { model.pinnedHosts.removeAll { $0 == f.request.host } }
                else { model.pinnedHosts.append(f.request.host) }
            }
            Button("Bypass SSL for \(f.request.host)") {
                if !model.rules.sslBypass.contains(f.request.host) { model.rules.sslBypass.append(f.request.host) }
                model.showToast("\(f.request.host) added to SSL Bypass")
            }
            Divider()
            Button("Export as HAR…") { exportHAR(flows) }
            Button("Delete", role: .destructive) { model.remove(ids) }
        }
    }

    private func create(_ kind: RuleKind, _ f: FlowData) {
        let rule = model.makeRule(kind: kind, from: f)
        model.addRule(rule)
        RulesState.shared.tool = RulesTool(kind: kind)
        RulesState.shared.selectedRule = rule.id
        openWindow(id: "rules")
    }

    private func exportHAR(_ flows: [FlowData]) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Snifix.har"
        panel.allowedContentTypes = [UTType(filenameExtension: "har") ?? .json]
        if panel.runModal() == .OK, let url = panel.url {
            guard let redact = HARPrompt.askRedact() else { return }
            SecureFile.write(Export.har(flows, redactSecrets: redact), to: url)
            model.showToast("Saved \(flows.count) requests")
        }
    }
}
