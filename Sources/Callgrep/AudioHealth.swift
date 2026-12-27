import AVFoundation
import CoreMedia

/// Notices a dead microphone or missing call audio while recording.
struct AudioHealth {
    /// About -70 dB: lower than a working mic in a quiet room.
    static let audiblePeak: Float = 0.0003
    /// How long a source may stay silent if it has never made a sound...
    static let silentFromStart: TimeInterval = 45
    /// ...and if it has, since people also just listen for a while.
    static let silentLater: TimeInterval = 180

    let start: TimeInterval
    let sources: [AudioSource]
    private var lastSound: [AudioSource: TimeInterval] = [:]

    init(start: TimeInterval, sources: [AudioSource]) {
        self.start = start
        self.sources = sources
    }

    /// `peak` nil means the format is unknown; that counts as sound, to avoid false alarms.
    mutating func note(_ source: AudioSource, peak: Float?, at time: TimeInterval) {
        if let peak, peak < Self.audiblePeak { return }
        lastSound[source] = time
    }

    func silentSources(at now: TimeInterval) -> [AudioSource] {
        sources.filter { source in
            if let last = lastSound[source] { return now - last >= Self.silentLater }
            return now - start >= Self.silentFromStart
        }
    }

    /// Loudest sample, 0...1.
    static func peak(of sampleBuffer: CMSampleBuffer) -> Float? {
        guard let format = sampleBuffer.formatDescription?.audioStreamBasicDescription else { return nil }
        let isFloat = (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let bits = format.mBitsPerChannel
        guard (isFloat && bits == 32) || (!isFloat && bits == 16) else { return nil }
        return try? sampleBuffer.withAudioBufferList { (list, _) -> Float in
            var peak: Float = 0
            for buffer in list {
                guard let data = buffer.mData else { continue }
                let size = Int(buffer.mDataByteSize)
                if isFloat {
                    let samples = UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: size / 4)
                    for sample in samples { peak = max(peak, abs(sample)) }
                } else {
                    let samples = UnsafeBufferPointer(start: data.assumingMemoryBound(to: Int16.self), count: size / 2)
                    for sample in samples { peak = max(peak, abs(Float(sample)) / 32_768) }
                }
            }
            return peak
        }
    }
}
