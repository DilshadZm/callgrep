import AppKit
import AVFoundation
import Combine
import CoreGraphics
import Foundation

/// A client the user works with. Calls whose meeting or calendar title contains
/// the name or one of the keywords get tagged with it automatically.
struct ClientTag: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    /// Comma-separated extra words to match, e.g. "acme, ac, rocket app"
    var keywords: String = ""
    /// Where Claude Code opens for this client's calls.
    var projectFolder: String?

    var folderText: String {
        projectFolder.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "not chosen"
    }

    func matches(_ title: String) -> Bool {
        let lower = title.lowercased()
        let words = [name] + keywords.split(separator: ",").map { String($0) }
        return words
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { $0.count >= 2 }
            .contains { lower.contains($0) }
    }
}

enum TranscriptionEngine: String, CaseIterable, Identifiable {
    case whispercpp, whisperx, assemblyai
    var id: String { rawValue }
    var title: String {
        switch self {
        case .whispercpp: return "whisper.cpp (local, free)"
        case .whisperx: return "WhisperX (local, detects speakers)"
        case .assemblyai: return "AssemblyAI (cloud, detects speakers)"
        }
    }
}

enum SettingsTab: CaseIterable, Identifiable {
    case recording, calls, transcription, clients, search
    var id: Self { self }
    var title: String {
        switch self {
        case .recording: return "Recording"
        case .calls: return "Shortcuts & Calls"
        case .transcription: return "Transcription"
        case .clients: return "Clients"
        case .search: return "Search & AI Tools"
        }
    }
    var symbol: String {
        switch self {
        case .recording: return "record.circle"
        case .calls: return "keyboard"
        case .transcription: return "text.bubble"
        case .clients: return "person.2"
        case .search: return "magnifyingglass"
        }
    }
}

/// Sarvam is a paid cloud service for Indian languages. It is never the general engine: it is
/// used only for calls in Malayalam once the user turns that on, or for a call they pick.
enum Sarvam {
    static let engine = "sarvam" // the name transcribe.py uses
    static let keyName = "SARVAM_API_KEY"
    static let rupeesPerHour = 35.4 // with speaker labels, before tax, December 2026

    static func isAutomatic(turnedOn: Bool, language: String) -> Bool { turnedOn && language == "ml" }

    static func costText(seconds: Double) -> String {
        "about ₹\(max(1, Int((seconds / 3600 * rupeesPerHour).rounded(.up)))) plus tax"
    }
}

enum EmbeddingProvider: String, CaseIterable, Identifiable {
    case auto, local, ollama, openai, voyage, gemini, basic
    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto: return "Automatic (best one available on this Mac)"
        case .local: return "Built-in local model (free, runs only when needed)"
        case .ollama: return "Ollama (local, free)"
        case .openai: return "OpenAI (API key)"
        case .voyage: return "Voyage AI (API key)"
        case .gemini: return "Google Gemini (API key)"
        case .basic: return "Basic word match (offline)"
        }
    }
}

/// App state, settings and permissions. Everything here runs on the main thread.
/// Feature logic (shortcuts, call detection, transcription, tags, deletes) is in
/// RecorderModel+Features.swift.
@MainActor
final class RecorderModel: ObservableObject {
    static let shared = RecorderModel()

    enum State: Equatable {
        case idle
        case starting
        case recording(since: Date)
        case stopping
    }

    struct Microphone: Identifiable, Hashable {
        let id: String // AVCaptureDevice.uniqueID
        let name: String
    }

    struct Display: Identifiable, Hashable {
        let id: CGDirectDisplayID
        let name: String
    }

    @Published var state: State = .idle
    @Published var elapsedText = ""
    @Published var statusMessage: String?
    @Published var errorMessage: String?
    @Published var lastResult: RecordingResult?
    @Published var transcriptionStatus: String?
    @Published var settingsTab = SettingsTab.recording
    /// Every call in the folder, newest first.
    @Published var allCalls: [CallSummary] = []
    @Published var shortcutProblem: String?

    // MARK: Recording settings

    @Published var saveFolderPath: String { didSet { save(saveFolderPath, Keys.saveFolder); writeConfig(); refreshRecentCalls() } }
    @Published var recordVideo: Bool { didSet { save(recordVideo, Keys.recordVideo) } }
    @Published var recordMicrophone: Bool { didSet { save(recordMicrophone, Keys.recordMicrophone) } }
    @Published var saveSeparateAudio: Bool { didSet { save(saveSeparateAudio, Keys.saveSeparateAudio) } }
    @Published var framesPerSecond: Int { didSet { save(framesPerSecond, Keys.fps) } }
    @Published var maxVideoWidth: Int { didSet { save(maxVideoWidth, Keys.maxWidth) } }
    /// 0 means the main display.
    @Published var displayID: Int { didSet { save(displayID, Keys.display) } }
    /// Empty means the system default microphone.
    @Published var microphoneID: String { didSet { save(microphoneID, Keys.microphone) } }

    // MARK: Shortcuts

    @Published var recordShortcut: Shortcut { didSet { saveShortcut(recordShortcut, Keys.recordShortcut); registerShortcuts() } }
    @Published var bookmarkShortcut: Shortcut { didSet { saveShortcut(bookmarkShortcut, Keys.bookmarkShortcut); registerShortcuts() } }

    // MARK: Call detection

    @Published var askWhenCallStarts: Bool { didSet { save(askWhenCallStarts, Keys.askWhenCallStarts); updateDetector() } }
    @Published var autoStopWhenCallEnds: Bool { didSet { save(autoStopWhenCallEnds, Keys.autoStop) } }

    // MARK: Transcription

    @Published var autoTranscribe: Bool { didSet { save(autoTranscribe, Keys.autoTranscribe) } }
    @Published var transcriptionEngine: TranscriptionEngine { didSet { save(transcriptionEngine.rawValue, Keys.engine) } }
    @Published var myName: String { didSet { save(myName, Keys.myName); writeConfig() } }
    @Published var transcriptionLanguage: String { didSet { save(transcriptionLanguage, Keys.language) } }
    @Published var whisperModel: String { didSet { save(whisperModel, Keys.whisperModel) } }
    @Published var whisperxModel: String { didSet { save(whisperxModel, Keys.whisperxModel) } }
    /// Send calls to Sarvam while the call language is Malayalam. Off unless the user turns it on.
    @Published var sarvamForMalayalam: Bool { didSet { save(sarvamForMalayalam, Keys.sarvamForMalayalam) } }
    @Published var hasSarvamKey = Keychain.has(Sarvam.keyName)
    /// 0 = let the engine decide how many people are on the other side.
    @Published var maxSpeakers: Int { didSet { save(maxSpeakers, Keys.maxSpeakers) } }

    /// Without headphones the mic also hears the other side; this takes their words out of yours.
    @Published var removeEcho: Bool { didSet { save(removeEcho, Keys.removeEcho) } }

    // MARK: Search index

    @Published var embeddingProvider: EmbeddingProvider { didSet { save(embeddingProvider.rawValue, Keys.embeddings); writeConfig() } }
    /// Empty = the provider's default model.
    @Published var embeddingModel: String { didSet { save(embeddingModel, Keys.embeddingModel); writeConfig() } }

    // MARK: Clients

    @Published var clients: [ClientTag] { didSet { saveClients(); writeConfig() } }
    @Published var useCalendarForClient: Bool { didSet { save(useCalendarForClient, Keys.useCalendar) } }
    @Published var askForClientWhenUnknown: Bool { didSet { save(askForClientWhenUnknown, Keys.askClient) } }

    // MARK: Retention

    @Published var retentionEnabled: Bool { didSet { save(retentionEnabled, Keys.retentionEnabled); if retentionEnabled { applyRetention() } } }
    @Published var retentionDays: Int { didSet { save(retentionDays, Keys.retentionDays) } }

    // MARK: Internals (used by the Features extension)

    let defaults = UserDefaults.standard
    let engine = CaptureEngine()
    let detector = MeetingDetector()
    let calendar = CalendarLookup()
    let recordPrompt = PanelPresenter()
    let bookmarkPanel = PanelPresenter()
    let tagPanel = PanelPresenter()
    let noticePanel = PanelPresenter()
    let callCard = PanelPresenter()
    var healthTimer: Timer?
    var warnedSilent: Set<AudioSource> = []
    var warnedNotSaving = false
    var timer: Timer?
    var backgroundTimer: Timer?
    /// Set while recording: the call's base path and its live details (title, client, bookmarks).
    var currentBase: URL?
    var currentMeta = CallMeta()
    /// The call app whose mic use started this recording (for auto-stop).
    var autoStartedFor: String?
    var pendingAutoStop: DispatchWorkItem?
    var dismissedCallApps: Set<String> = []
    var shownDeleteRequests: Set<String> = []
    var isShowingDeleteAlert = false

    enum Keys {
        static let saveFolder = "saveFolderPath"
        static let recordVideo = "recordVideo"
        static let recordMicrophone = "recordMicrophone"
        static let saveSeparateAudio = "saveSeparateAudio"
        static let fps = "framesPerSecond"
        static let maxWidth = "maxVideoWidth"
        static let display = "displayID"
        static let microphone = "microphoneID"
        static let recordShortcut = "recordShortcut"
        static let bookmarkShortcut = "bookmarkShortcut"
        static let askWhenCallStarts = "askWhenCallStarts"
        static let autoStop = "autoStopWhenCallEnds"
        static let autoTranscribe = "autoTranscribe"
        static let engine = "transcriptionEngine"
        static let myName = "myName"
        static let language = "transcriptionLanguage"
        static let whisperModel = "whisperModel"
        static let whisperxModel = "whisperxModel"
        static let maxSpeakers = "maxSpeakers"
        static let removeEcho = "removeEcho"
        static let sarvamForMalayalam = "sarvamForMalayalam"
        static let embeddings = "embeddingProvider"
        static let embeddingModel = "embeddingModel"
        static let clients = "clients"
        static let useCalendar = "useCalendarForClient"
        static let askClient = "askForClientWhenUnknown"
        static let retentionEnabled = "retentionEnabled"
        static let retentionDays = "retentionDays"
        /// Base path of the recording in progress; still set at launch if the app crashed.
        static let activeRecording = "activeRecording"
        static let finishedSetup = "finishedSetup"
    }

    static var defaultFolder: URL {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies")
        return movies.appendingPathComponent("Call Recordings", isDirectory: true)
    }

    init() {
        // A local copy: `self` can't be read until every stored property has a value.
        let defaults = UserDefaults.standard
        defaults.register(defaults: [
            Keys.saveFolder: Self.defaultFolder.path,
            Keys.recordVideo: true,
            Keys.recordMicrophone: true,
            Keys.saveSeparateAudio: true,
            Keys.fps: 15,
            Keys.maxWidth: 1920,
            Keys.display: 0,
            Keys.microphone: "",
            Keys.recordShortcut: "ctrl-opt-cmd+R",
            Keys.bookmarkShortcut: "ctrl-opt-cmd+B",
            Keys.askWhenCallStarts: true,
            Keys.autoStop: true,
            Keys.autoTranscribe: true,
            Keys.engine: TranscriptionEngine.whispercpp.rawValue,
            Keys.myName: "Me",
            Keys.language: "auto",
            Keys.whisperModel: SetupCheck.defaultWhisperModel,
            Keys.whisperxModel: "small",
            Keys.maxSpeakers: 0,
            Keys.removeEcho: true,
            Keys.sarvamForMalayalam: false,
            Keys.embeddings: EmbeddingProvider.auto.rawValue,
            Keys.embeddingModel: "",
            Keys.useCalendar: true,
            Keys.askClient: true,
            Keys.retentionEnabled: false,
            Keys.retentionDays: 90,
        ])
        saveFolderPath = defaults.string(forKey: Keys.saveFolder) ?? Self.defaultFolder.path
        recordVideo = defaults.bool(forKey: Keys.recordVideo)
        recordMicrophone = defaults.bool(forKey: Keys.recordMicrophone)
        saveSeparateAudio = defaults.bool(forKey: Keys.saveSeparateAudio)
        framesPerSecond = defaults.integer(forKey: Keys.fps)
        maxVideoWidth = defaults.integer(forKey: Keys.maxWidth)
        displayID = defaults.integer(forKey: Keys.display)
        microphoneID = defaults.string(forKey: Keys.microphone) ?? ""
        recordShortcut = Self.loadShortcut(defaults.string(forKey: Keys.recordShortcut))
        bookmarkShortcut = Self.loadShortcut(defaults.string(forKey: Keys.bookmarkShortcut))
        askWhenCallStarts = defaults.bool(forKey: Keys.askWhenCallStarts)
        autoStopWhenCallEnds = defaults.bool(forKey: Keys.autoStop)
        autoTranscribe = defaults.bool(forKey: Keys.autoTranscribe)
        transcriptionEngine = TranscriptionEngine(rawValue: defaults.string(forKey: Keys.engine) ?? "") ?? .whispercpp
        myName = defaults.string(forKey: Keys.myName) ?? "Me"
        transcriptionLanguage = defaults.string(forKey: Keys.language) ?? "auto"
        whisperModel = defaults.string(forKey: Keys.whisperModel) ?? SetupCheck.defaultWhisperModel
        whisperxModel = defaults.string(forKey: Keys.whisperxModel) ?? "small"
        maxSpeakers = defaults.integer(forKey: Keys.maxSpeakers)
        removeEcho = defaults.bool(forKey: Keys.removeEcho)
        sarvamForMalayalam = defaults.bool(forKey: Keys.sarvamForMalayalam)
        embeddingProvider = EmbeddingProvider(rawValue: defaults.string(forKey: Keys.embeddings) ?? "") ?? .auto
        embeddingModel = defaults.string(forKey: Keys.embeddingModel) ?? ""
        clients = defaults.data(forKey: Keys.clients).flatMap { try? JSONDecoder().decode([ClientTag].self, from: $0) } ?? []
        useCalendarForClient = defaults.bool(forKey: Keys.useCalendar)
        askForClientWhenUnknown = defaults.bool(forKey: Keys.askClient)
        retentionEnabled = defaults.bool(forKey: Keys.retentionEnabled)
        retentionDays = max(1, defaults.integer(forKey: Keys.retentionDays))

        engine.onStreamStopped = { [weak self] error in
            guard let self else { return }
            Task { @MainActor in
                await self.handleUnexpectedStop(error)
            }
        }
        setUpFeatures()
    }

    var isRecording: Bool {
        if case .recording = state { return true }
        return false
    }

    var isBusy: Bool { state == .starting || state == .stopping }

    var saveFolder: URL { URL(fileURLWithPath: saveFolderPath, isDirectory: true) }

    var recordingSince: Date? {
        if case .recording(let since) = state { return since }
        return nil
    }

    // MARK: - Start / stop

    func toggleRecording() {
        switch state {
        case .idle: Task { await start() }
        case .recording: Task { await stop() }
        case .starting, .stopping: break
        }
    }

    /// `trigger`: the call app that prompted this recording, if any.
    func start(trigger: MicUser? = nil) async {
        guard state == .idle else { return }
        errorMessage = nil
        statusMessage = nil
        state = .starting

        do {
            try await ensurePermissions()
            let config = RecorderConfig(
                outputFolder: saveFolder,
                recordVideo: recordVideo,
                recordMicrophone: recordMicrophone,
                // Transcription works from the separate audio files, so keep them when it's on.
                saveSeparateAudio: saveSeparateAudio || autoTranscribe,
                framesPerSecond: framesPerSecond,
                maxVideoWidth: maxVideoWidth,
                displayID: displayID == 0 ? nil : CGDirectDisplayID(displayID),
                microphoneID: microphoneID.isEmpty ? nil : microphoneID
            )
            let base = try await engine.start(config)
            let since = Date()
            state = .recording(since: since)
            defaults.set(base.path, forKey: Keys.activeRecording)
            startTimer(since: since)
            startHealthChecks()
            showNotice("Recording started",
                       recordShortcut.modifiers == .off ? "Use the menu bar icon to stop."
                           : "Press \(recordShortcut.display) or use the menu bar icon to stop.",
                       symbol: "record.circle.fill", autoClose: 4)
            autoStartedFor = trigger?.key
            await beginCallDetails(base: base, trigger: trigger, since: since)
        } catch {
            state = .idle
            errorMessage = error.localizedDescription
            showStartFailure(error)
        }
    }

    func stop() async {
        guard isRecording else { return }
        state = .stopping
        stopTimer()
        pendingAutoStop?.cancel()
        pendingAutoStop = nil
        autoStartedFor = nil
        bookmarkPanel.close()
        do {
            let result = try await engine.stop()
            lastResult = result
            statusMessage = "Saved \(Self.format(seconds: result.durationSeconds)) recording."
            NSLog("Callgrep: saved %@ (%@)", result.movieURL?.path ?? "audio only", result.summary)
            finishCallDetails(result: result)
            notify(recordVideo && result.movieURL == nil ? "Only the audio was saved" : "Recording saved",
                   Self.format(seconds: result.durationSeconds) + (autoTranscribe ? ". Transcribing now." : "."),
                   path: (result.movieURL ?? result.systemAudioURL ?? result.microphoneAudioURL)?.path)
        } catch {
            errorMessage = error.localizedDescription
            currentBase = nil
            currentMeta = CallMeta() // or its bookmarks would show up in the next call
            showNotice("Recording wasn't saved", error.localizedDescription, autoClose: nil)
        }
        defaults.removeObject(forKey: Keys.activeRecording)
        state = .idle
        refreshRecentCalls()
    }

    private func handleUnexpectedStop(_ error: Error) async {
        guard isRecording else { return }
        NSLog("Callgrep: stream stopped: %@", error.localizedDescription)
        await stop()
        if errorMessage != nil { return } // saving failed, and stop() has already said so
        errorMessage = "Recording stopped by macOS: \(error.localizedDescription). What was recorded so far was saved."
        showNotice("Recording stopped", errorMessage ?? "", autoClose: nil)
    }

    // MARK: - Permissions

    private func ensurePermissions() async throws {
        // Screen & System Audio Recording. The first request shows the system prompt;
        // after granting it, macOS usually needs the app to be reopened.
        if !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
            throw RecorderError.screenPermissionMissing
        }

        guard recordMicrophone else { return }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            if !granted { throw RecorderError.microphonePermissionMissing }
        default:
            throw RecorderError.microphonePermissionMissing
        }
    }

    func openScreenRecordingSettings() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }

    func openMicrophoneSettings() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
    }

    private func open(_ string: String) {
        if let url = URL(string: string) { NSWorkspace.shared.open(url) }
    }

    // MARK: - Files

    func openSaveFolder() {
        try? FileManager.default.createDirectory(at: saveFolder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(saveFolder)
    }

    func revealLastRecording() {
        guard let result = lastResult else { return }
        let urls = [result.movieURL, result.systemAudioURL, result.microphoneAudioURL].compactMap { $0 }
        if urls.isEmpty { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    func chooseSaveFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.directoryURL = saveFolder
        NSApp.activate()
        if panel.runModal() == .OK, let url = panel.url {
            saveFolderPath = url.path
        }
    }

    // MARK: - Devices

    func availableMicrophones() -> [Microphone] {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        return session.devices.map { Microphone(id: $0.uniqueID, name: $0.localizedName) }
    }

    func availableDisplays() -> [Display] {
        NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            else { return nil }
            return Display(id: CGDirectDisplayID(number.uint32Value), name: screen.localizedName)
        }
    }

    // MARK: - Timer

    private func startTimer(since: Date) {
        elapsedText = "0:00"
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.elapsedText = Self.format(seconds: Date().timeIntervalSince(since))
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
        healthTimer?.invalidate()
        healthTimer = nil
        elapsedText = ""
    }

    nonisolated static func format(seconds: Double) -> String {
        let total = Int(max(0, seconds).rounded(.down))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    // MARK: - Persistence helpers

    private func save(_ value: Any, _ key: String) {
        defaults.set(value, forKey: key)
    }

    private func saveShortcut(_ shortcut: Shortcut, _ key: String) {
        defaults.set("\(shortcut.modifiers.rawValue)+\(shortcut.key)", forKey: key)
    }

    private static func loadShortcut(_ stored: String?) -> Shortcut {
        let parts = (stored ?? "").split(separator: "+").map(String.init)
        let modifiers = Shortcut.Modifiers(rawValue: parts.first ?? "") ?? .off
        let key = parts.count > 1 ? parts[1] : "R"
        return Shortcut(modifiers: modifiers, key: Shortcut.keys.contains(key) ? key : "R")
    }

    private func saveClients() {
        if let data = try? JSONEncoder().encode(clients) {
            defaults.set(data, forKey: Keys.clients)
        }
    }
}
