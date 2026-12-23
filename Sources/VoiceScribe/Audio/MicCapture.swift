import AVFoundation
import CoreAudio
import Foundation

/// Streams one microphone as mono Float32 buffers, straight from a Core Audio IO callback.
///
/// Deliberately not AVAudioEngine. When a call app reconfigures the audio hardware, the engine posts
/// configuration changes that its own restart can trigger again (an endless restart loop that records
/// nothing), and `installTap` raises an uncatchable exception if the format moves underneath it.
/// Here a sample-rate change only updates the format used to label the next buffer.
///
/// Core Audio calls can block for a long time, so call `start` and `stop` off the main thread,
/// always from the same serial queue.
final class MicCapture {
    private let requestedUID: String?
    private let onBuffer: (AVAudioPCMBuffer) -> Void
    private let ioQueue = DispatchQueue(label: "voice-scribe.mic.io", qos: .userInteractive)
    private let listenerQueue = DispatchQueue(label: "voice-scribe.mic.listener")

    private var procID: AudioDeviceIOProcID?
    private var rateListener: AudioObjectPropertyListenerBlock?
    private(set) var deviceID = AudioDeviceID(kAudioObjectUnknown)

    private let formatLock = NSLock()
    private var format: AVAudioFormat?

    /// - Parameter deviceUID: microphone to use; nil, empty or disconnected means the macOS default input
    init(deviceUID: String?, onBuffer: @escaping (AVAudioPCMBuffer) -> Void) {
        requestedUID = deviceUID
        self.onBuffer = onBuffer
    }

    func start() throws {
        guard let device = InputDevices.resolve(uid: requestedUID) else { throw RecorderError.noMicrophone }
        deviceID = device
        guard refreshFormat() else { throw RecorderError.formatUnavailable }

        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in _ = self?.refreshFormat() }
        var address = Self.rateAddress
        if AudioObjectAddPropertyListenerBlock(device, &address, listenerQueue, listener) == noErr {
            rateListener = listener
        }

        var proc: AudioDeviceIOProcID?
        let created = AudioDeviceCreateIOProcIDWithBlock(&proc, device, ioQueue) { [weak self] _, input, _, _, _ in
            guard let self, let format = self.formatLock.withLock({ self.format }),
                  let buffer = Self.mono(input, format: format) else { return }
            self.onBuffer(buffer)
        }
        procID = proc
        let status = created == noErr ? AudioDeviceStart(device, proc) : created
        guard status == noErr else {
            stop()
            throw RecorderError.startFailed(status)
        }
    }

    func stop() {
        if let procID {
            AudioDeviceStop(deviceID, procID)
            AudioDeviceDestroyIOProcID(deviceID, procID)
        }
        procID = nil
        if let rateListener {
            var address = Self.rateAddress
            AudioObjectRemovePropertyListenerBlock(deviceID, &address, listenerQueue, rateListener)
        }
        rateListener = nil
        ioQueue.sync {}  // let any in-flight buffer finish
    }

    private static let rateAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyNominalSampleRate,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    private func refreshFormat() -> Bool {
        var address = Self.rateAddress
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &rate) == noErr, rate > 0,
              let new = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)
        else { return false }
        formatLock.withLock { format = new }
        return true
    }

    /// Averages every channel into one, so receivers with one transmitter per channel (e.g. DJI Mic)
    /// keep both voices. IO callbacks deliver interleaved Float32, one buffer per device stream.
    static func mono(_ input: UnsafePointer<AudioBufferList>, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let sampleSize = MemoryLayout<Float>.size
        var frames = Int.max, channels = 0
        for b in list where b.mNumberChannels > 0 && b.mData != nil {
            frames = min(frames, Int(b.mDataByteSize) / (sampleSize * Int(b.mNumberChannels)))
            channels += Int(b.mNumberChannels)
        }
        guard channels > 0, frames > 0,
              let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let target = out.floatChannelData?[0] else { return nil }
        out.frameLength = AVAudioFrameCount(frames)
        for i in 0..<frames { target[i] = 0 }
        let gain = 1 / Float(channels)
        for b in list {
            let n = Int(b.mNumberChannels)
            guard n > 0, let source = b.mData?.assumingMemoryBound(to: Float.self) else { continue }
            for c in 0..<n {
                for i in 0..<frames { target[i] += source[i * n + c] * gain }
            }
        }
        return out
    }
}
