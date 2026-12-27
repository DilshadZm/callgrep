import AppKit
import AVFoundation
import Foundation

/// Shortcuts, call detection, bookmarks, client tags, transcription,
/// the search index, MCP delete requests and retention.
extension RecorderModel {
    static let recordHotKeyID: UInt32 = 1
    static let bookmarkHotKeyID: UInt32 = 2

    func setUpFeatures() {
        writeConfig()
        registerShortcuts()

        detector.onStarted = { [weak self] user in
            Task { @MainActor in self?.callAppStarted(user) }
        }
        detector.onEnded = { [weak self] user in
            Task { @MainActor in self?.callAppEnded(user) }
        }
        updateDetector()

        refreshRecentCalls()
        // Every few seconds: look for delete requests from the MCP server.
        // Retention runs at launch and then every 6 hours.
        backgroundTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkDeleteRequests() }
        }
        _ = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.applyRetention() }
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            self?.applyRetention()
        }
    }

    // MARK: - Shared settings file for the Python helpers

    /// Non-secret settings the transcription, index and MCP scripts read.
    func writeConfig() {
        let config: [String: Any] = [
            "recordingsFolder": saveFolderPath,
            "embeddingProvider": embeddingProvider.rawValue,
            "embeddingModel": embeddingModel,
            "meName": myName,
            "clients": clients.map { ["name": $0.name, "keywords": $0.keywords] },
        ]
        do {
            try FileManager.default.createDirectory(at: AppPaths.support, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: AppPaths.config, options: .atomic)
        } catch {
            NSLog("Callgrep: could not write config: %@", error.localizedDescription)
        }
    }

    // MARK: - Global shortcuts

    func registerShortcuts() {
        var problems: [String] = []
        let recordOK = HotKeyCenter.shared.register(id: Self.recordHotKeyID, shortcut: recordShortcut) { [weak self] in
            self?.toggleRecording()
        }
        if !recordOK { problems.append(recordShortcut.display) }
        let bookmarkOK = HotKeyCenter.shared.register(id: Self.bookmarkHotKeyID, shortcut: bookmarkShortcut) { [weak self] in
            self?.addBookmark()
        }
        if !bookmarkOK { problems.append(bookmarkShortcut.display) }
        shortcutProblem = problems.isEmpty ? nil
            : "macOS refused \(problems.joined(separator: " and ")). Pick another shortcut in Settings."
    }

    // MARK: - Call detection

    func updateDetector() {
        // Always watch while recording (for auto-stop), and when asking is on.
        if askWhenCallStarts || autoStopWhenCallEnds {
            detector.start()
        } else {
            detector.stop()
        }
    }

    private func callAppStarted(_ user: MicUser) {
        pendingAutoStop?.cancel()
        pendingAutoStop = nil
        guard askWhenCallStarts, state == .idle, !dismissedCallApps.contains(user.key) else { return }
        noticePanel.close() // same corner of the screen
        recordPrompt.show(
            RecordPromptView(
                appName: user.appName,
                meetingTitle: user.meetingTitle,
                onRecord: { [weak self] in
                    self?.recordPrompt.close()
                    Task { await self?.start(trigger: user) }
                },
                onDismiss: { [weak self] in
                    self?.recordPrompt.close()
                    self?.dismissedCallApps.insert(user.key)
                }
            ),
            takeFocus: false,
            autoClose: 30
        )
    }

    private func callAppEnded(_ user: MicUser) {
        dismissedCallApps.remove(user.key)
        if state == .idle { recordPrompt.close() }
        guard autoStopWhenCallEnds, isRecording, autoStartedFor == user.key else { return }
        // Give it a few more seconds in case the app only switched devices.
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { // the work item runs on the main queue
                guard let self, self.isRecording, self.autoStartedFor == user.key else { return }
                Task { @MainActor in
                    await self.stop()
                    self.statusMessage = "\(user.appName) call ended, so the recording was stopped and saved."
                }
            }
        }
        pendingAutoStop = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: work)
    }

    // MARK: - Call details: title, client, bookmarks

    func beginCallDetails(base: URL, trigger: MicUser?, since: Date) async {
        currentBase = base
        var meta = CallMeta()
        meta.app = trigger?.appName
        meta.started = ISO8601DateFormatter().string(from: since)
        meta.title = detector.meetingTitle(for: trigger?.key)
        if meta.title == nil, useCalendarForClient {
            meta.title = await calendar.currentEventTitle()
        }
        // The recording may have ended (or a new one begun) while the calendar was read.
        guard currentBase == base else { return }
        if let title = meta.title {
            meta.client = clients.first(where: { $0.matches(title) })?.name
        }
        // A bookmark made in the first moments (before this finished) is kept.
        meta.bookmarks = currentMeta.bookmarks
        currentMeta = meta
        saveCurrentMeta()
    }

    func saveCurrentMeta() {
        guard let base = currentBase else { return }
        CallStore.writeMeta(currentMeta, name: base.lastPathComponent, in: base.deletingLastPathComponent())
    }

    func addBookmark() {
        guard let since = recordingSince else { return }
        let t = Date().timeIntervalSince(since)
        currentMeta.bookmarks.append(CallMeta.Bookmark(t: t, label: nil, note: nil))
        saveCurrentMeta()
        let index = currentMeta.bookmarks.count - 1
        let base = currentBase
        NSSound(named: "Tink")?.play()
        bookmarkPanel.show(
            BookmarkView(timeText: Self.format(seconds: t)) { [weak self] label, note in
                guard let self else { return }
                self.bookmarkPanel.close()
                self.updateBookmark(index: index, base: base, label: label, note: note)
            },
            takeFocus: true,
            autoClose: 12
        )
    }

    /// Works during the call and after it ended (the panel can outlive the recording).
    private func updateBookmark(index: Int, base: URL?, label: String?, note: String?) {
        if base == currentBase, index < currentMeta.bookmarks.count {
            currentMeta.bookmarks[index].label = label
            currentMeta.bookmarks[index].note = note
            saveCurrentMeta()
        } else if let base {
            let folder = base.deletingLastPathComponent()
            var meta = CallStore.readMeta(name: base.lastPathComponent, in: folder)
            guard index < meta.bookmarks.count else { return }
            meta.bookmarks[index].label = label
            meta.bookmarks[index].note = note
            CallStore.writeMeta(meta, name: base.lastPathComponent, in: folder)
        }
    }

    func finishCallDetails(result: RecordingResult) {
        let base = result.baseURL
        if currentBase != base { currentBase = base }
        saveCurrentMeta()
        let name = base.lastPathComponent
        let client = currentMeta.client
        currentBase = nil
        currentMeta = CallMeta()

        if client == nil, askForClientWhenUnknown {
            showTagPanel(for: name)
        } else if let client {
            statusMessage = (statusMessage ?? "") + " Tagged \(client)."
        }
        if autoTranscribe {
            transcribe(base: base)
        }
    }

    func showTagPanel(for name: String) {
        let folder = saveFolder
        let current = CallStore.readMeta(name: name, in: folder).client
        let known = clients.map(\.name)
        tagPanel.show(
            ClientTagView(
                callName: name,
                clients: known,
                current: current,
                onSave: { [weak self] client in
                    self?.tagPanel.close()
                    self?.setClient(client, for: name)
                },
                onSkip: { [weak self] in self?.tagPanel.close() }
            ),
            takeFocus: true,
            autoClose: 120
        )
    }

    func setClient(_ client: String?, for name: String) {
        let folder = saveFolder
        var meta = CallStore.readMeta(name: name, in: folder)
        meta.client = client?.trimmingCharacters(in: .whitespacesAndNewlines)
        CallStore.writeMeta(meta, name: name, in: folder)
        if let client = meta.client, !client.isEmpty,
           !clients.contains(where: { $0.name.caseInsensitiveCompare(client) == .orderedSame }) {
            clients.append(ClientTag(name: client))
        }
        refreshRecentCalls()
    }

    func clientIndex(_ name: String?) -> Int? {
        guard let name else { return nil }
        return clients.firstIndex { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    func changeProjectFolder(of id: ClientTag.ID) {
        guard let client = clients.first(where: { $0.id == id }),
              let folder = chooseProjectFolder(for: client.name),
              let index = clients.firstIndex(where: { $0.id == id }) else { return }
        clients[index].projectFolder = folder
    }

    func refreshRecentCalls() {
        let folder = saveFolder
        DispatchQueue.global(qos: .utility).async {
            let calls = CallStore.listCalls(in: folder)
            Task { @MainActor [weak self] in self?.allCalls = calls }
        }
    }

    // MARK: - Transcription + search index

    /// `withSarvam` is true when the user picked Sarvam for this one call.
    func transcribe(base: URL, withSarvam: Bool = false) {
        let name = base.lastPathComponent
        let useSarvam = withSarvam || Sarvam.isAutomatic(turnedOn: sarvamForMalayalam, language: transcriptionLanguage)
        let language = useSarvam ? "ml" : (transcriptionLanguage.isEmpty ? "auto" : transcriptionLanguage)
        transcriptionStatus = "Transcribing \(name)\(useSarvam ? " with Sarvam" : "")…"
        var args = [
            "--recording", base.path + ".mov",
            "--out-base", base.path,
            "--engine", useSarvam ? Sarvam.engine : transcriptionEngine.rawValue,
            "--me-name", myName.isEmpty ? "Me" : myName,
            "--language", language,
            "--whisperx-model", whisperxModel,
            "--max-speakers", String(maxSpeakers),
        ]
        if !removeEcho { args.append("--keep-echo") }
        if !whisperModel.isEmpty { args += ["--model", whisperModel] }
        let log = URL(fileURLWithPath: base.path + ".transcribe.log")
        // Read only when needed, so other calls never touch this key.
        let key = useSarvam ? Keychain.get(Sarvam.keyName) : nil
        ToolRunner.run(script: "transcribe", arguments: args, logURL: log,
                       extraEnvironment: key.map { [Sarvam.keyName: $0] } ?? [:]) { [weak self] code in
            guard let self else { return }
            if code == 0 {
                self.transcriptionStatus = "Transcript ready: \(name)"
                self.showCallCard(for: name)
                self.updateIndex(log: log)
            } else {
                self.transcriptionStatus = "Transcription failed (see \(name).transcribe.log)"
                let output = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
                self.notify("Transcription failed", CallStore.failureReason(inLog: output) ?? name, path: log.path)
            }
            self.refreshRecentCalls()
        }
    }

    func updateIndex(log: URL? = nil) {
        ToolRunner.run(script: "call_index", arguments: ["index"], logURL: log) { code in
            if code != 0 { NSLog("Callgrep: search index update failed (exit %d)", code) }
        }
    }

    func openTranscript(for name: String) {
        let markdown = saveFolder.appendingPathComponent(name + ".transcript.md")
        let json = saveFolder.appendingPathComponent(name + ".transcript.json")
        if let data = try? Data(contentsOf: json), let transcript = try? JSONDecoder().decode(Transcript.self, from: data) {
            let meta = CallStore.readMeta(name: name, in: saveFolder)
            TranscriptPresenter.shared.show(transcript, title: meta.title ?? name, client: meta.client, file: markdown)
        } else if FileManager.default.fileExists(atPath: markdown.path) {
            NSWorkspace.shared.open(markdown)
        }
    }

    /// Uploading a call costs money and leaves the Mac, so ask first.
    func transcribeWithSarvam(name: String) {
        let audio = saveFolder.appendingPathComponent(name + " - call audio.m4a")
        let seconds = (try? AVAudioFile(forReading: audio)).map { Double($0.length) / $0.fileFormat.sampleRate }
        let cost = seconds.map { ", \(Sarvam.costText(seconds: $0))" } ?? ""
        let alert = NSAlert()
        alert.messageText = "Send this call to Sarvam?"
        alert.informativeText = """
        The audio of "\(name)", both your mic and the other side, is uploaded to Sarvam and transcribed as Malayalam. \
        They bill your account\(cost).

        The new transcript replaces the current one.
        """
        alert.addButton(withTitle: "Send and Transcribe")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn { transcribeAgain(name: name, withSarvam: true) }
    }

    func transcribeAgain(name: String, withSarvam: Bool = false) {
        callCard.close() // it may show the old transcript
        showNotice("Transcribing…", "A card appears here when the text is ready.", symbol: "text.bubble", autoClose: 5)
        transcribe(base: saveFolder.appendingPathComponent(name), withSarvam: withSarvam)
    }

    // MARK: - Delete requests from the MCP server

    /// The MCP server can only *ask*: it drops a request file. Nothing is deleted
    /// unless the user confirms here, and confirmed files go to the Trash.
    func checkDeleteRequests() {
        guard !isShowingDeleteAlert else { return }
        let dir = AppPaths.deleteRequests
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        for file in names.sorted() where file.hasSuffix(".json") && !file.hasSuffix(".result.json") {
            let id = String(file.dropLast(5))
            let resultURL = dir.appendingPathComponent(id + ".result.json")
            guard !shownDeleteRequests.contains(id),
                  !FileManager.default.fileExists(atPath: resultURL.path) else { continue }
            shownDeleteRequests.insert(id)
            let requestURL = dir.appendingPathComponent(file)
            handleDeleteRequest(requestURL: requestURL, resultURL: resultURL)
            return // one at a time
        }
    }

    private func handleDeleteRequest(requestURL: URL, resultURL: URL) {
        func answer(_ status: String, _ extra: [String: Any] = [:]) {
            var result: [String: Any] = ["status": status, "answered_at": ISO8601DateFormatter().string(from: Date())]
            for (key, value) in extra { result[key] = value }
            if let data = try? JSONSerialization.data(withJSONObject: result, options: .prettyPrinted) {
                try? data.write(to: resultURL, options: .atomic)
            }
        }

        guard let data = try? Data(contentsOf: requestURL),
              let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = request["call"] as? String, CallStore.isSafeName(name)
        else {
            answer("rejected", ["message": "The request could not be read."])
            return
        }
        // Old requests (app was closed) are not shown later by surprise.
        let created = (try? requestURL.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
        if Date().timeIntervalSince(created) > 3600 {
            answer("expired", ["message": "Not answered within an hour."])
            return
        }
        let folder = saveFolder
        let files = CallStore.files(for: name, in: folder)
        if files.isEmpty {
            answer("not_found", ["message": "No files for that call in the recordings folder."])
            return
        }
        if currentBase?.lastPathComponent == name {
            answer("rejected", ["message": "That call is being recorded right now."])
            return
        }

        let reason = (request["reason"] as? String).map { "\nReason given: \($0)" } ?? ""
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete this call?"
        alert.informativeText = """
        A coding tool connected through MCP asked to delete "\(name)".\(reason)

        These files will be moved to the Trash, and the call is removed from search:
        \(files.map { "• " + $0.lastPathComponent }.joined(separator: "\n"))
        """
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Keep")
        alert.buttons.first?.hasDestructiveAction = true

        isShowingDeleteAlert = true
        NSApp.activate()
        let response = alert.runModal()
        isShowingDeleteAlert = false

        if response == .alertFirstButtonReturn {
            let moved = CallStore.moveToTrash(name: name, in: folder)
            ToolRunner.run(script: "call_index", arguments: ["forget", name], logURL: nil) { _ in }
            answer("deleted", ["trashed": moved])
            statusMessage = "Moved \(name) to the Trash."
            refreshRecentCalls()
        } else {
            answer("declined")
        }
    }

    // MARK: - Retention

    /// When turned on, moves the app's own recordings older than `retentionDays` to the Trash.
    func applyRetention() {
        guard retentionEnabled, !isRecording else { return }
        let folder = saveFolder
        let cutoff = Date().addingTimeInterval(-Double(retentionDays) * 86_400)
        let old = CallStore.expiredCalls(in: folder, before: cutoff)
        guard !old.isEmpty else { return }
        for call in old {
            _ = CallStore.moveToTrash(name: call.name, in: folder)
            ToolRunner.run(script: "call_index", arguments: ["forget", call.name], logURL: nil) { _ in }
        }
        statusMessage = "Moved \(old.count) call\(old.count == 1 ? "" : "s") older than \(retentionDays) days to the Trash."
        refreshRecentCalls()
    }

    // MARK: - API keys

    func apiKey(_ name: String) -> String { Keychain.get(name) ?? "" }

    func setAPIKey(_ name: String, _ value: String) {
        Keychain.set(name, value)
        if name == Sarvam.keyName {
            hasSarvamKey = Keychain.has(name)
            if !hasSarvamKey { sarvamForMalayalam = false }
        }
        objectWillChange.send()
    }
}
