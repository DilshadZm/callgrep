import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit

/// Everything one recording needs to know.
struct RecorderConfig {
    var outputFolder: URL
    var recordVideo: Bool
    var recordMicrophone: Bool
    var saveSeparateAudio: Bool
    var framesPerSecond: Int
    /// Largest video width in pixels. 0 means full display resolution.
    var maxVideoWidth: Int
    /// nil means the main display.
    var displayID: CGDirectDisplayID?
    /// AVCaptureDevice.uniqueID of the microphone. nil means the system default.
    var microphoneID: String?
}

/// Runs one ScreenCaptureKit stream that delivers screen frames, system audio
/// and microphone audio, and hands every sample to a RecordingWriter.
///
/// @unchecked Sendable: `writer` and `audioHealth` are only touched on `sampleQueue`;
/// `stream` is only used by start() and stop(), which RecorderModel never runs at the same time.
final class CaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    /// Called (on the main queue) if macOS stops the stream on its own,
    /// for example when permission is revoked or the display goes away.
    var onStreamStopped: ((Error) -> Void)?

    private let sampleQueue = DispatchQueue(label: "com.raynoxis.callrecorder.samples", qos: .userInitiated)
    private var stream: SCStream?
    private var writer: RecordingWriter? // only touched on sampleQueue
    private var audioHealth: AudioHealth? // only touched on sampleQueue

    struct Health {
        let isSaving: Bool
        let silent: [AudioSource]
    }

    // MARK: - Start

    /// Starts capturing. Returns the recording's base path (folder + call name, no extension).
    @discardableResult
    func start(_ config: RecorderConfig) async throws -> URL {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)

        let mainID = CGMainDisplayID()
        let wantedID = config.displayID ?? mainID
        guard let display = content.displays.first(where: { $0.displayID == wantedID })
            ?? content.displays.first(where: { $0.displayID == mainID })
            ?? content.displays.first
        else {
            throw RecorderError.noDisplay
        }

        // Leave our own menu and settings window out of the video.
        let ownBundleID = Bundle.main.bundleIdentifier
        let ownApps = content.applications.filter { $0.bundleIdentifier == ownBundleID }
        let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])

        let streamConfig = SCStreamConfiguration()

        // Video size: the display's pixel size, scaled down to maxVideoWidth if set.
        var width = Double(filter.contentRect.width) * Double(filter.pointPixelScale)
        var height = Double(filter.contentRect.height) * Double(filter.pointPixelScale)
        if width <= 0 || height <= 0 {
            width = Double(display.width)
            height = Double(display.height)
        }
        if config.maxVideoWidth > 0 && width > Double(config.maxVideoWidth) {
            height = height * Double(config.maxVideoWidth) / width
            width = Double(config.maxVideoWidth)
        }
        let videoWidth = Self.even(width)
        let videoHeight = Self.even(height)

        if config.recordVideo {
            streamConfig.width = videoWidth
            streamConfig.height = videoHeight
            streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(config.framesPerSecond, 1)))
            streamConfig.showsCursor = true
        } else {
            // Audio only: ScreenCaptureKit still needs a video size, so ask for a tiny,
            // slow one and ignore the frames.
            streamConfig.width = 128
            streamConfig.height = 72
            streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            streamConfig.showsCursor = false
        }
        streamConfig.queueDepth = 6
        streamConfig.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        streamConfig.scalesToFit = true

        // System audio: the other people on the call.
        streamConfig.capturesAudio = true
        streamConfig.sampleRate = 48_000
        streamConfig.channelCount = 2
        streamConfig.excludesCurrentProcessAudio = true

        // Your microphone (macOS 15+).
        if config.recordMicrophone {
            streamConfig.captureMicrophone = true
            streamConfig.microphoneCaptureDeviceID = config.microphoneID
        }

        let fileManager = FileManager.default
        try fileManager.createDirectory(at: config.outputFolder, withIntermediateDirectories: true)

        let writer = RecordingWriter(
            folder: config.outputFolder,
            baseName: Self.baseName(),
            options: .init(
                recordVideo: config.recordVideo,
                recordMicrophone: config.recordMicrophone,
                saveSeparateAudio: config.saveSeparateAudio,
                videoWidth: videoWidth,
                videoHeight: videoHeight,
                framesPerSecond: config.framesPerSecond
            )
        )
        let health = AudioHealth(start: ProcessInfo.processInfo.systemUptime,
                                 sources: config.recordMicrophone ? [.system, .microphone] : [.system])
        sampleQueue.sync {
            self.writer = writer
            self.audioHealth = health
        }

        let stream = SCStream(filter: filter, configuration: streamConfig, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: sampleQueue)
        if config.recordMicrophone {
            try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: sampleQueue)
        }

        do {
            try await stream.startCapture()
        } catch {
            sampleQueue.sync { self.writer = nil }
            throw error
        }
        self.stream = stream
        return writer.baseURL
    }

    // MARK: - Stop

    func stop() async throws -> RecordingResult {
        if let stream {
            try? await stream.stopCapture()
        }
        stream = nil

        return try await withCheckedThrowingContinuation { continuation in
            sampleQueue.async {
                guard let writer = self.writer else {
                    continuation.resume(throwing: RecorderError.nothingCaptured)
                    return
                }
                self.writer = nil
                writer.finish { result in
                    continuation.resume(with: result)
                }
            }
        }
    }

    /// nil when nothing is being recorded.
    func health() async -> Health? {
        await withCheckedContinuation { continuation in
            sampleQueue.async {
                guard let writer = self.writer, let audio = self.audioHealth else {
                    continuation.resume(returning: nil)
                    return
                }
                let now = ProcessInfo.processInfo.systemUptime
                continuation.resume(returning: Health(isSaving: writer.isSaving, silent: audio.silentSources(at: now)))
            }
        }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid, let writer else { return }
        switch type {
        case .screen:
            guard Self.isCompleteFrame(sampleBuffer) else { return }
            writer.appendVideo(sampleBuffer)
        case .audio:
            noteLevel(of: sampleBuffer, from: .system)
            writer.appendAudio(sampleBuffer, from: .system)
        case .microphone:
            noteLevel(of: sampleBuffer, from: .microphone)
            writer.appendAudio(sampleBuffer, from: .microphone)
        @unknown default:
            break
        }
    }

    private func noteLevel(of sampleBuffer: CMSampleBuffer, from source: AudioSource) {
        audioHealth?.note(source, peak: AudioHealth.peak(of: sampleBuffer), at: ProcessInfo.processInfo.systemUptime)
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            self?.onStreamStopped?(error)
        }
    }

    // MARK: - Helpers

    /// ScreenCaptureKit also sends "idle" and "blank" frames; only complete ones hold a new image.
    private static func isCompleteFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard CMSampleBufferGetImageBuffer(sampleBuffer) != nil,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
              as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus)
        else { return false }
        return status == .complete
    }

    private static func even(_ value: Double) -> Int {
        let rounded = Int(value.rounded())
        return max(2, rounded - rounded % 2)
    }

    private static func baseName() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return "Call \(formatter.string(from: Date()))"
    }
}
