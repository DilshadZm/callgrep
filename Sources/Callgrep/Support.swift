import AppKit
import Foundation
import Security

// MARK: - Paths

enum AppPaths {
    static var support: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        // The app's first name. Kept, like the bundle ID, so settings, keys and models carry over.
        return base.appendingPathComponent("CallRecorder", isDirectory: true)
    }

    static var config: URL { support.appendingPathComponent("config.json") }
    static var deleteRequests: URL { support.appendingPathComponent("delete-requests", isDirectory: true) }

    /// The Python helpers are copied into the app bundle by build.sh / Xcode.
    static func script(_ name: String) -> URL? {
        if let url = Bundle.main.url(forResource: name, withExtension: "py") { return url }
        // Fallback for running the bare binary next to a checkout (e.g. `swift run`).
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        var dir = exe.deletingLastPathComponent()
        for _ in 0..<6 {
            let candidate = dir.appendingPathComponent("tools/\(name).py")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            dir = dir.deletingLastPathComponent()
        }
        return nil
    }
}

// MARK: - Connecting coding tools (MCP)

/// Tools the user can connect, each with the text to copy from Settings.
enum MCPClient: String, CaseIterable, Identifiable {
    case claudeCode, antigravity, geminiCLI, codex, json
    var id: String { rawValue }

    var title: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .antigravity: return "Antigravity CLI (Gemini)"
        case .geminiCLI: return "Gemini CLI"
        case .codex: return "Codex"
        case .json: return "Cursor, Antigravity app, others (JSON)"
        }
    }

    var hint: String {
        switch self {
        case .json:
            return "Add this to the tool's MCP config file: ~/.cursor/mcp.json for Cursor, "
                + "~/.gemini/config/mcp_config.json for Antigravity. If the file already lists servers, "
                + "add only the \"callgrep\" part."
        default:
            return "Paste this into Terminal once, then restart the tool."
        }
    }

    /// The command-line program that adds the server; nil if it has to be done by hand.
    var program: String? {
        switch self {
        case .claudeCode: return "claude"
        case .antigravity: return "agy"
        case .geminiCLI: return "gemini"
        case .codex: return "codex"
        case .json: return nil
        }
    }

    /// Adds the server in a Terminal window, so the user sees what happened.
    func connectScript(serverPath: String) -> String? {
        guard let program else { return nil }
        return """
        #!/bin/bash
        rm -f -- "$0"
        cd "$HOME" || exit 1
        export PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin"
        if ! command -v \(program) >/dev/null; then
            echo "\(title) was not found on this Mac. Install it first, then click Connect again."
            exit 1
        fi
        if \(snippet(serverPath: serverPath)); then
            echo; echo "Connected. Restart \(title) if it is open, then ask it to list your calls."
        else
            echo; echo "If it says callgrep already exists, it is already connected."
        fi

        """
    }

    func snippet(serverPath: String) -> String {
        let python = "/usr/bin/python3"
        let quoted = shellQuoted(serverPath)
        switch self {
        case .claudeCode: return "claude mcp add --scope user callgrep -- \(python) \(quoted)"
        case .antigravity: return "agy mcp add callgrep \(python) \(quoted)"
        case .geminiCLI: return "gemini mcp add --scope user callgrep \(python) \(quoted)"
        case .codex: return "codex mcp add callgrep -- \(python) \(quoted)"
        case .json:
            let server: [String: Any] = ["command": python, "args": [serverPath]]
            let config: [String: Any] = ["mcpServers": ["callgrep": server]]
            let options: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            guard let data = try? JSONSerialization.data(withJSONObject: config, options: options) else { return "" }
            return String(decoding: data, as: UTF8.self)
        }
    }
}

// MARK: - Keychain (API keys)

/// API keys live in the login Keychain under service "com.raynoxis.callrecorder",
/// with the environment-variable name as the account (e.g. "OPENAI_API_KEY").
/// The Python helpers read the same items with `security find-generic-password`.
enum Keychain {
    static let service = "com.raynoxis.callrecorder"

    /// Given to every helper. The Sarvam key isn't here: only a Sarvam transcription gets it.
    static let knownKeys = ["ASSEMBLYAI_API_KEY", "HF_TOKEN", "OPENAI_API_KEY", "VOYAGE_API_KEY", "GEMINI_API_KEY"]

    static func get(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty
        else { return nil }
        return value
    }

    /// Checks without reading the value, so macOS doesn't ask for permission.
    static func has(_ account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    static func set(_ account: String, _ value: String) -> Bool {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        var add = base
        add[kSecValueData as String] = Data(trimmed.utf8)
        add[kSecAttrLabel as String] = "Callgrep \(account)"
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    /// Keys as environment variables for the helper scripts.
    static func environment() -> [String: String] {
        var env: [String: String] = [:]
        for key in knownKeys {
            if let value = get(key) { env[key] = value }
        }
        return env
    }
}

// MARK: - Running the Python helpers

enum ToolRunner {
    /// Runs `/usr/bin/python3 <script> args…`, appending output to `logURL`.
    /// `completion` is called on the main queue with the exit code.
    static func run(script: String, arguments: [String], logURL: URL?,
                    extraEnvironment: [String: String] = [:],
                    completion: @escaping (Int32) -> Void) {
        guard let scriptURL = AppPaths.script(script) else {
            NSLog("Callgrep: helper %@.py not found in the app bundle", script)
            DispatchQueue.main.async { completion(127) }
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [scriptURL.path] + arguments

        var env = ProcessInfo.processInfo.environment
        let extraPath = "/opt/homebrew/bin:/usr/local/bin"
        env["PATH"] = extraPath + ":" + (env["PATH"] ?? "/usr/bin:/bin")
        env["PYTHONIOENCODING"] = "utf-8"
        for (key, value) in Keychain.environment() { env[key] = value }
        for (key, value) in extraEnvironment { env[key] = value }
        process.environment = env

        if let logURL {
            if !FileManager.default.fileExists(atPath: logURL.path) {
                FileManager.default.createFile(atPath: logURL.path, contents: nil)
            }
            if let handle = try? FileHandle(forWritingTo: logURL) {
                handle.seekToEndOfFile()
                process.standardOutput = handle
                process.standardError = handle
            }
        } else {
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
        }

        process.terminationHandler = { finished in
            let code = finished.terminationStatus
            DispatchQueue.main.async { completion(code) }
        }
        do {
            try process.run()
        } catch {
            NSLog("Callgrep: could not start %@: %@", script, error.localizedDescription)
            DispatchQueue.main.async { completion(126) }
        }
    }
}

// MARK: - Files of one call

/// A recorded call: every file in the recordings folder that shares its name.
struct CallSummary: Identifiable, Hashable {
    let name: String
    var client: String?
    var modified: Date
    var hasTranscript: Bool
    var id: String { name }
}

/// One client's calls, for the menu. `client` is nil for calls without a tag.
struct ClientCalls: Identifiable, Equatable {
    let client: String?
    var calls: [CallSummary]
    var id: String { client?.lowercased() ?? "" }

    /// Clients in alphabetical order, with or without calls, and untagged calls last.
    /// Calls keep the order they came in.
    static func group(_ calls: [CallSummary], clients: [String] = []) -> [ClientCalls] {
        var groups: [String: ClientCalls] = [:]
        for name in clients where !name.isEmpty { groups[name.lowercased()] = ClientCalls(client: name, calls: []) }
        for call in calls {
            let client = call.client.flatMap { $0.isEmpty ? nil : $0 }
            groups[client?.lowercased() ?? "", default: ClientCalls(client: client, calls: [])].calls.append(call)
        }
        return groups.values.sorted {
            guard let a = $0.client else { return false }
            guard let b = $1.client else { return true }
            return a.localizedCaseInsensitiveCompare(b) == .orderedAscending
        }
    }
}

/// Per-call details saved next to the recording as "<name>.meta.json".
struct CallMeta: Codable {
    struct Bookmark: Codable, Hashable {
        var t: Double          // seconds from the start of the recording
        var label: String?
        var note: String?
    }

    var client: String?
    var title: String?
    var app: String?
    var started: String?
    var bookmarks: [Bookmark] = []
}

enum CallStore {
    static let suffixes = [
        ".mov", " - my mic.m4a", " - call audio.m4a",
        ".transcript.md", ".transcript.json", ".meta.json", ".transcribe.log",
    ]

    /// The last message transcribe.py wrote, to show why it failed.
    static func failureReason(inLog log: String) -> String? {
        let prefix = "[transcribe] "
        return log.split(separator: "\n").last { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
    }

    static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && !name.hasPrefix(".") && !name.contains("..")
    }

    /// True only for names the app itself gives a recording: "Call yyyy-MM-dd at HH.mm.ss".
    static func isAppCallName(_ name: String) -> Bool {
        name.range(of: #"\ACall [0-9]{4}-[0-9]{2}-[0-9]{2} at [0-9]{2}\.[0-9]{2}\.[0-9]{2}\z"#,
                   options: .regularExpression) != nil
    }

    /// Calls last changed before `cutoff`. Skips anything the app didn't name itself, because
    /// the save folder may also hold other videos that must never be cleaned up.
    static func expiredCalls(in folder: URL, before cutoff: Date) -> [CallSummary] {
        listCalls(in: folder).filter { isAppCallName($0.name) && $0.modified < cutoff }
    }

    static func files(for name: String, in folder: URL) -> [URL] {
        guard isSafeName(name) else { return [] }
        return suffixes
            .map { folder.appendingPathComponent(name + $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func listCalls(in folder: URL) -> [CallSummary] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        var calls: [String: CallSummary] = [:]
        for file in names {
            guard let suffix = suffixes.first(where: { file.hasSuffix($0) }) else { continue }
            let name = String(file.dropLast(suffix.count))
            let url = folder.appendingPathComponent(file)
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            var entry = calls[name] ?? CallSummary(name: name, client: nil, modified: modified, hasTranscript: false)
            entry.modified = max(entry.modified, modified)
            if suffix == ".transcript.json" { entry.hasTranscript = true }
            calls[name] = entry
        }
        return calls.values
            .map { call in
                var call = call
                call.client = readMeta(name: call.name, in: folder).client
                return call
            }
            .sorted { $0.name > $1.name }
    }

    static func metaURL(name: String, in folder: URL) -> URL {
        folder.appendingPathComponent(name + ".meta.json")
    }

    static func readMeta(name: String, in folder: URL) -> CallMeta {
        guard let data = try? Data(contentsOf: metaURL(name: name, in: folder)),
              let meta = try? JSONDecoder().decode(CallMeta.self, from: data)
        else { return CallMeta() }
        return meta
    }

    static func writeMeta(_ meta: CallMeta, name: String, in folder: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(meta) else { return }
        try? data.write(to: metaURL(name: name, in: folder), options: .atomic)
    }

    /// Moves every file of the call to the Trash. Returns the names of the files moved.
    static func moveToTrash(name: String, in folder: URL) -> [String] {
        var moved: [String] = []
        for url in files(for: name, in: folder) {
            do {
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                moved.append(url.lastPathComponent)
            } catch {
                NSLog("Callgrep: could not trash %@: %@", url.path, error.localizedDescription)
            }
        }
        return moved
    }
}
