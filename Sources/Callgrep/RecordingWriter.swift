import AVFoundation
import CoreMedia
import Foundation

/// Which audio source a sample buffer came from.
enum AudioSource {
    /// Everything the Mac plays: the other people on the call, notification sounds, etc.
    case system
    /// Your own voice, from the selected microphone.
    case microphone
}

/// The files one recording produced.
struct RecordingResult {
    /// Folder + call name without extension, e.g. ".../Call 2026-12-25 at 10.30.15"
    let baseURL: URL
    let movieURL: URL?
    let systemAudioURL: URL?
    let microphoneAudioURL: URL?
    let durationSeconds: Double
    let summary: String
}

enum RecorderError: LocalizedError {
    case noDisplay
    case nothingCaptured
    case writerFailed(String)
    case screenPermissionMissing
    case microphonePermissionMissing

    var errorDescription: String? {
        switch self {
        case .noDisplay:
            return "No display was found to record."
        case .nothingCaptured:
            return "Nothing was captured, so no file was saved."
        case .writerFailed(let reason):
            return "Saving the recording failed: \(reason)"
        case .screenPermissionMissing:
            return "Callgrep needs Screen & System Audio Recording permission. Turn it on in System Settings > Privacy & Security, then quit and reopen the app."
        case .microphonePermissionMissing:
            return "Callgrep needs Microphone permission. Turn it on in System Settings > Privacy & Security > Microphone."
        }
    }
}

/// Writes one recording to disk:
///   - a .mov with the screen (H.264) plus two AAC audio tracks:
///       track 1 = system audio (the call), track 2 = your microphone
///   - optionally, each audio source as its own .m4a (handy for transcription)
///
/// All files share the same start time, so the .m4a files line up with the video.
///
/// Thread safety: every method must be called from the same serial queue
/// (CaptureEngine uses its sample-handler queue for this).
final class RecordingWriter {
    struct Options {
        var recordVideo: Bool
        var recordMicrophone: Bool
        var saveSeparateAudio: Bool
        var videoWidth: Int
        var videoHeight: Int
        var framesPerSecond: Int
    }

    let baseURL: URL
    let movieURL: URL
    let systemAudioURL: URL?
    let microphoneAudioURL: URL?

    private let options: Options

    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var systemInput: AVAssetWriterInput?
    private var microphoneInput: AVAssetWriterInput?
    private var systemFile: AudioFileWriter?
    private var microphoneFile: AudioFileWriter?

    // Before the session starts we wait for the first video frame and the
    // microphone's format (so the mic track gets the right channel count).
    private var pendingVideoFrame: CMSampleBuffer?
    private var firstBufferTime: CMTime?
    private var microphoneFormat: CMFormatDescription?
    private var systemFormat: CMFormatDescription?
    private static let maxWaitForMicrophone = CMTime(seconds: 1.5, preferredTimescale: 600)

    private var sessionStart: CMTime?
    private var lastTime: CMTime = .invalid
    private var failure: Error?

    private var videoFrames = 0
    private var systemBuffers = 0
    private var microphoneBuffers = 0
    private var droppedBuffers = 0

    init(folder: URL, baseName: String, options: Options) {
        self.options = options
        baseURL = folder.appendingPathComponent(baseName)
        movieURL = folder.appendingPathComponent("\(baseName).mov")
        if options.saveSeparateAudio {
            systemAudioURL = folder.appendingPathComponent("\(baseName) - call audio.m4a")
            microphoneAudioURL = options.recordMicrophone
                ? folder.appendingPathComponent("\(baseName) - my mic.m4a")
                : nil
        } else {
            systemAudioURL = nil
            microphoneAudioURL = nil
        }
    }

    /// False until the first samples are written, and after a write error (such as a full disk).
    var isSaving: Bool { sessionStart != nil && failure == nil && writer?.status == .writing }

    // MARK: - Appending

    func appendVideo(_ sampleBuffer: CMSampleBuffer) {
        guard options.recordVideo, failure == nil else { return }
        if sessionStart == nil {
            // Keep only the newest frame until we can start.
            pendingVideoFrame = sampleBuffer
            noteFirstBuffer(sampleBuffer)
            startIfReady(now: sampleBuffer.presentationTimeStamp)
            return
        }
        guard let input = videoInput else { return }
        guard sampleBuffer.presentationTimeStamp >= sessionStart! else { return }
        if input.isReadyForMoreMediaData {
            if input.append(sampleBuffer) {
                videoFrames += 1
                noteTime(sampleBuffer)
            } else {
                checkWriterStatus()
            }
        } else {
            droppedBuffers += 1
        }
    }

    func appendAudio(_ sampleBuffer: CMSampleBuffer, from source: AudioSource) {
        guard failure == nil else { return }
        if source == .microphone && !options.recordMicrophone { return }

        if sessionStart == nil {
            if let format = sampleBuffer.formatDescription {
                switch source {
                case .system: systemFormat = systemFormat ?? format
                case .microphone: microphoneFormat = microphoneFormat ?? format
                }
            }
            noteFirstBuffer(sampleBuffer)
            startIfReady(now: sampleBuffer.presentationTimeStamp)
            // Audio from before the session start is dropped (it is at most ~1.5 s
            // of start-up time, usually a few milliseconds).
            if sessionStart == nil { return }
        }

        guard sampleBuffer.presentationTimeStamp >= sessionStart! else { return }

        let input: AVAssetWriterInput?
        let file: AudioFileWriter?
        switch source {
        case .system:
            input = systemInput
            file = systemFile
        case .microphone:
            input = microphoneInput
            file = microphoneFile
        }

        if let input {
            if input.isReadyForMoreMediaData {
                if input.append(sampleBuffer) {
                    switch source {
                    case .system: systemBuffers += 1
                    case .microphone: microphoneBuffers += 1
                    }
                    noteTime(sampleBuffer)
                } else {
                    checkWriterStatus()
                }
            } else {
                droppedBuffers += 1
            }
        }
        file?.append(sampleBuffer)
    }

    // MARK: - Starting

    private func noteFirstBuffer(_ sampleBuffer: CMSampleBuffer) {
        if firstBufferTime == nil {
            firstBufferTime = sampleBuffer.presentationTimeStamp
        }
    }

    private func startIfReady(now: CMTime) {
        guard sessionStart == nil, failure == nil else { return }

        // Video recordings start on a real frame, so the movie never opens on black.
        if options.recordVideo && pendingVideoFrame == nil { return }

        // Give the microphone a moment to deliver its first buffer so we know its format.
        if options.recordMicrophone && microphoneFormat == nil,
           let first = firstBufferTime,
           CMTimeSubtract(now, first) < Self.maxWaitForMicrophone {
            return
        }

        let start: CMTime
        if options.recordVideo, let frame = pendingVideoFrame {
            start = frame.presentationTimeStamp
        } else {
            start = now
        }

        do {
            try startWriting(at: start)
        } catch {
            failure = error
            return
        }

        if let frame = pendingVideoFrame {
            pendingVideoFrame = nil
            appendVideo(frame)
        }
    }

    private func startWriting(at start: CMTime) throws {
        let writer = try AVAssetWriter(outputURL: movieURL, fileType: .mov)
        // Saves a playable piece every 10 seconds, so a crash only loses the end.
        writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)

        if options.recordVideo {
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings())
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else {
                throw RecorderError.writerFailed("could not add the video track")
            }
            writer.add(input)
            videoInput = input
        }

        let systemSettings = Self.aacSettings(for: systemFormat, defaultChannels: 2)
        let system = AVAssetWriterInput(mediaType: .audio, outputSettings: systemSettings)
        system.expectsMediaDataInRealTime = true
        system.languageCode = "und"
        guard writer.canAdd(system) else {
            throw RecorderError.writerFailed("could not add the call audio track")
        }
        writer.add(system)
        systemInput = system

        var micSettings: [String: Any]?
        if options.recordMicrophone {
            let settings = Self.aacSettings(for: microphoneFormat, defaultChannels: 1)
            micSettings = settings
            let mic = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
            mic.expectsMediaDataInRealTime = true
            mic.languageCode = "und"
            guard writer.canAdd(mic) else {
                throw RecorderError.writerFailed("could not add the microphone track")
            }
            writer.add(mic)
            microphoneInput = mic
        }

        guard writer.startWriting() else {
            throw RecorderError.writerFailed(writer.error?.localizedDescription ?? "the writer would not start")
        }
        writer.startSession(atSourceTime: start)
        self.writer = writer
        sessionStart = start
        lastTime = start

        // Separate audio files are a bonus: if one can't be made, keep recording the movie.
        if let url = systemAudioURL {
            systemFile = try? AudioFileWriter(url: url, settings: systemSettings, start: start)
        }
        if let url = microphoneAudioURL, let micSettings {
            microphoneFile = try? AudioFileWriter(url: url, settings: micSettings, start: start)
        }
    }

    private func videoSettings() -> [String: Any] {
        let width = options.videoWidth
        let height = options.videoHeight
        let fps = max(options.framesPerSecond, 1)
        // Screen content compresses well; ~0.07 bits per pixel per frame is plenty.
        let bitRate = max(1_000_000, Int(Double(width * height * fps) * 0.07))
        return [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitRate,
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: fps * 2,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ] as [String: Any],
        ]
    }

    /// AAC settings that match the source's channel count and sample rate where possible.
    static func aacSettings(for format: CMFormatDescription?, defaultChannels: Int) -> [String: Any] {
        var channels = defaultChannels
        var sampleRate = 48_000.0
        if let format,
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee {
            channels = Int(asbd.mChannelsPerFrame)
            sampleRate = asbd.mSampleRate
        }
        channels = min(max(channels, 1), 2)
        let aacRates: [Double] = [16_000, 22_050, 24_000, 32_000, 44_100, 48_000]
        if !aacRates.contains(sampleRate) { sampleRate = 48_000 }

        var settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVNumberOfChannelsKey: channels,
            AVSampleRateKey: sampleRate,
        ]
        if sampleRate >= 32_000 {
            settings[AVEncoderBitRateKey] = channels == 1 ? 96_000 : 160_000
        }
        return settings
    }

    // MARK: - Bookkeeping

    private func noteTime(_ sampleBuffer: CMSampleBuffer) {
        var end = sampleBuffer.presentationTimeStamp
        let duration = sampleBuffer.duration
        if duration.isValid && duration.isNumeric {
            end = CMTimeAdd(end, duration)
        }
        if !lastTime.isValid || end > lastTime {
            lastTime = end
        }
    }

    private func checkWriterStatus() {
        if let writer, writer.status == .failed {
            failure = writer.error ?? RecorderError.writerFailed("unknown error")
        }
    }

    // MARK: - Finishing

    func finish(completion: @escaping (Result<RecordingResult, Error>) -> Void) {
        guard let writer, let start = sessionStart else {
            completion(.failure(failure ?? RecorderError.nothingCaptured))
            return
        }
        let end = lastTime.isValid ? lastTime : start
        let duration = max(0, CMTimeSubtract(end, start).seconds)

        videoInput?.markAsFinished()
        systemInput?.markAsFinished()
        microphoneInput?.markAsFinished()
        writer.endSession(atSourceTime: end)

        let summary = "\(videoFrames) video frames, \(systemBuffers) call audio buffers, "
            + "\(microphoneBuffers) mic buffers, \(droppedBuffers) dropped"

        let group = DispatchGroup()
        let lock = NSLock()
        var movieError: Error? = failure
        var systemOK = false
        var micOK = false

        group.enter()
        writer.finishWriting {
            if writer.status != .completed {
                lock.lock()
                movieError = movieError ?? writer.error ?? RecorderError.writerFailed("the movie did not finish")
                lock.unlock()
            }
            group.leave()
        }
        if let file = systemFile {
            group.enter()
            file.finish(end: end) { ok in
                lock.lock(); systemOK = ok; lock.unlock()
                group.leave()
            }
        }
        if let file = microphoneFile {
            group.enter()
            file.finish(end: end) { ok in
                lock.lock(); micOK = ok; lock.unlock()
                group.leave()
            }
        }

        let baseURL = self.baseURL
        let movieURL = self.movieURL
        let systemURL = self.systemAudioURL
        let micURL = self.microphoneAudioURL
        group.notify(queue: .global(qos: .userInitiated)) {
            lock.lock()
            let error = movieError
            let result = RecordingResult(
                baseURL: baseURL,
                movieURL: error == nil ? movieURL : nil,
                systemAudioURL: systemOK ? systemURL : nil,
                microphoneAudioURL: micOK ? micURL : nil,
                durationSeconds: duration,
                summary: summary
            )
            lock.unlock()
            if let error, result.systemAudioURL == nil, result.microphoneAudioURL == nil {
                completion(.failure(error))
            } else {
                completion(.success(result))
            }
        }

        self.writer = nil
    }
}

/// Writes one audio source to its own .m4a file.
final class AudioFileWriter {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let start: CMTime

    init(url: URL, settings: [String: Any], start: CMTime) throws {
        writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else {
            throw RecorderError.writerFailed("could not add audio to \(url.lastPathComponent)")
        }
        writer.add(input)
        guard writer.startWriting() else {
            throw RecorderError.writerFailed(writer.error?.localizedDescription ?? "audio file would not start")
        }
        writer.startSession(atSourceTime: start)
        self.start = start
    }

    func append(_ sampleBuffer: CMSampleBuffer) {
        guard writer.status == .writing,
              sampleBuffer.presentationTimeStamp >= start,
              input.isReadyForMoreMediaData else { return }
        input.append(sampleBuffer)
    }

    func finish(end: CMTime, completion: @escaping (Bool) -> Void) {
        guard writer.status == .writing else {
            completion(false)
            return
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: end)
        writer.finishWriting { [writer] in
            completion(writer.status == .completed)
        }
    }
}
