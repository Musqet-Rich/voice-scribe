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
///
/// The track is raw Float32 samples in an encrypted stream (see Vault), so call audio never sits
/// on disk in the clear. Read it back with `CallTrackWriter.readSamples(_:)`.
final class CallTrackWriter {
    static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    private let stream: EncryptedStreamWriter
    private let lock = NSLock()
    private var converter: AVAudioConverter?
    private var converterSource: AVAudioFormat?
    private let started = Date()
    private var framesWritten: AVAudioFramePosition = 0
    private var lastWriteDate: Date?
    /// When audio last arrived (for spotting a source that has silently died)
    var lastWrite: Date? { lock.withLock { lastWriteDate } }

    init(url: URL) throws {
        stream = try EncryptedStreamWriter(url: url)
    }

    /// Decrypts a track written by this class into 16 kHz mono samples
    static func readSamples(_ url: URL) throws -> [Float] {
        let data = try Vault.readStream(url)
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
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

            append(out.floatChannelData![0], Int(out.frameLength))
            framesWritten += AVAudioFramePosition(out.frameLength)
            lastWriteDate = Date()
        }
    }

    func close() {
        lock.withLock {
            do { try stream.close() } catch { print("[VoiceScribe] Closing call track failed: \(error)") }
        }
    }

    private func append(_ samples: UnsafePointer<Float>, _ count: Int) {
        do { try stream.append(Data(bytes: samples, count: count * MemoryLayout<Float>.size)) } catch {
            print("[VoiceScribe] Writing call track failed: \(error)")
        }
    }

    private func writeSilence(_ frames: AVAudioFramePosition) {
        let zeros = [Float](repeating: 0, count: Int(Self.format.sampleRate))
        var remaining = frames
        while remaining > 0 {
            let n = Int(min(remaining, AVAudioFramePosition(zeros.count)))
            zeros.withUnsafeBufferPointer { append($0.baseAddress!, n) }
            remaining -= AVAudioFramePosition(n)
            framesWritten += AVAudioFramePosition(n)
        }
    }
}
