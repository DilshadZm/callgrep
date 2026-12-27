import AppKit
import SwiftUI

struct SettingsView: View {
    @ObservedObject var model: RecorderModel

    var body: some View {
        NavigationSplitView {
            List(selection: Binding<SettingsTab?>(
                get: { model.settingsTab },
                set: { if let tab = $0 { model.settingsTab = tab } }
            )) {
                ForEach(SettingsTab.allCases) { tab in
                    Label {
                        Text(tab.title)
                    } icon: {
                        // Coloured tiles, like System Settings.
                        Image(systemName: tab.symbol)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white)
                            .frame(width: 22, height: 22)
                            .background(tab.color.gradient, in: RoundedRectangle(cornerRadius: 5))
                    }
                    .padding(.vertical, 3)
                    .tag(tab)
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) { appHeader }
            .navigationSplitViewColumnWidth(215)
            .toolbar(removing: .sidebarToggle) // the list of sections should always be visible
        } detail: {
            page
                .navigationTitle(model.settingsTab.title)
                .disabled(model.isBusy)
                .toolbar {
                    // With a toolbar, macOS also gives the title and window buttons their full space.
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            OnboardingPresenter.shared.show(model: model)
                        } label: {
                            Label("Setup Guide", systemImage: "questionmark.circle")
                        }
                        .help("Open the setup guide")
                    }
                }
        }
        .frame(width: 840, height: 640)
    }

    private var appHeader: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 40, height: 40)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("Callgrep")
                    .font(.headline)
                if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                    Text("Version \(version)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 12)
    }

    @ViewBuilder private var page: some View {
        switch model.settingsTab {
        case .recording: RecordingSettings(model: model)
        case .calls: CallSettings(model: model)
        case .transcription: TranscriptionSettings(model: model)
        case .clients: ClientSettings(model: model)
        case .search: SearchSettings(model: model)
        }
    }
}

private extension SettingsTab {
    var color: Color {
        switch self {
        case .recording: return .red
        case .calls: return .gray
        case .transcription: return .blue
        case .clients: return .orange
        case .search: return .purple
        }
    }
}

// MARK: - Recording

private struct RecordingSettings: View {
    @ObservedObject var model: RecorderModel
    @State private var microphones: [RecorderModel.Microphone] = []
    @State private var displays: [RecorderModel.Display] = []

    var body: some View {
        Form {
            Section("Save to") {
                HStack {
                    Text((model.saveFolderPath as NSString).abbreviatingWithTildeInPath)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Change…") { model.chooseSaveFolder() }
                }
                if model.saveFolderPath != RecorderModel.defaultFolder.path {
                    Button("Use Default (Movies/Call Recordings)") {
                        model.saveFolderPath = RecorderModel.defaultFolder.path
                    }
                    .buttonStyle(.link)
                }
            }

            Section("What to record") {
                Toggle("Screen video", isOn: $model.recordVideo)
                Toggle("My microphone", isOn: $model.recordMicrophone)
                Toggle("Also save each audio source as its own .m4a file", isOn: $model.saveSeparateAudio)
                    .disabled(model.autoTranscribe)
                Text(model.autoTranscribe
                     ? "The .m4a files are always saved while transcription is on."
                     : "Call audio (everyone else) and your mic are always kept on separate tracks.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Microphone") {
                Picker("Input", selection: $model.microphoneID) {
                    Text("System Default").tag("")
                    ForEach(microphones) { mic in
                        Text(mic.name).tag(mic.id)
                    }
                }
                .disabled(!model.recordMicrophone)
            }

            Section("Video") {
                Picker("Display", selection: $model.displayID) {
                    Text("Main Display").tag(0)
                    ForEach(displays) { display in
                        Text(display.name).tag(Int(display.id))
                    }
                }
                Picker("Frame rate", selection: $model.framesPerSecond) {
                    Text("10 fps").tag(10)
                    Text("15 fps").tag(15)
                    Text("30 fps").tag(30)
                    Text("60 fps").tag(60)
                }
                Picker("Max width", selection: $model.maxVideoWidth) {
                    Text("1280 px (smallest files)").tag(1280)
                    Text("1920 px").tag(1920)
                    Text("2560 px").tag(2560)
                    Text("Full resolution").tag(0)
                }
            }
            .disabled(!model.recordVideo)

            Section("Old recordings") {
                Toggle("Move calls older than a set number of days to the Trash", isOn: $model.retentionEnabled)
                Stepper("Older than \(model.retentionDays) days", value: $model.retentionDays, in: 7...3650, step: 15)
                    .disabled(!model.retentionEnabled)
                Text("Off by default. Checked at launch and every 6 hours; files go to the Trash, not deleted outright.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Permissions") {
                HStack {
                    Button("Screen Recording…") { model.openScreenRecordingSettings() }
                    Button("Microphone…") { model.openMicrophoneSettings() }
                }
            }
        }
        .formStyle(.grouped)
        .disabled(model.isRecording)
        .onAppear {
            microphones = model.availableMicrophones()
            displays = model.availableDisplays()
        }
    }
}

// MARK: - Shortcuts & call detection

private struct CallSettings: View {
    @ObservedObject var model: RecorderModel

    var body: some View {
        Form {
            Section("Global shortcuts (work from any app)") {
                ShortcutPicker(title: "Start / stop recording", shortcut: $model.recordShortcut)
                ShortcutPicker(title: "Bookmark this moment", shortcut: $model.bookmarkShortcut)
                if let problem = model.shortcutProblem {
                    Text(problem).font(.caption).foregroundStyle(.red)
                }
                Text("A bookmark saves the time at once; a small panel then lets you add a label (bug, feature…) or a note.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("When a call starts") {
                Toggle("Open Callgrep when I log in",
                       isOn: Binding(get: { model.opensAtLogin }, set: { model.setOpensAtLogin($0) }))
                Toggle("Ask \"Record this call?\" when Teams, Zoom, Meet in a browser, etc. start using the mic",
                       isOn: $model.askWhenCallStarts)
                Toggle("Stop recording when that call app stops using the mic", isOn: $model.autoStopWhenCallEnds)
                Text("Only applies to recordings started from the \"Record this call?\" prompt.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct ShortcutPicker: View {
    let title: String
    @Binding var shortcut: Shortcut

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Picker("", selection: $shortcut.modifiers) {
                ForEach(Shortcut.Modifiers.allCases) { Text($0.symbols).tag($0) }
            }
            .labelsHidden()
            .frame(width: 90)
            Picker("", selection: $shortcut.key) {
                ForEach(Shortcut.keys, id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden()
            .frame(width: 60)
            .disabled(shortcut.modifiers == .off)
        }
    }
}

// MARK: - Transcription

private struct TranscriptionSettings: View {
    @ObservedObject var model: RecorderModel
    @State private var assemblyKey = ""
    @State private var sarvamKey = ""
    @State private var hfToken = ""

    var body: some View {
        Form {
            Section {
                Toggle("Transcribe every call when it ends", isOn: $model.autoTranscribe)
                Picker("Engine", selection: $model.transcriptionEngine) {
                    ForEach(TranscriptionEngine.allCases) { Text($0.title).tag($0) }
                }
                TextField("Your name in transcripts", text: $model.myName)
                LanguagePicker(title: "Language on your calls", language: $model.transcriptionLanguage)
                Text("If a call was in another language, change this, then choose Transcribe Again under Recent Calls.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Malayalam calls") {
                Toggle("Use Sarvam when the call language is Malayalam", isOn: $model.sarvamForMalayalam)
                    .disabled(!model.hasSarvamKey)
                Text("The models on your Mac handle Malayalam poorly. Sarvam does it well, but it's a paid cloud service: "
                     + "your mic and the call audio are uploaded to them. It costs \(Sarvam.costText(seconds: 3600)) for an hour. "
                     + "Calls in other languages aren't sent.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                SecureField(model.hasSarvamKey ? "API key (saved, type a new one to replace it)" : "API key from sarvam.ai",
                            text: $sarvamKey)
                HStack {
                    Button("Save Key") {
                        model.setAPIKey(Sarvam.keyName, sarvamKey)
                        sarvamKey = ""
                    }
                    .disabled(sarvamKey.trimmingCharacters(in: .whitespaces).isEmpty)
                    if model.hasSarvamKey {
                        Button("Remove Key") { model.setAPIKey(Sarvam.keyName, "") }
                    }
                }
                Text("Sarvam may keep your audio. To stop that, choose No retention under Settings > Workspace > Data policy on their site.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Who said what") {
                Text("Your mic is always labelled with your name and the call audio as the other side. "
                     + "WhisperX and AssemblyAI also tell several remote people apart (Speaker A, B…).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Remove the other side's voice when my mic picks it up", isOn: $model.removeEcho)
                Text("Helps when you take calls without headphones. The removed words are kept in the transcript's .json file.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Stepper(model.maxSpeakers == 0 ? "Remote speakers: let the engine decide"
                        : "Remote speakers: up to \(model.maxSpeakers)",
                        value: $model.maxSpeakers, in: 0...10)
            }

            switch model.transcriptionEngine {
            case .whispercpp:
                Section("whisper.cpp") {
                    Picker("Model", selection: $model.whisperModel) {
                        ForEach(SetupCheck.whisperModels, id: \.file) { Text($0.title).tag($0.file) }
                        if !SetupCheck.whisperModels.contains(where: { $0.file == model.whisperModel }) {
                            Text("Custom").tag(model.whisperModel)
                        }
                    }
                    TextField("Or your own model file", text: $model.whisperModel)
                    if !SetupCheck.isInstalled(.whisperModel, whisperModel: model.whisperModel) {
                        HStack {
                            Text("This model isn't on your Mac yet.")
                                .font(.caption)
                                .foregroundStyle(.red)
                            Spacer()
                            Button("Download…") { OnboardingPresenter.shared.show(model: model, step: 2) }
                        }
                    }
                }
            case .whisperx:
                Section("WhisperX") {
                    TextField("Model (tiny, base, small, medium, large-v3)", text: $model.whisperxModel)
                    SecureField("Hugging Face token (for speaker detection)", text: $hfToken)
                    Button("Save Token") { model.setAPIKey("HF_TOKEN", hfToken) }
                    Text("Needs `pip install whisperx`. Without a token it still transcribes, without telling remote speakers apart.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            case .assemblyai:
                Section("AssemblyAI") {
                    SecureField("API key", text: $assemblyKey)
                    Button("Save Key") { model.setAPIKey("ASSEMBLYAI_API_KEY", assemblyKey) }
                    Text("Audio is uploaded to AssemblyAI and billed per hour by them. The key is stored in your Keychain.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            assemblyKey = model.apiKey("ASSEMBLYAI_API_KEY")
            hfToken = model.apiKey("HF_TOKEN")
        }
    }
}

// MARK: - Clients

private struct ClientSettings: View {
    @ObservedObject var model: RecorderModel
    @State private var newName = ""

    var body: some View {
        Form {
            Section("Clients") {
                if model.clients.isEmpty {
                    Text("No clients yet. Add them here, or type one when a call ends.")
                        .foregroundStyle(.secondary)
                }
                ForEach($model.clients) { $client in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            TextField("Name", text: $client.name)
                                .frame(width: 180)
                            TextField("Extra words to match (comma-separated)", text: $client.keywords)
                            Button(role: .destructive) {
                                model.clients.removeAll { $0.id == client.id }
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                            .help("Remove this client")
                        }
                        HStack {
                            Text("Project folder: \(client.folderText)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(client.projectFolder ?? "Claude Code opens here for this client's calls")
                            Spacer()
                            Button(client.projectFolder == nil ? "Choose…" : "Change…") {
                                model.changeProjectFolder(of: client.id)
                            }
                            .controlSize(.small)
                        }
                    }
                }
                HStack {
                    TextField("New client", text: $newName)
                        .onSubmit(add)
                    Button("Add", action: add)
                        .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }

            Section("Tagging calls") {
                Toggle("Guess the client from the calendar event happening now", isOn: $model.useCalendarForClient)
                Toggle("Ask me which client when no match is found", isOn: $model.askForClientWhenUnknown)
                Text("The meeting window title (e.g. a Teams meeting name) is checked first, then the calendar. "
                     + "You can change any call's client later from the menu.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func add() {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        model.clients.append(ClientTag(name: name))
        newName = ""
    }
}

// MARK: - Search & AI Tools

private struct SearchSettings: View {
    @ObservedObject var model: RecorderModel
    @State private var keys: [String: String] = [:]

    private let keyNames: [(EmbeddingProvider, String)] = [
        (.openai, "OPENAI_API_KEY"), (.voyage, "VOYAGE_API_KEY"), (.gemini, "GEMINI_API_KEY"),
    ]

    var body: some View {
        Form {
            Section("Search across calls (embeddings)") {
                Picker("Provider", selection: $model.embeddingProvider) {
                    ForEach(EmbeddingProvider.allCases) { Text($0.title).tag($0) }
                }
                TextField("Model (leave empty for the default)", text: $model.embeddingModel)
                if let keyName = keyNames.first(where: { $0.0 == model.embeddingProvider })?.1 {
                    SecureField(keyName, text: Binding(
                        get: { keys[keyName] ?? "" },
                        set: { keys[keyName] = $0 }
                    ))
                    Button("Save Key") { model.setAPIKey(keyName, keys[keyName] ?? "") }
                }
                if model.embeddingProvider == .auto || model.embeddingProvider == .local {
                    Text("The local model needs `brew install llama.cpp` and a model file (see README). "
                         + "It starts when a call is indexed or searched, then shuts down.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button("Rebuild Search Index Now") { model.updateIndex() }
                Text("Full transcripts are always kept. The index is an extra file in "
                     + "~/Library/Application Support/CallRecorder/index.sqlite. Changing the provider re-embeds every call.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Connect a coding tool (MCP)") {
                Text("Connected tools can list calls, read and search transcripts, see bookmarks and filter by client.")
                    .font(.caption)
                MCPConnectView()
                Text("Deletes asked for through MCP always show a confirmation here first, and go to the Trash.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            for (_, name) in keyNames { keys[name] = model.apiKey(name) }
        }
    }
}

/// The main language on your calls. Used in Settings, setup and the menu bar menu.
struct LanguagePicker: View {
    let title: String
    @Binding var language: String

    private static let common: [(code: String, name: String)] = [
        ("auto", "Detect Automatically"), ("en", "English"), ("ml", "Malayalam"), ("ar", "Arabic"), ("hi", "Hindi"),
        ("ta", "Tamil"), ("es", "Spanish"), ("fr", "French"), ("de", "German"),
    ]

    var body: some View {
        Picker(title, selection: $language) {
            ForEach(Self.common, id: \.code) { Text($0.name).tag($0.code) }
            if !Self.common.contains(where: { $0.code == language }) {
                Text(language).tag(language)
            }
        }
    }
}

/// Pick an AI tool and connect it. Used in Settings and in the setup window.
struct MCPConnectView: View {
    @State private var client = MCPClient.claudeCode
    @State private var copied: MCPClient?
    @State private var problem: String?

    var body: some View {
        if let serverPath = AppPaths.script("mcp_server")?.path {
            let snippet = client.snippet(serverPath: serverPath)
            VStack(alignment: .leading, spacing: 10) {
                Picker("AI tool", selection: $client) {
                    ForEach(MCPClient.allCases) { Text($0.title).tag($0) }
                }
                HStack {
                    if let script = client.connectScript(serverPath: serverPath) {
                        Button("Connect") {
                            do {
                                try TerminalScript.open(script)
                                problem = nil
                            } catch {
                                problem = error.localizedDescription
                            }
                        }
                    }
                    Button(copied == client ? "Copied" : (client.program == nil ? "Copy" : "Copy Command")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(snippet, forType: .string)
                        copied = client
                    }
                }
                Text(client.program == nil ? client.hint : "Connect opens Terminal and adds Callgrep to \(client.title) for you.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(snippet)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let problem {
                    Text(problem).font(.caption).foregroundStyle(.red)
                }
                if !serverPath.hasPrefix("/Applications/") {
                    Text("Move Callgrep to Applications first. This points to where the app is now.")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        } else {
            Text("mcp_server.py not found in the app bundle")
                .font(.caption)
        }
    }
}
