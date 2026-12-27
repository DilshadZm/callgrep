import AppKit
import SwiftUI

/// A small floating window in the top-right corner (like a notification) that
/// can take keyboard input without bringing the whole app forward.
final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class PanelPresenter {
    private var panel: FloatingPanel?
    private var timeoutWork: DispatchWorkItem?
    /// Panels on screen now, so a new one opens below them instead of on top.
    private static var open: [ObjectIdentifier: NSPanel] = [:]

    var isShowing: Bool { panel != nil }

    func show<Content: View>(_ content: Content, takeFocus: Bool, autoClose: TimeInterval?, onTimeout: (() -> Void)? = nil) {
        close()
        let hosting = NSHostingView(rootView: content.padding(14).frame(width: 340))
        hosting.safeAreaRegions = [] // no gap at the top for the hidden title bar
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize

        let panel = FloatingPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.contentView = hosting

        if let screen = NSScreen.main {
            let visible = screen.visibleFrame
            let top = visible.maxY - 12
            let lowest = Self.open.values.filter { $0.screen == screen }.map(\.frame.minY).min()
            var y = (lowest.map { $0 - 10 } ?? top) - size.height
            if y < visible.minY { y = top - size.height } // no room left
            panel.setFrameOrigin(NSPoint(x: visible.maxX - size.width - 12, y: y))
        }

        if takeFocus {
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.orderFrontRegardless()
        }
        self.panel = panel
        Self.open[ObjectIdentifier(self)] = panel

        if let autoClose {
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { // the work item runs on the main queue
                    guard let self, self.panel === panel else { return }
                    self.close()
                    onTimeout?()
                }
            }
            timeoutWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + autoClose, execute: work)
        }
    }

    func close() {
        timeoutWork?.cancel()
        timeoutWork = nil
        panel?.orderOut(nil)
        panel = nil
        Self.open[ObjectIdentifier(self)] = nil
    }
}

/// The app icon and title every panel starts with, so it's clear which app is asking.
struct PanelHeader: View {
    let title: String
    var symbol: String?

    var body: some View {
        HStack(spacing: 8) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)
            Text(title)
                .font(.headline)
            if let symbol {
                Image(systemName: symbol)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
    }
}

// MARK: - Notice

struct NoticeView: View {
    let title: String
    let message: String
    let symbol: String
    let closeTitle: String
    let actionTitle: String?
    let onAction: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PanelHeader(title: title, symbol: symbol)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(closeTitle, action: onClose)
                if let actionTitle {
                    Button(actionTitle, action: onAction)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
    }
}

// MARK: - After a call

struct CallCardView: View {
    let title: String
    let client: String?
    let onOpen: () -> Void
    let onSend: (ClaudeHandoff.Session) -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                PanelHeader(title: "Your call is ready")
                Spacer()
                Button(action: onClose) { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help("Close")
            }
            HStack(alignment: .top) {
                Text(client.map { "\($0) · \(title)" } ?? title)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer()
                Button("Transcript", action: onOpen)
                    .fixedSize()
            }
            Divider()
            Text("Continue in Claude Code")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Button("New Session") { onSend(.new) }
                    .fixedSize()
                Menu("Add to Session") {
                    Button("Latest in This Project") { onSend(.latest) }
                    Button("Choose…") { onSend(.choose) }
                }
                .fixedSize()
            }
        }
    }
}

// MARK: - "Record this call?"

struct RecordPromptView: View {
    let appName: String
    let meetingTitle: String?
    let onRecord: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PanelHeader(title: "Record this call?")
            Text(meetingTitle.map { "\(appName): \($0)" } ?? "\(appName) started using your microphone.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            HStack {
                Spacer()
                Button("Not Now", action: onDismiss)
                Button("Record", action: onRecord)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}

// MARK: - Bookmark

struct BookmarkView: View {
    let timeText: String
    let onSave: (_ label: String?, _ note: String?) -> Void

    @State private var note = ""
    @State private var label: String?
    private let labels = ["Bug", "Feature", "Decision", "To-do", "Question"]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PanelHeader(title: "Bookmark at \(timeText)", symbol: "bookmark.fill")
            HStack(spacing: 6) {
                ForEach(labels, id: \.self) { item in
                    Button(item) { label = (label == item ? nil : item) }
                        .buttonStyle(.bordered)
                        .tint(label == item ? Color.accentColor : Color.gray)
                        .controlSize(.small)
                }
            }
            TextField("Optional note", text: $note)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
            HStack {
                Text("Saved already. Add a label or note if you like.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Done", action: save)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func save() {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        onSave(label?.lowercased(), trimmed.isEmpty ? nil : trimmed)
    }
}

// MARK: - Client tag

struct ClientTagView: View {
    let callName: String
    let clients: [String]
    let current: String?
    let onSave: (String?) -> Void
    let onSkip: () -> Void

    @State private var selection = ""
    @State private var newClient = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PanelHeader(title: "Which client was this call for?")
            Text(callName)
                .font(.caption)
                .foregroundStyle(.secondary)
            if !clients.isEmpty {
                Picker("Client", selection: $selection) {
                    Text("Choose…").tag("")
                    ForEach(clients, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden()
            }
            TextField(clients.isEmpty ? "Client name" : "…or type a new client", text: $newClient)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
            HStack {
                if current != nil {
                    Button("Remove Tag") { onSave(nil) }
                }
                Spacer()
                Button("Skip", action: onSkip)
                Button("Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(selection.isEmpty && newClient.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .onAppear { selection = current.flatMap { clients.contains($0) ? $0 : nil } ?? "" }
    }

    private func save() {
        let typed = newClient.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = typed.isEmpty ? selection : typed
        if !value.isEmpty { onSave(value) }
    }
}
