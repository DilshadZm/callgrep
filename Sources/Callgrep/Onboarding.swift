import AppKit
import AVFoundation
import CoreGraphics
import SwiftUI
import UserNotifications

/// Shows the setup window. It opens by itself until it has been finished once.
@MainActor
final class OnboardingPresenter {
    static let shared = OnboardingPresenter()
    private var window: NSWindow?

    /// `step` counts from 0; 2 is the page that installs tools and models.
    func show(model: RecorderModel, step: Int = 0) {
        if step > 0 { // open on that page, even if the window is already up
            window?.close()
            window = nil
        }
        if window == nil {
            let view = OnboardingView(model: model, step: step) { [weak self] in
                model.defaults.set(true, forKey: RecorderModel.Keys.finishedSetup)
                self?.window?.close()
                self?.window = nil
            }
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "Set Up Callgrep"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            self.window = window
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}

/// What macOS has allowed so far.
@MainActor
final class PermissionStatus: ObservableObject {
    @Published var screen = false
    @Published var microphone = false
    @Published var notifications = false
    @Published var missing: [SetupItem] = []

    func refresh(whisperModel: String) async {
        screen = CGPreflightScreenCaptureAccess()
        microphone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        missing = SetupCheck.missing(whisperModel: whisperModel)
        if Bundle.main.bundleIdentifier != nil {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            notifications = settings.authorizationStatus == .authorized
        }
    }
}

struct OnboardingView: View {
    @ObservedObject var model: RecorderModel
    let onFinish: () -> Void

    @StateObject private var status = PermissionStatus()
    @State private var step: Int
    @State private var askedForScreen = false
    @State private var opensAtLogin = false

    init(model: RecorderModel, step: Int, onFinish: @escaping () -> Void) {
        self.model = model
        self.onFinish = onFinish
        _step = State(initialValue: step)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            switch step {
            case 0: welcome
            case 1: permissions
            case 2: transcription
            case 3: connect
            default: howToUse
            }
            Spacer(minLength: 0)
            Divider()
            HStack {
                Text("Step \(step + 1) of 5")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if step > 0 { Button("Back") { step -= 1 } }
                if step < 4 {
                    Button("Continue") { step += 1 }
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Done", action: onFinish)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24)
        .frame(width: 540, height: 520)
        .task {
            opensAtLogin = model.opensAtLogin
            while !Task.isCancelled { // rows turn green as soon as something is allowed or installed
                await status.refresh(whisperModel: model.whisperModel)
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
    }

    // MARK: - 1. Welcome

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 64, height: 64)
                    .accessibilityHidden(true)
                heading("Never lose what was said on a call", "Callgrep remembers your calls, so you don't have to take notes.")
            }
            InfoRow(symbol: "record.circle", title: "Records your calls",
                    detail: "Works with Google Meet, Teams, Zoom, WhatsApp and most other call apps.")
            InfoRow(symbol: "text.bubble", title: "Writes down who said what",
                    detail: "Each call becomes text, with your words and the other side's kept apart.")
            InfoRow(symbol: "magnifyingglass", title: "Helps you find it later",
                    detail: "Connect an AI tool and ask it things like \u{201C}What did the client want changed?\u{201D}")
            InfoRow(symbol: "lock", title: "Keeps calls on your Mac",
                    detail: "Nothing is sent anywhere unless you choose an online service or connect an AI tool.")
        }
    }

    // MARK: - 2. Permissions

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 16) {
            heading("Let Callgrep hear your calls", "macOS asks you to allow each of these once.")
            SetupRow(done: status.screen, title: "Screen & System Audio Recording",
                     detail: "Records the screen and the other people on the call.") {
                Button("Allow") {
                    askedForScreen = true
                    if !CGRequestScreenCaptureAccess() { model.openScreenRecordingSettings() }
                }
            }
            if askedForScreen, !status.screen {
                HStack {
                    Text("Turn on Callgrep in System Settings, then reopen the app. Already on? Turn it off and on again.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Reopen Callgrep", action: reopen)
                }
                .padding(.leading, 30)
            }
            SetupRow(done: status.microphone, title: "Microphone", detail: "Records your voice on its own track.") {
                Button("Allow") {
                    if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                        Task { _ = await AVCaptureDevice.requestAccess(for: .audio) }
                    } else {
                        model.openMicrophoneSettings()
                    }
                }
            }
            SetupRow(done: status.notifications, title: "Notifications (optional)",
                     detail: "Tells you when a recording is saved.") {
                Button("Allow") {
                    Task {
                        let center = UNUserNotificationCenter.current()
                        let allowed = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
                        if !allowed, let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
            }
        }
    }

    // MARK: - 3. Transcription

    private var transcription: some View {
        VStack(alignment: .leading, spacing: 14) {
            heading("Turn calls into text", "Free tools do this on your Mac, so your audio stays here.")
            ForEach(SetupItem.allCases) { item in
                SetupRow(done: !status.missing.contains(item), title: item.title, detail: item.detail) {
                    Text("Missing")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if !status.missing.isEmpty {
                HStack {
                    Button("Install What's Missing", action: install)
                    Text("A Terminal window opens and downloads them for you. It needs Homebrew, a free installer from brew.sh.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            LanguagePicker(title: "Language on your calls", language: $model.transcriptionLanguage)
            .frame(maxWidth: 340)
            TextField("Your name", text: $model.myName, prompt: Text("Shown next to your words"))
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 340)
            Text("If you mostly speak one language on calls, choose it for better results. Your name appears next to your words.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - 4. AI tool

    private var connect: some View {
        VStack(alignment: .leading, spacing: 16) {
            heading("Connect your AI tool (optional)", "It can then answer questions about your calls and turn them into tasks.")
            MCPConnectView()
            InfoRow(symbol: "text.magnifyingglass", title: "Then just ask",
                    detail: "\u{201C}What did we agree on in my last call?\u{201D}")
            InfoRow(symbol: "hand.raised", title: "You stay in control",
                    detail: "It can read your calls but can't delete them without asking you. "
                        + "If it runs online, the text it reads is sent to that service.")
        }
    }

    // MARK: - 5. How to use it

    private var howToUse: some View {
        VStack(alignment: .leading, spacing: 14) {
            heading("How to use it", "Look for the small record circle at the top of your screen.")
            InfoRow(symbol: "1.circle.fill", title: "Join your call as usual",
                    detail: "Callgrep notices and asks if you want to record. You can also click the circle"
                        + (model.recordShortcut.modifiers == .off ? "." : ", or press \(model.recordShortcut.display)."))
            InfoRow(symbol: "2.circle.fill", title: "Mark what matters",
                    detail: model.bookmarkShortcut.modifiers == .off
                        ? "Choose Add Bookmark in the menu when something important is said."
                        : "Press \(model.bookmarkShortcut.display) when something important is said, so you can find it later.")
            InfoRow(symbol: "3.circle.fill", title: "Hang up",
                    detail: "If you started from that question, recording stops by itself. Otherwise, click the circle to stop.")
            InfoRow(symbol: "4.circle.fill", title: "Read it, or hand it to your AI tool",
                    detail: "A card appears when the text is ready. You can connect more AI tools in Settings > Search & AI Tools.")
            Toggle("Open Callgrep when I log in, so it can notice my calls", isOn: Binding(
                get: { opensAtLogin },
                set: { on in
                    model.setOpensAtLogin(on)
                    opensAtLogin = model.opensAtLogin
                }
            ))
            Text("Tell people before you record them. In some places the law requires everyone to agree.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Actions

    private func heading(_ title: String, _ subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.title2.bold())
            Text(subtitle)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func install() {
        do {
            try FileManager.default.createDirectory(at: SetupCheck.modelFolder, withIntermediateDirectories: true)
            try TerminalScript.open(SetupCheck.installScript(for: status.missing, whisperModel: model.whisperModel,
                                                             modelFolder: SetupCheck.modelFolder.path))
        } catch {
            model.showNotice("Couldn't open Terminal", error.localizedDescription)
        }
    }

    /// macOS only applies the screen recording permission after a restart of the app.
    private func reopen() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; open \"$0\"",
                             Bundle.main.bundlePath, String(ProcessInfo.processInfo.processIdentifier)]
        do {
            try process.run()
            NSApp.terminate(nil)
        } catch {
            model.showNotice("Couldn't reopen", "Quit Callgrep from the menu bar and open it again.")
        }
    }
}

private struct InfoRow: View {
    let symbol: String
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(Color.accentColor)
                .frame(width: 26)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.medium)
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct SetupRow<Action: View>: View {
    let done: Bool
    let title: String
    let detail: String?
    @ViewBuilder let action: () -> Action

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(done ? Color.green : Color.secondary)
                .accessibilityLabel(done ? "Done" : "Not done")
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if !done { action() }
        }
    }
}
