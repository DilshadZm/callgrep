import AppKit
import SwiftUI

@main
struct CallgrepApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = RecorderModel.shared

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: model)
        } label: {
            MenuBarLabel(model: model)
        }
        .menuBarExtraStyle(.menu)

        Window("Callgrep Settings", id: "settings") {
            SettingsView(model: model)
        }
        .windowResizability(.contentSize)
        .windowToolbarStyle(.unified)
        .defaultLaunchBehavior(.suppressed)
    }
}

/// The icon (and timer while recording) shown in the menu bar.
struct MenuBarLabel: View {
    @ObservedObject var model: RecorderModel

    var body: some View {
        if model.isRecording {
            // One Text with an inline symbol renders reliably in the menu bar.
            Text("\(Image(systemName: "record.circle.fill")) \(model.elapsedText)")
        } else if model.isBusy {
            Image(systemName: "ellipsis.circle")
        } else {
            Image(systemName: "record.circle")
        }
    }
}

/// The dropdown menu.
struct MenuContent: View {
    @ObservedObject var model: RecorderModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(primaryTitle) {
            model.toggleRecording()
        }
        .disabled(model.isBusy)

        if model.isRecording {
            Button("Add Bookmark  \(model.bookmarkShortcut.display)") { model.addBookmark() }
        }

        if let error = model.errorMessage {
            Divider()
            Text(error)
            if error.contains("Screen & System Audio") {
                Button("Open Screen Recording Settings…") { model.openScreenRecordingSettings() }
            }
            if error.contains("Microphone permission") {
                Button("Open Microphone Settings…") { model.openMicrophoneSettings() }
            }
        } else if let status = model.statusMessage {
            Divider()
            Text(status)
        }
        if let transcription = model.transcriptionStatus {
            Text(transcription)
        }
        if let problem = model.shortcutProblem {
            Text(problem)
        }

        Divider()

        if !model.allCalls.isEmpty {
            Menu("Recent Calls") {
                ForEach(model.allCalls.prefix(10)) { call in
                    CallMenu(model: model, call: call, title: call.client.map { "\(call.name) · \($0)" } ?? call.name)
                }
            }
        }
        Menu("Clients") {
            ForEach(ClientCalls.group(model.allCalls, clients: model.clients.map(\.name))) { group in
                Menu("\(group.client ?? "No Client") (\(group.calls.count))") {
                    ForEach(group.calls.prefix(Self.callsPerClient)) { call in
                        CallMenu(model: model, call: call, title: call.name)
                    }
                    if group.calls.count > Self.callsPerClient {
                        Button("Older Calls in the Recordings Folder…") { model.openSaveFolder() }
                    }
                    if let index = model.clientIndex(group.client) {
                        Divider()
                        Text("Project folder: \(model.clients[index].folderText)")
                        Button(model.clients[index].projectFolder == nil ? "Choose Project Folder…" : "Change Project Folder…") {
                            model.changeProjectFolder(of: model.clients[index].id)
                        }
                    }
                }
            }
            Divider()
            Button("Manage Clients…") { openSettings(.clients) }
        }
        Button("Open Recordings Folder") { model.openSaveFolder() }
        if model.lastResult != nil {
            Button("Show Last Recording in Finder") { model.revealLastRecording() }
        }

        Divider()

        Toggle("Record Screen", isOn: $model.recordVideo)
            .disabled(model.isRecording || model.isBusy)
        Toggle("Record My Microphone", isOn: $model.recordMicrophone)
            .disabled(model.isRecording || model.isBusy)
        Toggle("Ask to Record When a Call Starts", isOn: $model.askWhenCallStarts)
        Toggle("Transcribe After Each Call", isOn: $model.autoTranscribe)
        LanguagePicker(title: "Call Language", language: $model.transcriptionLanguage)
        if Sarvam.isAutomatic(turnedOn: model.sarvamForMalayalam, language: model.transcriptionLanguage) {
            Text("Calls are sent to Sarvam while this is Malayalam")
        }

        Button("Set Up Callgrep…") {
            OnboardingPresenter.shared.show(model: model)
        }
        Button("Settings…") { openSettings(model.settingsTab) }
        .keyboardShortcut(",")

        Divider()

        Button("Quit Callgrep") {
            NSApp.terminate(nil) // AppDelegate saves a running recording first
        }
        .keyboardShortcut("q")
    }

    private static let callsPerClient = 25

    private func openSettings(_ tab: SettingsTab) {
        model.settingsTab = tab
        openWindow(id: "settings")
        NSApp.activate()
    }

    private var primaryTitle: String {
        switch model.state {
        case .idle: return "Start Recording  \(model.recordShortcut.display)"
        case .starting: return "Starting…"
        case .recording: return "Stop Recording (\(model.elapsedText))"
        case .stopping: return "Saving…"
        }
    }
}

/// What you can do with one call. Used under Recent Calls and Calls by Client.
private struct CallMenu: View {
    @ObservedObject var model: RecorderModel
    let call: CallSummary
    let title: String

    var body: some View {
        Menu(title) {
            Button("Open Transcript") { model.openTranscript(for: call.name) }
                .disabled(!call.hasTranscript)
            Menu("Continue in Claude Code") {
                Button("New Session") { model.sendToClaude(name: call.name, session: .new) }
                Button("Latest Session in This Project") { model.sendToClaude(name: call.name, session: .latest) }
                Button("Choose a Session…") { model.sendToClaude(name: call.name, session: .choose) }
            }
            .disabled(!call.hasTranscript)
            Button(call.client == nil ? "Tag Client…" : "Change Client…") {
                model.showTagPanel(for: call.name)
            }
            Button("Transcribe Again") { model.transcribeAgain(name: call.name) }
            if model.hasSarvamKey {
                Button("Transcribe with Sarvam (Malayalam)…") { model.transcribeWithSarvam(name: call.name) }
            }
        }
    }
}
