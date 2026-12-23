import CoreAudio
import Foundation

/// Records the microphone to a file for call recording.
///
/// Call apps switch and reconfigure the mic when a call connects. A watchdog restarts capture when no
/// audio has arrived for a few seconds or the default input has moved. Restarts are always at least
/// `patience` apart, so a misbehaving device can't put us in a tight restart loop.
/// Use from the main thread.
final class MicFileRecorder {
    /// Called on the main thread, once per call, if the mic stays silent despite restarts
    var onProblem: ((String) -> Void)?

    private var writer: CallTrackWriter?
    private var session: Session?
    private var silenceCheck: Timer?

    func start(writingTo url: URL, deviceUID: String? = nil) throws {
        let writer = try CallTrackWriter(url: url)
        self.writer = writer
        let session = Session(writer: writer, deviceUID: deviceUID)
        self.session = session
        session.start()

        // On the main thread, so it still reports when the session is stuck inside Core Audio
        let began = Date()
        silenceCheck = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            guard Date().timeIntervalSince(writer.lastWrite ?? began) > 10 else { return }
            timer.invalidate()
            self?.onProblem?("No audio from the microphone. Your side of this call isn't being recorded.")
        }
    }

    func stop() {
        silenceCheck?.invalidate()
        silenceCheck = nil
        session?.stop()
        session = nil
        writer?.close()
        writer = nil
    }

    /// One call's capture on its own queue, so a call stuck in Core Audio can't block the next one
    private final class Session {
        private let queue = DispatchQueue(label: "voice-scribe.call-mic")
        private let patience: TimeInterval = 3
        private let writer: CallTrackWriter
        private let deviceUID: String?

        // queue only
        private var capture: MicCapture?
        private var watchdog: DispatchSourceTimer?
        private var lastAttempt = Date()

        init(writer: CallTrackWriter, deviceUID: String?) {
            self.writer = writer
            self.deviceUID = deviceUID
        }

        func start() {
            queue.async { [self] in
                startCapture()
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
                timer.setEventHandler { [weak self] in self?.check() }
                timer.resume()
                watchdog = timer
            }
        }

        func stop() {
            let done = DispatchSemaphore(value: 0)
            queue.async { [self] in
                watchdog?.cancel()
                watchdog = nil
                capture?.stop()
                capture = nil
                done.signal()
            }
            // Core Audio may be stuck; don't take the app down with it
            _ = done.wait(timeout: .now() + 2)
        }

        private func check() {
            let now = Date()
            guard now.timeIntervalSince(lastAttempt) > patience else { return }
            let quiet = now.timeIntervalSince(writer.lastWrite ?? .distantPast) > patience
            let moved = capture.map { $0.deviceID != InputDevices.resolve(uid: deviceUID) } ?? false
            guard quiet || moved else { return }
            capture?.stop()
            capture = nil
            startCapture()
        }

        private func startCapture() {
            let capture = MicCapture(deviceUID: deviceUID) { [writer] in writer.write($0) }
            do {
                try capture.start()
                self.capture = capture
            } catch {
                NSLog("[VoiceScribe] Call mic start failed: %@", error.localizedDescription)
            }
            lastAttempt = Date()
        }
    }
}
