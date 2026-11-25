import AVFoundation
import Foundation

/// Writes one call track to disk at a fixed 16 kHz mono, whatever format the source delivers.
///
/// Call apps change the audio hardware under us: Teams drops the output device to 16 kHz when a
/// call connects, and reconfigures the mic. Writing in the source's format meant the file header
/// said 48 kHz while the samples were 16 kHz (3× sped-up audio), so every buffer is converted
/// using its own format, and the converter is rebuilt when that format changes.
///
/// Gaps (a device restarting mid-call) are filled with silence so the track stays on wall-clock
/// time and the "Me" and "Them" tracks line up.
final class CallTrackWriter {
    static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    private let file: AVAudioFile
    private let lock = NSLock()
    private var converter: AVAudioConverter?
    private var converterSource: AVAudioFormat?
    private let started = Date()
    private var framesWritten: AVAudioFramePosition = 0
    private var lastWriteDate: Date?
    /// When audio last arrived (for spotting a source that has silently died)
    var lastWrite: Date? { lock.withLock { lastWriteDate } }

    init(url: URL) throws {
        file = try AVAudioFile(forWriting: url, settings: Self.format.settings,
                               commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    func write(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0, buffer.format.sampleRate > 0 else { return }
        lock.withLock {
            if converterSource != buffer.format {
                converter = AVAudioConverter(from: buffer.format, to: Self.format)
                converter?.downmix = true
                converterSource = buffer.format
            }
            guard let converter else { return }

            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * Self.format.sampleRate / buffer.format.sampleRate) + 64
            guard let out = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: capacity) else { return }
            var supplied = false
            var error: NSError?
            converter.convert(to: out, error: &error) { _, status in
                if supplied {
                    status.pointee = .noDataNow
                    return nil
                }
                supplied = true
                status.pointee = .haveData
                return buffer
            }
            guard error == nil, out.frameLength > 0 else { return }

            // Where this buffer should start on the wall clock; pad if we've fallen behind by > 0.5 s
            let expectedStart = AVAudioFramePosition(Date().timeIntervalSince(started) * Self.format.sampleRate)
                - AVAudioFramePosition(out.frameLength)
            let gap = expectedStart - framesWritten
            if gap > AVAudioFramePosition(Self.format.sampleRate / 2) { writeSilence(gap) }

            try? file.write(from: out)
            framesWritten += AVAudioFramePosition(out.frameLength)
            lastWriteDate = Date()
        }
    }

    func close() {
        lock.withLock { file.close() }
    }

    private func writeSilence(_ frames: AVAudioFramePosition) {
        var remaining = frames
        let chunk = AVAudioFrameCount(Self.format.sampleRate)
        guard let silence = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: chunk) else { return }
        while remaining > 0 {
            let n = AVAudioFrameCount(min(remaining, AVAudioFramePosition(chunk)))
            silence.frameLength = n
            memset(silence.floatChannelData![0], 0, Int(n) * MemoryLayout<Float>.size)
            try? file.write(from: silence)
            remaining -= AVAudioFramePosition(n)
            framesWritten += AVAudioFramePosition(n)
        }
    }
}
