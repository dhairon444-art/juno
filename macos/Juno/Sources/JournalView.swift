import AppKit
import SwiftUI

/// The Journal tab: today's daily note from the vault (Journal/YYYY/MM/YYYY-MM-DD.md), rendered,
/// with the previous days one click away. The engine writes and updates the note through the day.
struct JournalView: View {
    @State private var days: [URL] = []
    @State private var selected: URL?
    @State private var text = ""
    @ObservedObject private var sizes = PaneSizes.shared

    static var root: URL { Vault.url.appendingPathComponent("Journal", isDirectory: true) }

    var body: some View {
        // v0.10.4: the day list is dragged wider or narrower from its edge, and remembered.
        HStack(spacing: 0) {
            List(selection: $selected) {
                if days.isEmpty {
                    Text("Your journal starts with today's first conversation.").foregroundStyle(.secondary)
                }
                ForEach(days, id: \.self) { u in
                    Text(Self.title(u)).tag(u)
                }
            }
            .amoledList()
            .frame(width: sizes.width(.journalList))
            PaneDivider(direction: .columns, current: { sizes.width(.journalList) },
                        update: { sizes.setWidth(.journalList, $0) }, onEnd: sizes.save,
                        onDoubleClick: { sizes.resetWidth(.journalList) })
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let u = selected {
                        HStack {
                            Text(Self.title(u)).font(.title2.weight(.semibold))
                            Spacer()
                            Button { NSWorkspace.shared.open(u) } label: { Image(systemName: "arrow.up.forward.app") }
                                .help("Open in Obsidian or your editor")
                        }
                        ReplyView(markdown: Self.body(text))
                    }
                }
                .padding(20)
                .frame(maxWidth: 760, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        }
        .onAppear(perform: load)
        .onChange(of: selected) { _, u in text = u.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "" }
        .onReceive(NotificationCenter.default.publisher(for: .junoFiled)) { _ in load() }
    }

    private func load() {
        let fm = FileManager.default
        var out: [URL] = []
        if let e = fm.enumerator(at: Self.root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for case let u as URL in e where u.pathExtension == "md" && u.lastPathComponent.range(of: #"^\d{4}-\d{2}-\d{2}\.md$"#, options: .regularExpression) != nil {
                out.append(u)
            }
        }
        days = out.sorted { $0.lastPathComponent > $1.lastPathComponent }
        if selected == nil || !days.contains(selected!) { selected = days.first }
        text = selected.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
    }

    static func title(_ u: URL) -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        guard let d = f.date(from: u.deletingPathExtension().lastPathComponent) else { return u.lastPathComponent }
        return d.formatted(.dateTime.weekday(.wide).day().month(.wide))
    }

    /// The note without its frontmatter (shown as the page itself).
    static func body(_ s: String) -> String {
        guard s.hasPrefix("---"), let end = s.range(of: "\n---", range: s.index(s.startIndex, offsetBy: 3)..<s.endIndex) else { return s }
        return String(s[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
