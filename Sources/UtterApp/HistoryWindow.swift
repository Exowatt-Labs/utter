import AppKit
import SwiftUI
import UtterCore

/// The voice clipboard: every transcript, searchable, grouped by day in US
/// Eastern time, each with Copy and Delete.
@MainActor
enum HistoryWindow {
    private static var window: NSWindow?

    static func show(state: AppState) {
        let window = self.window ?? makeWindow(state: state)
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private static func makeWindow(state: AppState) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 560),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.title = "Voice Clipboard"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: HistoryView(state: state))
        window.setContentSize(NSSize(width: 620, height: 560))
        window.center()
        return window
    }
}

enum Eastern {
    static let zone = TimeZone(identifier: "America/New_York")!

    static let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = zone
        return c
    }()

    static func formatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.timeZone = zone
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = format
        return f
    }

    static let day = formatter("EEEE, MMM d, yyyy")
    static let time = formatter("h:mm a")

    /// "Today", "Yesterday" or the date, for a day's header.
    static func dayTitle(_ date: Date, now: Date = Date()) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        return day.string(from: date)
    }
}

/// View state. (`@State` is a macro in this SDK that the Command Line Tools
/// cannot expand, so views keep their state in an ObservableObject.)
@MainActor
final class HistoryModel: ObservableObject {
    @Published var query = ""
    @Published var items: [Transcript] = []
    @Published var nextCursor: String?
    @Published var note: String?
    @Published var loading = false
}

struct HistoryView: View {
    @ObservedObject var state: AppState
    @StateObject private var model = HistoryModel()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search transcripts", text: $model.query)
                    .textFieldStyle(.plain)
                if model.loading { ProgressView().controlSize(.small) }
            }
            .padding(10)
            Divider()
            if let note = model.note {
                Text(note).font(.callout).foregroundStyle(.secondary).padding(8)
            }
            if model.items.isEmpty, !model.loading {
                Spacer()
                Text(model.query.isEmpty ? "Nothing dictated yet" : "No matches").foregroundStyle(.secondary)
                Spacer()
            } else {
                List {
                    ForEach(groups, id: \.title) { group in
                        Section(group.title) {
                            ForEach(group.items) { t in
                                HistoryRow(transcript: t, copy: { state.copy(t.finalText) }, delete: { delete(t) })
                            }
                        }
                    }
                    if model.nextCursor != nil {
                        Button("Load more") { Task { await load(more: true) } }
                            .buttonStyle(.link)
                    }
                }
                .listStyle(.inset)
            }
        }
        .frame(minWidth: 460, minHeight: 360)
        .task(id: model.query) {
            // Wait for typing to pause before asking Postgres.
            if !model.query.isEmpty { try? await Task.sleep(nanoseconds: 250_000_000) }
            guard !Task.isCancelled else { return }
            await load(more: false)
        }
        .onReceive(state.$recent) { _ in
            if model.query.isEmpty, state.transcripts == nil { model.items = state.recent }
        }
    }

    private struct Group {
        var title: String
        var items: [Transcript]
    }

    private var groups: [Group] {
        var out: [Group] = []
        for t in model.items {
            let title = Eastern.dayTitle(t.createdAt)
            if out.last?.title == title {
                out[out.count - 1].items.append(t)
            } else {
                out.append(Group(title: title, items: [t]))
            }
        }
        return out
    }

    private func load(more: Bool) async {
        guard let store = state.transcripts else {
            model.note = "Postgres is not available; showing this session's dictations."
            let q = model.query.lowercased()
            model.items = state.recent.filter { q.isEmpty || $0.finalText.lowercased().contains(q) }
            model.nextCursor = nil
            return
        }
        model.loading = true
        defer { model.loading = false }
        do {
            let page = try await store.search(
                query: model.query.isEmpty ? nil : model.query, since: nil, until: nil, app: nil,
                limit: 100, cursor: more ? model.nextCursor : nil
            )
            model.items = more ? model.items + page.items : page.items
            model.nextCursor = page.nextCursor
            model.note = nil
        } catch {
            model.note = "Couldn't load history: \(AppState.short(error))"
        }
    }

    private func delete(_ t: Transcript) {
        Task {
            do {
                if let store = state.transcripts { _ = try await store.delete(id: t.id) }
                model.items.removeAll { $0.id == t.id }
                await state.refreshRecent()
            } catch {
                model.note = "Couldn't delete: \(AppState.short(error))"
            }
        }
    }
}

private struct HistoryRow: View {
    let transcript: Transcript
    let copy: () -> Void
    let delete: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(meta).font(.caption).foregroundStyle(.secondary)
                Text(transcript.finalText)
                    .lineLimit(6)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 8)
            Button(action: copy) { Image(systemName: "doc.on.doc") }
                .buttonStyle(.borderless)
                .help("Copy")
            Button(action: delete) { Image(systemName: "trash") }
                .buttonStyle(.borderless)
                .help("Delete")
        }
        .padding(.vertical, 3)
    }

    private var meta: String {
        var parts = [Eastern.time.string(from: transcript.createdAt) + " ET"]
        if let app = transcript.appName, !app.isEmpty { parts.append(app) }
        return parts.joined(separator: " · ")
    }
}
