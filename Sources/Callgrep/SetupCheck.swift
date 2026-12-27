import Foundation

/// One thing transcription or search needs on this Mac.
enum SetupItem: CaseIterable, Identifiable {
    case whisper, whisperModel, llama, embeddingModel
    var id: Self { self }

    var title: String {
        switch self {
        case .whisper: return "Turns speech into text"
        case .whisperModel: return "Understands different languages"
        case .llama: return "Searches your calls"
        case .embeddingModel: return "Finds answers by meaning, not just exact words"
        }
    }

    /// The technical name, for people who want to know what gets installed.
    var detail: String {
        switch self {
        case .whisper: return "whisper.cpp"
        case .whisperModel: return "Whisper model, about 575 MB for the default"
        case .llama: return "llama.cpp"
        case .embeddingModel: return "Qwen3 embedding model, about 640 MB"
        }
    }
}

enum SetupCheck {
    static let defaultWhisperModel = "ggml-large-v3-turbo-q5_0.bin" // same default as transcribe.py
    static let whisperModels: [(file: String, title: String)] = [
        (defaultWhisperModel, "Turbo (recommended, 574 MB)"),
        ("ggml-large-v3-q5_0.bin", "Large (slower, 1.1 GB)"),
        ("ggml-small.bin", "Small (fastest, makes more mistakes, 488 MB)"),
    ]
    static let embeddingModel = "Qwen3-Embedding-0.6B-Q8_0.gguf" // same default as call_index.py
    static var modelFolder: URL { AppPaths.support.appendingPathComponent("models", isDirectory: true) }

    static func isInstalled(_ item: SetupItem, whisperModel: String) -> Bool {
        let files = FileManager.default
        switch item {
        case .whisper: return hasTool("whisper-cli") || hasTool("whisper-cpp")
        case .llama: return hasTool("llama-server")
        case .embeddingModel:
            return files.fileExists(atPath: modelFolder.appendingPathComponent(embeddingModel).path)
        case .whisperModel:
            // The same places transcribe.py looks in.
            let name = whisperModel.isEmpty ? defaultWhisperModel : whisperModel
            return [(name as NSString).expandingTildeInPath,
                    modelFolder.appendingPathComponent(name).path,
                    "/opt/homebrew/share/whisper-cpp/" + name,
                    "/usr/local/share/whisper-cpp/" + name].contains { files.fileExists(atPath: $0) }
        }
    }

    static func missing(whisperModel: String) -> [SetupItem] {
        SetupItem.allCases.filter { !isInstalled($0, whisperModel: whisperModel) }
    }

    private static func hasTool(_ name: String) -> Bool {
        ["/opt/homebrew/bin/", "/usr/local/bin/"].contains { FileManager.default.isExecutableFile(atPath: $0 + name) }
    }

    /// A Terminal script that installs only what is missing.
    static func installScript(for items: [SetupItem], whisperModel: String, modelFolder: String) -> String {
        var formulas: [String] = []
        var downloads: [(name: String, url: String)] = []
        if items.contains(.whisper) { formulas.append("whisper-cpp") }
        if items.contains(.llama) { formulas.append("llama.cpp") }
        if items.contains(.whisperModel) {
            // Only whisper.cpp's own model names can be downloaded; a custom path falls back to the default.
            let known = whisperModel.range(of: #"^ggml-[A-Za-z0-9._-]+\.bin$"#, options: .regularExpression) != nil
            let name = known ? whisperModel : defaultWhisperModel
            downloads.append((name, "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/" + name))
        }
        if items.contains(.embeddingModel) {
            downloads.append((embeddingModel,
                              "https://huggingface.co/Qwen/Qwen3-Embedding-0.6B-GGUF/resolve/main/" + embeddingModel))
        }

        var lines = [
            "#!/bin/bash",
            "rm -f -- \"$0\"",
            "export PATH=\"/opt/homebrew/bin:/usr/local/bin:$PATH\"",
            "fail() { echo; echo \"Setup stopped: $1\"; exit 1; }",
        ]
        if !formulas.isEmpty {
            lines.append("command -v brew >/dev/null || fail 'Homebrew is needed. Install it from https://brew.sh, then try again.'")
            lines.append("brew install " + formulas.joined(separator: " ") + " || fail 'Homebrew could not finish.'")
        }
        if !downloads.isEmpty {
            lines.append("cd -- \(shellQuoted(modelFolder)) || fail 'The models folder is missing.'")
            for file in downloads {
                // Downloaded under another name first, so a half-finished file never counts as installed.
                lines.append("echo \(shellQuoted("Downloading " + file.name))")
                lines.append("curl -fL -o \(shellQuoted(file.name + ".part")) \(shellQuoted(file.url)) "
                    + "&& mv \(shellQuoted(file.name + ".part")) \(shellQuoted(file.name)) || fail 'The download failed.'")
            }
        }
        lines.append("echo; echo 'All done. Go back to Callgrep.'")
        return lines.joined(separator: "\n") + "\n"
    }
}
