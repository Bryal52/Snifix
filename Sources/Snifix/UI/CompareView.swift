import SwiftUI
import SnifixCore

struct DiffLine: Hashable {
    enum Kind { case same, removed, added }
    var kind: Kind
    var text: String
}

/// Line diff of two texts, merged into one list (removed lines from A, added lines from B).
enum FlowDiff {
    static let maxLines = 3000

    static func lineDiff(_ old: [String], _ new: [String]) -> [DiffLine] {
        let old = Array(old.prefix(maxLines)), new = Array(new.prefix(maxLines))
        let diff = new.difference(from: old)
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in diff {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var out: [DiffLine] = []
        var i = 0, j = 0
        while i < old.count || j < new.count {
            if i < old.count && removed.contains(i) {
                out.append(DiffLine(kind: .removed, text: old[i])); i += 1
            } else if j < new.count && inserted.contains(j) {
                out.append(DiffLine(kind: .added, text: new[j])); j += 1
            } else if i < old.count && j < new.count {
                out.append(DiffLine(kind: .same, text: old[i])); i += 1; j += 1
            } else if i < old.count {
                out.append(DiffLine(kind: .removed, text: old[i])); i += 1
            } else {
                out.append(DiffLine(kind: .added, text: new[j])); j += 1
            }
        }
        return out
    }

    static func lines(_ text: String) -> [String] {
        text.isEmpty ? [] : text.components(separatedBy: "\n")
    }

    static func headers(_ headers: [HTTPHeader]?) -> [String] {
        (headers ?? []).map { "\($0.name): \($0.value)" }.sorted { $0.lowercased() < $1.lowercased() }
    }

    static func body(_ data: Data?, headers: [HTTPHeader]?) -> [String] {
        guard let data, !data.isEmpty else { return [] }
        let decoded = BodyCodec.decoded(data, headers: headers ?? [])
        guard let text = String(data: decoded, encoding: .utf8) else { return ["<binary \(decoded.count) bytes>"] }
        return lines(JSONPretty.format(text))
    }
}

/// Compare two requests: request line, headers and bodies, response status, headers and body.
struct CompareView: View {
    let a: FlowData
    let b: FlowData
    var close: () -> Void
    @UIState private var onlyDifferences = false

    private struct Section: Identifiable {
        let title: String
        let lines: [DiffLine]
        var id: String { title }
        var changed: Bool { lines.contains { $0.kind != .same } }
    }

    /// One row on screen: a diff line or a "… N unchanged lines" marker.
    private enum Row: Hashable {
        case line(DiffLine)
        case collapsed(Int)
    }

    private var sections: [Section] {
        let ra = a.response, rb = b.response
        return [
            Section(title: "Request line", lines: FlowDiff.lineDiff(["\(a.request.method) \(a.request.url)"],
                                                                     ["\(b.request.method) \(b.request.url)"])),
            Section(title: "Request headers", lines: FlowDiff.lineDiff(FlowDiff.headers(a.request.headers), FlowDiff.headers(b.request.headers))),
            Section(title: "Request body", lines: FlowDiff.lineDiff(FlowDiff.body(a.request.body, headers: a.request.headers),
                                                                     FlowDiff.body(b.request.body, headers: b.request.headers))),
            Section(title: "Response status", lines: FlowDiff.lineDiff(ra.map { ["\($0.statusCode) \($0.reason)"] } ?? [],
                                                                        rb.map { ["\($0.statusCode) \($0.reason)"] } ?? [])),
            Section(title: "Response headers", lines: FlowDiff.lineDiff(FlowDiff.headers(ra?.headers), FlowDiff.headers(rb?.headers))),
            Section(title: "Response body", lines: FlowDiff.lineDiff(FlowDiff.body(ra?.body, headers: ra?.headers),
                                                                      FlowDiff.body(rb?.body, headers: rb?.headers))),
        ]
    }

    var body: some View {
        let all = sections
        VStack(alignment: .leading, spacing: 0) {
            header(changes: all.filter(\.changed).count)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(all) { section in sectionView(section) }
                }
                .padding(14)
            }
        }
        .frame(minWidth: 820, minHeight: 560)
        .background(Theme.background)
        .focusEffectDisabled()
    }

    private func header(changes: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Compare #\(a.id) → #\(b.id)").font(.system(size: 15, weight: .semibold))
                Text(changes == 0 ? "No differences" : changes == 1 ? "1 section differs" : "\(changes) sections differ")
                    .font(.system(size: 11.5)).foregroundStyle(changes == 0 ? Color.secondary : Theme.gold)
                Spacer()
                Toggle("Show only differences", isOn: $onlyDifferences).toggleStyle(.checkbox).font(.system(size: 12))
                Button("Close", action: close).keyboardShortcut(.cancelAction)
            }
            HStack(spacing: 6) {
                Text("−").foregroundStyle(.red)
                Text("#\(a.id)  \(a.request.method) \(a.request.url)").lineLimit(1).truncationMode(.middle)
            }
            .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Text("+").foregroundStyle(.green)
                Text("#\(b.id)  \(b.request.method) \(b.request.url)").lineLimit(1).truncationMode(.middle)
            }
            .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
        }
        .padding(14)
    }

    @ViewBuilder
    private func sectionView(_ section: Section) -> some View {
        let rows = rows(for: section.lines)
        if !(onlyDifferences && !section.changed) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(section.title.uppercased()).font(.system(size: 10.5, weight: .bold)).foregroundStyle(Theme.gold)
                    if !section.changed {
                        Text("same").font(.system(size: 10.5)).foregroundStyle(.secondary)
                    }
                }
                if rows.isEmpty {
                    Text("—").font(.system(size: 11.5, design: .monospaced)).foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(rows.enumerated()), id: \.offset) { _, row in rowView(row) }
                    }
                    .textSelection(.enabled)
                    .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.04)))
                }
            }
        }
    }

    private func rows(for lines: [DiffLine]) -> [Row] {
        var out: [Row] = []
        var run: [DiffLine] = []
        func flush() {
            if onlyDifferences {
                if !run.isEmpty { out.append(.collapsed(run.count)) }
            } else if run.count > 6 {
                out += run.prefix(3).map(Row.line)
                out.append(.collapsed(run.count - 6))
                out += run.suffix(3).map(Row.line)
            } else {
                out += run.map(Row.line)
            }
            run.removeAll()
        }
        for line in lines {
            if line.kind == .same { run.append(line) } else { flush(); out.append(.line(line)) }
        }
        flush()
        return out
    }

    @ViewBuilder
    private func rowView(_ row: Row) -> some View {
        switch row {
        case .collapsed(let n):
            Text("… \(n) unchanged \(n == 1 ? "line" : "lines")")
                .font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary)
                .padding(.horizontal, 8).padding(.vertical, 2)
        case .line(let line):
            HStack(alignment: .top, spacing: 6) {
                Text(line.kind == .removed ? "−" : line.kind == .added ? "+" : " ")
                    .foregroundStyle(line.kind == .removed ? Color.red : line.kind == .added ? Color.green : Color.secondary)
                Text(line.text.isEmpty ? " " : line.text)
                    .foregroundStyle(line.kind == .same ? Color.secondary : Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .font(.system(size: 11.5, design: .monospaced))
            .padding(.horizontal, 8).padding(.vertical, 1)
            .background(line.kind == .removed ? Color.red.opacity(0.14) : line.kind == .added ? Color.green.opacity(0.14) : Color.clear)
        }
    }
}
