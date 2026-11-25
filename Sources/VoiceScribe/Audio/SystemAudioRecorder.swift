import AVFoundation
import CoreAudio
import Foundation

/// Records everything the Mac plays (the other side of a Zoom/Meet/Teams/Slack call) to a file,
/// using a Core Audio process tap (macOS 14.2+). Needs the "System Audio Recording" permission,
/// which macOS prompts for on first use. No screen-recording permission required.
///
/// Call apps change the output device mid-call (Teams drops it to 16 kHz; headsets connect), so
/// the recorder tracks the aggregate's sample rate and rebuilds itself when the default output changes.
final class SystemAudioRecorder {
    private var writer: CallTrackWriter?
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?

    /// IO callbacks run here
    private let ioQueue = DispatchQueue(label: "voice-scribe.system-audio")
    /// Setup, teardown and property listeners run here (never on ioQueue: stopping a device waits for its IO)
    private let controlQueue = DispatchQueue(label: "voice-scribe.system-audio.control")

    private let formatLock = NSLock()
    private var sourceFormat: AVAudioFormat?

    private var deviceListeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var outputListener: AudioObjectPropertyListenerBlock?
    private static var defaultOutputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    func start(writingTo url: URL) throws {
        let writer = try CallTrackWriter(url: url)
        self.writer = writer
        do {
            try controlQueue.sync { try startCapture() }
        } catch {
            controlQueue.sync { stopCapture() }
            writer.close()
            self.writer = nil
            throw error
        }

        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.restartCapture() }
        outputListener = listener
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &Self.defaultOutputAddress, controlQueue, listener)
    }

    func stop() {
        if let outputListener {
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &Self.defaultOutputAddress, controlQueue, outputListener)
        }
        outputListener = nil
        controlQueue.sync {
            stopCapture()
            writer?.close()
            writer = nil
        }
    }

    // MARK: - Capture (controlQueue only)

    private func startCapture() throws {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.uuid = UUID()
        description.muteBehavior = .unmuted
        description.isPrivate = true

        var tap = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(description, &tap), "create process tap")
        tapID = tap

        let outputDevice = try readProperty(
            AudioObjectID(kAudioObjectSystemObject),
            kAudioHardwarePropertyDefaultSystemOutputDevice,
            AudioObjectID(kAudioObjectUnknown)
        )
        let outputUID = try readProperty(outputDevice, kAudioDevicePropertyDeviceUID, "" as CFString) as String

        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "VoiceScribe System Tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: description.uuid.uuidString,
            ]],
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &agg), "create aggregate device")
        aggregateID = agg

        try refreshFormat()
        listen(agg, kAudioDevicePropertyNominalSampleRate)
        listen(tap, kAudioTapPropertyFormat)

        var proc: AudioDeviceIOProcID?
        try check(AudioDeviceCreateIOProcIDWithBlock(&proc, agg, ioQueue) { [weak self] _, inputData, _, _, _ in
            guard let self, let writer = self.writer else { return }
            guard let format = self.formatLock.withLock({ self.sourceFormat }),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: inputData, deallocator: nil)
            else { return }
            writer.write(buffer)
        }, "create IO proc")
        procID = proc

        try check(AudioDeviceStart(agg, proc), "start device")
    }

    private func stopCapture() {
        for (object, address, block) in deviceListeners {
            var address = address
            AudioObjectRemovePropertyListenerBlock(object, &address, controlQueue, block)
        }
        deviceListeners.removeAll()
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
        }
        ioQueue.sync {}  // drain any in-flight writes
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    /// Default output changed (headset connected, call app switched device): rebuild on the new device.
    /// The writer pads the gap so the track stays on wall-clock time.
    private func restartCapture() {
        guard writer != nil else { return }
        stopCapture()
        do {
            try startCapture()
        } catch {
            print("[VoiceScribe] System audio restart failed: \(error.localizedDescription)")
        }
    }

    /// The IO proc delivers the tap's channels at the aggregate's (main sub-device's) sample rate
    private func refreshFormat() throws {
        var description = try readProperty(tapID, kAudioTapPropertyFormat, AudioStreamBasicDescription())
        if let rate = try? readProperty(aggregateID, kAudioDevicePropertyNominalSampleRate, Float64(0)), rate > 0 {
            description.mSampleRate = rate
        }
        guard let format = AVAudioFormat(streamDescription: &description) else {
            throw SystemAudioError.failed("read tap format")
        }
        formatLock.withLock { sourceFormat = format }
    }

    private func listen(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            do { try self?.refreshFormat() } catch {
                print("[VoiceScribe] System audio format refresh failed: \(error.localizedDescription)")
            }
        }
        if AudioObjectAddPropertyListenerBlock(object, &address, controlQueue, block) == noErr {
            deviceListeners.append((object, address, block))
        }
    }

    // MARK: - Helpers

    private func check(_ status: OSStatus, _ what: String) throws {
        guard status == noErr else { throw SystemAudioError.failed("\(what) (OSStatus \(status))") }
    }

    private func readProperty<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T) throws -> T {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<T>.size)
        var value = initial
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0)
        }
        try check(status, "read property \(selector)")
        return value
    }
}

enum SystemAudioError: LocalizedError {
    case failed(String)
    var errorDescription: String? {
        if case .failed(let what) = self { return "System audio capture failed: \(what)" }
        return nil
    }
}

/// Records the microphone to a file for call recording.
///
/// Call apps reconfigure the mic when a call connects (Teams turns on voice processing), which
/// stops an AVAudioEngine without warning. The recorder restarts on configuration changes and,
/// as a backstop, whenever no audio has arrived for a few seconds.
final class MicFileRecorder {
    private var engine: AVAudioEngine?
    private var writer: CallTrackWriter?
    private var deviceUID: String?
    private var configObserver: NSObjectProtocol?
    private var watchdog: Timer?
    private var engineStarted = Date()

    func start(writingTo url: URL, deviceUID: String? = nil) throws {
        let writer = try CallTrackWriter(url: url)
        self.writer = writer
        self.deviceUID = deviceUID
        do {
            try startEngine()
        } catch {
            teardownEngine()
            writer.close()
            self.writer = nil
            throw error
        }
        watchdog = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.checkAlive() }
    }

    func stop() {
        watchdog?.invalidate()
        watchdog = nil
        teardownEngine()
        writer?.close()
        writer = nil
    }

    private func startEngine() throws {
        let engine = AVAudioEngine()
        InputDevices.apply(uid: deviceUID, to: engine)
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw RecorderError.formatUnavailable }
        let writer = self.writer
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
            writer?.write(buffer)
        }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in self?.restart() }
        self.engine = engine
        engineStarted = Date()
        engine.prepare()
        try engine.start()
    }

    private func teardownEngine() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }

    private func restart(attempt: Int = 0) {
        guard writer != nil else { return }
        teardownEngine()
        do {
            try startEngine()
        } catch {
            teardownEngine()
            print("[VoiceScribe] Mic restart failed (attempt \(attempt + 1)): \(error.localizedDescription)")
            guard attempt < 10 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.restart(attempt: attempt + 1) }
        }
    }

    /// The engine can stop without a notification; restart if no audio for 3 s
    private func checkAlive() {
        guard let writer, engine != nil else { return }
        let last = max(writer.lastWrite ?? .distantPast, engineStarted)
        if Date().timeIntervalSince(last) > 3 { restart() }
    }
}
