import AppKit
import SwiftUI

/// The parts of "<name>.transcript.json" the window shows.
struct Transcript: Decodable {
    struct Segment: Decodable {
        let start: Double
        let speaker: String
        let source: String
        let text: String
    }

    struct Bookmark: Decodable {
        let t: Double
        let label: String?
        let note: String?
    }

    let segments: [Segment]
    let bookmarks: [Bookmark]?

    enum Row: Equatable {
        case speech(time: Double, speaker: String, isMe: Bool, text: String)
        case bookmark(time: Double, text: String)
    }

    /// Speech with each bookmark placed just before the first words after it, like the .md file.
    var rows: [Row] {
        var pending = (bookmarks ?? []).sorted { $0.t < $1.t }
        var rows: [Row] = []
        func add(_ mark: Bookmark) {
            let text = [mark.label, mark.note].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " - ")
            rows.append(.bookmark(time: mark.t, text: text.isEmpty ? "Bookmark" : text))
        }
        for segment in segments {
            while let mark = pending.first, mark.t <= segment.start {
                add(mark)
                pending.removeFirst()
            }
            rows.append(.speech(time: segment.start, speaker: segment.speaker,
                                isMe: segment.source == "mic", text: segment.text))
        }
        pending.forEach(add)
        return rows
    }
}

/// One window that shows the transcript opened last.
@MainActor
final class TranscriptPresenter {
    static let shared = TranscriptPresenter()
    private var window: NSWindow?

    func show(_ transcript: Transcript, title: String, client: String?, file: URL) {
        let view = TranscriptView(title: title, client: client, rows: transcript.rows, file: file)
        let window = self.window ?? NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 640),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false
        )
        window.contentView = NSHostingView(rootView: view)
        window.title = title
        window.isReleasedWhenClosed = false
        if self.window == nil { window.center() }
        self.window = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
}

struct TranscriptView: View {
    let title: String
    let client: String?
    let rows: [Transcript.Row]
    let file: URL
    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    if let client {
                        Text(client).font(.callout).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button(copied ? "Copied" : "Copy Text") {
                    guard let text = try? String(contentsOf: file, encoding: .utf8) else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    copied = true
                }
                Button("Show File") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
            }
            .padding(16)
            Divider()
            if rows.isEmpty {
                Text("No speech was detected in this call.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(rows.indices, id: \.self) { row(rows[$0]) }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(minWidth: 420, minHeight: 320)
    }

    @ViewBuilder
    private func row(_ row: Transcript.Row) -> some View {
        switch row {
        case let .speech(time, speaker, isMe, text):
            HStack(alignment: .top, spacing: 12) {
                timeLabel(time)
                VStack(alignment: .leading, spacing: 2) {
                    Text(speaker)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(isMe ? Color.accentColor : Color.secondary)
                    Text(text).textSelection(.enabled)
                }
            }
        case let .bookmark(time, text):
            HStack(spacing: 12) {
                timeLabel(time)
                Label(text, systemImage: "bookmark.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.orange)
            }
        }
    }

    private func timeLabel(_ time: Double) -> some View {
        Text(RecorderModel.format(seconds: time))
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .frame(width: 48, alignment: .trailing)
    }
}
