import AppKit
import ServiceManagement
import UserNotifications

/// Telling the user what is happening: notices, notifications, warnings while
/// recording, recovery after a crash, and opening at login.
extension RecorderModel {
    // MARK: - Notices (floating panel, also shown in Do Not Disturb)

    func showNotice(_ title: String, _ message: String, symbol: String = "exclamationmark.triangle.fill",
                    closeTitle: String = "OK", autoClose: TimeInterval? = 30,
                    actionTitle: String? = nil, action: (() -> Void)? = nil) {
        recordPrompt.close() // same corner of the screen
        noticePanel.show(
            NoticeView(
                title: title, message: message, symbol: symbol, closeTitle: closeTitle, actionTitle: actionTitle,
                onAction: { [weak self] in
                    self?.noticePanel.close()
                    action?()
                },
                onClose: { [weak self] in self?.noticePanel.close() }
            ),
            takeFocus: false,
            autoClose: autoClose
        )
    }

    func showStartFailure(_ error: Error) {
        let title = "Not recording"
        switch error as? RecorderError {
        case .some(.screenPermissionMissing):
            showNotice(title, error.localizedDescription, autoClose: nil, actionTitle: "Open Settings") { [weak self] in
                self?.openScreenRecordingSettings()
            }
        case .some(.microphonePermissionMissing):
            showNotice(title, error.localizedDescription, autoClose: nil, actionTitle: "Open Settings") { [weak self] in
                self?.openMicrophoneSettings()
            }
        default:
            showNotice(title, error.localizedDescription, autoClose: nil)
        }
    }

    // MARK: - Notifications (macOS banners; a notice if they are turned off)

    /// Clicking opens `path` if it is a transcript, or shows it in Finder.
    func notify(_ title: String, _ body: String, path: String? = nil) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        Task { @MainActor in
            let center = UNUserNotificationCenter.current()
            let allowed = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            guard allowed else {
                showNotice(title, body, symbol: "info.circle", autoClose: 8)
                return
            }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            if let path { content.userInfo = ["path": path] }
            try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    // MARK: - Checks while recording

    func startHealthChecks() {
        warnedSilent = []
        warnedNotSaving = false
        healthTimer?.invalidate()
        healthTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.checkHealth() }
        }
    }

    private func checkHealth() async {
        guard let health = await engine.health(), isRecording, let since = recordingSince else { return }
        if !health.isSaving, !warnedNotSaving, Date().timeIntervalSince(since) >= 15 {
            warnedNotSaving = true
            showNotice("Recording isn't being saved",
                       "Nothing is reaching the file. Check your free disk space, then stop and start again.",
                       autoClose: nil)
            return
        }
        let silent = health.silent.filter { !warnedSilent.contains($0) }
        guard !silent.isEmpty else { return }
        warnedSilent.formUnion(silent)
        let what = silent.count > 1 ? "your mic or the call" : (silent[0] == .microphone ? "your mic" : "the call")
        showNotice("No sound from \(what)",
                   "Still recording, but there has been no sound for a while. Ignore this if everyone is just quiet.",
                   symbol: "speaker.slash.fill")
    }

    // MARK: - Quit, crash recovery, first launch

    func finishBeforeQuit() async {
        while isBusy { try? await Task.sleep(nanoseconds: 200_000_000) }
        await stop()
    }

    func runLaunchChecks() {
        if let path = defaults.string(forKey: Keys.activeRecording) {
            defaults.removeObject(forKey: Keys.activeRecording)
            let movie = URL(fileURLWithPath: path + ".mov")
            if FileManager.default.fileExists(atPath: movie.path) {
                showNotice("Your last recording was cut off",
                           "Callgrep closed before it finished. The video file should have everything "
                               + "except the last few seconds.",
                           autoClose: nil, actionTitle: "Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([movie])
                }
            }
        }
        if !defaults.bool(forKey: Keys.finishedSetup) {
            OnboardingPresenter.shared.show(model: self)
        }
    }

    // MARK: - Open at login

    var opensAtLogin: Bool { SMAppService.mainApp.status == .enabled }

    func setOpensAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("Callgrep: open at login: %@", error.localizedDescription)
        }
        if on, !opensAtLogin {
            showNotice("Allow it in System Settings", "Turn on Callgrep under Login Items.",
                       autoClose: nil, actionTitle: "Open Settings") {
                SMAppService.openSystemSettingsLoginItems()
            }
        }
        objectWillChange.send()
    }
}
