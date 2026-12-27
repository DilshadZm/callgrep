import CoreMedia
import XCTest
@testable import Callgrep

/// Unit tests for the parts of the app that don't need a screen, mic or permissions.
/// Run with `swift test` in the project folder.
final class LogicTests: XCTestCase {
    func testClientMatchesNameAndKeywords() {
        let client = ClientTag(name: "Acme", keywords: "AC, rocket app")
        XCTAssertTrue(client.matches("Acme weekly sync"))
        XCTAssertTrue(client.matches("Review of the ROCKET APP screens"))
        XCTAssertFalse(client.matches("Globex standup"))
        // one-letter keywords are ignored so they don't match everything
        XCTAssertFalse(ClientTag(name: "X").matches("Next steps"))
    }

    func testMeetingNameFromWindowTitles() {
        XCTAssertEqual(MeetingDetector.meetingName(from: "Meet - Weekly sync - Google Chrome", isBrowser: true), "Weekly sync")
        XCTAssertEqual(MeetingDetector.meetingName(from: "Acme standup | Microsoft Teams", isBrowser: false), "Acme standup")
        XCTAssertNil(MeetingDetector.meetingName(from: "Inbox (3) - Gmail - Google Chrome", isBrowser: true))
    }

    func testAACSettingsDefaultsAndClamping() {
        let mono = RecordingWriter.aacSettings(for: nil, defaultChannels: 1)
        XCTAssertEqual(mono[AVNumberOfChannelsKeyForTests] as? Int, 1)
        XCTAssertEqual(mono[AVSampleRateKeyForTests] as? Double, 48_000)
        let stereo = RecordingWriter.aacSettings(for: nil, defaultChannels: 6)
        XCTAssertEqual(stereo[AVNumberOfChannelsKeyForTests] as? Int, 2)
    }

    func testDurationFormatting() {
        XCTAssertEqual(RecorderModel.format(seconds: 5), "0:05")
        XCTAssertEqual(RecorderModel.format(seconds: 125.9), "2:05")
        XCTAssertEqual(RecorderModel.format(seconds: 3_725), "1:02:05")
        XCTAssertEqual(RecorderModel.format(seconds: -3), "0:00")
    }

    func testShortcutKeyCodes() {
        XCTAssertNotNil(Shortcut(modifiers: .controlOptionCommand, key: "R").keyCode)
        XCTAssertNil(Shortcut(modifiers: .off, key: "R").carbonModifiers)
        XCTAssertEqual(Shortcut(modifiers: .controlOptionCommand, key: "b").display, "⌃⌥⌘B")
        XCTAssertEqual(Shortcut.keys.count, 36)
    }

    func testCallStoreGroupsFilesAndSavesMeta() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let name = "Call 2026-12-25 at 10.30.15"
        for suffix in [".mov", " - my mic.m4a", " - call audio.m4a", ".transcript.json"] {
            FileManager.default.createFile(atPath: folder.appendingPathComponent(name + suffix).path, contents: Data())
        }
        var meta = CallMeta()
        meta.client = "Acme"
        meta.bookmarks = [CallMeta.Bookmark(t: 12.5, label: "bug", note: "export crash")]
        CallStore.writeMeta(meta, name: name, in: folder)

        let calls = CallStore.listCalls(in: folder)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.client, "Acme")
        XCTAssertEqual(calls.first?.hasTranscript, true)
        XCTAssertEqual(CallStore.files(for: name, in: folder).count, 5)
        XCTAssertEqual(CallStore.readMeta(name: name, in: folder).bookmarks.first?.label, "bug")
    }

    func testRetentionOnlyPicksOldRecordingsMadeByTheApp() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cutoff = Date().addingTimeInterval(-90 * 86_400)
        func addFile(_ file: String, modified: Date) throws {
            let path = folder.appendingPathComponent(file).path
            XCTAssertTrue(FileManager.default.createFile(atPath: path, contents: Data()))
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: path)
        }
        let old = cutoff.addingTimeInterval(-86_400)
        try addFile("Call 2026-01-05 at 10.30.15.mov", modified: old)
        try addFile("Family holiday.mov", modified: old)
        try addFile("Call 2026-01-05 at 10.30.15 edited.mov", modified: old)
        try addFile("Call 2026-12-20 at 09.00.00.mov", modified: Date())

        XCTAssertEqual(CallStore.expiredCalls(in: folder, before: cutoff).map(\.name), ["Call 2026-01-05 at 10.30.15"])
    }

    func testAppCallNames() {
        XCTAssertTrue(CallStore.isAppCallName("Call 2026-12-25 at 10.30.15"))
        for name in ["Family holiday", "Call with Mum", "My Call 2026-12-25 at 10.30.15",
                     "Call 2026-12-25 at 10.30.15 copy", "Call 2026-12-25 at 10:30:15",
                     "Call 2026-12-25 at 10.30.15\n", ""] {
            XCTAssertFalse(CallStore.isAppCallName(name), name)
        }
    }

    func testMCPSnippets() throws {
        let path = "/Applications/Callgrep.app/Contents/Resources/mcp_server.py"
        XCTAssertEqual(MCPClient.claudeCode.snippet(serverPath: path),
                       "claude mcp add --scope user callgrep -- /usr/bin/python3 '\(path)'")
        XCTAssertEqual(MCPClient.antigravity.snippet(serverPath: path),
                       "agy mcp add callgrep /usr/bin/python3 '\(path)'")
        let connect = try XCTUnwrap(MCPClient.claudeCode.connectScript(serverPath: path))
        XCTAssertTrue(connect.contains("command -v claude "))
        XCTAssertTrue(connect.contains("if claude mcp add --scope user callgrep -- /usr/bin/python3 '\(path)'; then"))
        XCTAssertNil(MCPClient.json.connectScript(serverPath: path))
        XCTAssertTrue(MCPClient.codex.snippet(serverPath: "/a/it's.py").hasSuffix("'/a/it'\\''s.py'"))

        let data = Data(MCPClient.json.snippet(serverPath: path).utf8)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let servers = try XCTUnwrap(root["mcpServers"] as? [String: Any])
        let server = try XCTUnwrap(servers["callgrep"] as? [String: Any])
        XCTAssertEqual(server["command"] as? String, "/usr/bin/python3")
        XCTAssertEqual(server["args"] as? [String], [path])
    }

    func testSilenceWarnings() {
        var health = AudioHealth(start: 0, sources: [.system, .microphone])
        XCTAssertEqual(health.silentSources(at: 44), [])
        XCTAssertEqual(health.silentSources(at: 45), [.system, .microphone])
        health.note(.system, peak: 0.2, at: 40)
        health.note(.microphone, peak: 0, at: 41) // digital silence is not sound
        XCTAssertEqual(health.silentSources(at: 60), [.microphone])
        health.note(.microphone, peak: nil, at: 61) // unknown format: no false alarm
        XCTAssertEqual(health.silentSources(at: 200), [])
        XCTAssertEqual(health.silentSources(at: 221), [.system])
    }

    func testFailureReasonFromLog() {
        let log = "[transcribe] running: whisper-cli\n[transcribe] Model not found. For example:\n  curl something\n"
        XCTAssertEqual(CallStore.failureReason(inLog: log), "Model not found. For example:")
        XCTAssertNil(CallStore.failureReason(inLog: ""))
    }

    func testClaudeHandoffNeverSendsThePrompt() throws {
        for session in [ClaudeHandoff.Session.new, .latest, .choose] {
            let script = ClaudeHandoff.script(session, folder: "/tmp/it's here")
            XCTAssertTrue(script.hasPrefix("#!/bin/bash\n"))
            XCTAssertTrue(script.contains("cd -- '/tmp/it'\\''s here' || exit 1"))
            XCTAssertFalse(script.contains("I just finished"))
        }
        XCTAssertTrue(ClaudeHandoff.script(.latest, folder: "/a").contains("claude --continue"))

        let prompt = ClaudeHandoff.prompt(callName: "Call 1", client: "A+B & Co", transcriptPath: "/a/b c.md")
        let link = try XCTUnwrap(ClaudeHandoff.newSessionLink(folder: "/tmp/my app", prompt: prompt))
        XCTAssertTrue(link.absoluteString.hasPrefix("claude-cli://open?cwd=/tmp/my%20app&q=I%20just"))
        XCTAssertTrue(link.absoluteString.contains("A%2BB%20%26%20Co"))
        let items = try XCTUnwrap(URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(items.last?.value, prompt)
    }

    func testClientsSavedBeforeProjectFoldersStillLoad() throws {
        let old = Data(#"[{"id":"9B2C1E9A-0D6B-4E0C-9E5E-0C1B2A3D4E5F","name":"Acme","keywords":"ac"}]"#.utf8)
        let clients = try JSONDecoder().decode([ClientTag].self, from: old)
        XCTAssertEqual(clients.first?.name, "Acme")
        XCTAssertNil(clients.first?.projectFolder)
    }

    func testInstallScriptOnlyInstallsWhatIsMissing() {
        let all = SetupCheck.installScript(for: SetupItem.allCases, whisperModel: "ggml-small.bin", modelFolder: "/m/it's")
        XCTAssertTrue(all.contains("brew install whisper-cpp llama.cpp "))
        XCTAssertTrue(all.contains("cd -- '/m/it'\\''s'"))
        XCTAssertTrue(all.contains("whisper.cpp/resolve/main/ggml-small.bin'"))
        XCTAssertTrue(all.contains("mv 'Qwen3-Embedding-0.6B-Q8_0.gguf.part' 'Qwen3-Embedding-0.6B-Q8_0.gguf'"))

        let model = SetupCheck.installScript(for: [.whisperModel], whisperModel: "~/x/$(whoami).bin", modelFolder: "/m")
        XCTAssertFalse(model.contains("brew install"))
        XCTAssertFalse(model.contains("whoami")) // a custom path is never put in the download address
        XCTAssertTrue(model.contains("main/\(SetupCheck.defaultWhisperModel)'"))
    }

    func testTranscriptRowsPlaceBookmarks() throws {
        let json = Data(#"""
        {"call": "Call 1", "bookmarks": [{"t": 12, "label": "bug"}, {"t": 99}],
         "segments": [{"start": 10, "end": 14, "speaker": "Them", "source": "call", "text": "It crashes"},
                      {"start": 30.5, "end": 34, "speaker": "Me", "source": "mic", "text": "Noted"}]}
        """#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(Transcript.self, from: json).rows, [
            .speech(time: 10, speaker: "Them", isMe: false, text: "It crashes"),
            .bookmark(time: 12, text: "bug"),
            .speech(time: 30.5, speaker: "Me", isMe: true, text: "Noted"),
            .bookmark(time: 99, text: "Bookmark"),
        ])
    }

    func testCallsAreGroupedByClient() {
        func call(_ name: String, _ client: String?) -> CallSummary {
            CallSummary(name: name, client: client, modified: .distantPast, hasTranscript: true)
        }
        let groups = ClientCalls.group([call("5", nil), call("4", "zeta"), call("3", "Acme"), call("2", "acme"), call("1", "")])
        XCTAssertEqual(groups.map(\.client), ["Acme", "zeta", nil])
        XCTAssertEqual(groups.map { $0.calls.map(\.name) }, [["3", "2"], ["4"], ["5", "1"]])
        XCTAssertEqual(ClientCalls.group([call("1", "acme")], clients: ["Beta", "Acme"]).map { "\($0.client ?? "") \($0.calls.count)" },
                       ["Acme 1", "Beta 0"])
    }

    func testSarvamIsOnlyAutomaticForMalayalam() {
        XCTAssertTrue(Sarvam.isAutomatic(turnedOn: true, language: "ml"))
        XCTAssertFalse(Sarvam.isAutomatic(turnedOn: true, language: "en"))
        XCTAssertFalse(Sarvam.isAutomatic(turnedOn: true, language: "auto"))
        XCTAssertFalse(Sarvam.isAutomatic(turnedOn: false, language: "ml"))
        XCTAssertFalse(TranscriptionEngine.allCases.map(\.rawValue).contains(Sarvam.engine))
        XCTAssertEqual(Sarvam.costText(seconds: 3600), "about ₹36 plus tax")
        XCTAssertEqual(Sarvam.costText(seconds: 20), "about ₹1 plus tax")
    }

    func testUnsafeCallNamesAreRefused() {
        XCTAssertFalse(CallStore.isSafeName("../etc/passwd"))
        XCTAssertFalse(CallStore.isSafeName("a/b"))
        XCTAssertFalse(CallStore.isSafeName(".hidden"))
        XCTAssertTrue(CallStore.isSafeName("Call 2026-12-25 at 10.30.15"))
        XCTAssertEqual(CallStore.files(for: "../x", in: FileManager.default.temporaryDirectory), [])
    }
}

// AVFoundation's keys, spelled out so the test file needs no extra import.
private let AVNumberOfChannelsKeyForTests = "AVNumberOfChannelsKey"
private let AVSampleRateKeyForTests = "AVSampleRateKey"
