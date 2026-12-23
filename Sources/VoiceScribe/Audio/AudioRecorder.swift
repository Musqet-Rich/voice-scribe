import AVFoundation
import Foundation

/// Records microphone audio into memory as 16kHz mono Float samples.
/// Call from the main thread. Core Audio work happens on a background queue, so if the audio system
/// stops responding the dictation fails instead of freezing the app.
final class AudioRecorder {
    /// Called on the main thread with the mic level (0...1) roughly 30 times a second
    var onLevel: ((Float) -> Void)?

    private let startTimeout: TimeInterval = 5
    private var queue = AudioRecorder.makeQueue()
    private var session: Session?

    static func requestPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    /// Start recording. `completion` runs on the main thread once the mic is live or has failed;
    /// it isn't called if the recording is stopped first.
    func startRecording(deviceUID: String? = nil, completion: @escaping (Error?) -> Void) throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw RecorderError.permissionDenied
        }
        let session = Session(deviceUID: deviceUID) { [weak self] level in
            DispatchQueue.main.async { self?.onLevel?(level) }
        }
        self.session = session

        let finish: (Error?) -> Void = { [weak self] error in
            guard let self, self.session === session, !session.reported else { return }
            session.reported = true
            if error != nil { self.session = nil }
            completion(error)
        }
        queue.async {
            var failure: Error?
            do { try session.capture.start() } catch { failure = error }
            DispatchQueue.main.async { finish(failure) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + startTimeout) { [weak self] in
            guard let self, self.session === session, !session.reported else { return }
            // That queue is stuck inside Core Audio: abandon it so the next dictation gets a fresh one
            let stuck = self.queue
            self.queue = Self.makeQueue()
            stuck.async { session.capture.stop() }
            finish(RecorderError.notResponding)
        }
    }

    /// Stop recording and return the captured samples
    func stopRecording() -> [Float] {
        guard let session else { return [] }
        self.session = nil
        queue.async { session.capture.stop() }
        return session.finish()
    }

    private static func makeQueue() -> DispatchQueue {
        DispatchQueue(label: "voice-scribe.dictation-mic", qos: .userInitiated)
    }

    /// One dictation's capture and samples, so a late or abandoned one can't leak into the next
    private final class Session {
        private(set) var capture: MicCapture!
        var reported = false  // main thread only
        private let lock = NSLock()
        private var samples: [Float] = []
        private var finished = false

        // IO queue only
        private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        private var converter: AVAudioConverter?
        private var lastLevel = DispatchTime(uptimeNanoseconds: 0)
        private let onLevel: (Float) -> Void

        init(deviceUID: String?, onLevel: @escaping (Float) -> Void) {
            self.onLevel = onLevel
            capture = MicCapture(deviceUID: deviceUID) { [weak self] in self?.append($0) }
        }

        func finish() -> [Float] {
            lock.withLock {
                finished = true
                return samples
            }
        }

        private func append(_ buffer: AVAudioPCMBuffer) {
            if converter?.inputFormat != buffer.format {
                converter = AVAudioConverter(from: buffer.format, to: target)
            }
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate) + 32
            guard let converter, let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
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
            guard error == nil, out.frameLength > 0, let channel = out.floatChannelData?[0] else { return }
            let chunk = UnsafeBufferPointer(start: channel, count: Int(out.frameLength))
            let live = lock.withLock {
                if !finished { samples.append(contentsOf: chunk) }
                return !finished
            }

            let now = DispatchTime.now()
            guard live, now.uptimeNanoseconds - lastLevel.uptimeNanoseconds > 30_000_000 else { return }
            lastLevel = now
            let rms = sqrt(chunk.reduce(0) { $0 + $1 * $1 } / Float(chunk.count))
            // Map roughly -50dB...-10dB to 0...1
            let db = 20 * log10(max(rms, 1e-6))
            onLevel(min(max((db + 50) / 40, 0), 1))
        }
    }
}

enum RecorderError: LocalizedError {
    case permissionDenied
    case formatUnavailable
    case noMicrophone
    case startFailed(OSStatus)
    case notResponding

    var errorDescription: String? {
        switch self {
        case .permissionDenied: return "Microphone access denied. Enable it in System Settings → Privacy & Security → Microphone."
        case .formatUnavailable: return "Could not set up the audio format."
        case .noMicrophone: return "No microphone found."
        case .startFailed(let status): return "Could not start the microphone (OSStatus \(status))."
        case .notResponding: return "The Mac's audio system isn't responding. Try again, or restart Voice Scribe if it keeps happening."
        }
    }
}
