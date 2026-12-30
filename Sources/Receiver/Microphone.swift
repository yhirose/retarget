import AppKit
import AppSupport
import AudioToolbox
import AVFoundation
import Wire

/// This Mac's microphone, recorded only while an app on the sender uses it.
/// Follows the microphone chosen in this Mac's Sound settings.
final class Microphone: @unchecked Sendable {
    private let outbox: Outbox
    /// Starting and stopping can take a while; frames must not wait for it.
    private let queue = DispatchQueue(label: "microphone", qos: .userInitiated)
    private var recording: AudioQueueRef?  // only used on `queue`
    private var wanted = false  // only used on the network thread
    private var recordingWanted = false  // `wanted` as `queue` knows it; only used there

    /// 10 ms: short enough not to be heard as a delay.
    private static let bufferBytes = UInt32(Wire.soundRate / 100 * 2)

    init(outbox: Outbox) { self.outbox = outbox }

    static var permission: PermissionState {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .allowed
        default: .optional
        }
    }
    static var isUndecided: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined }

    /// What the newest frame says; called for every frame.
    func setWanted(_ wanted: Bool) {
        guard wanted != self.wanted else { return }
        self.wanted = wanted
        log(wanted ? "microphone wanted" : "microphone no longer wanted")
        queue.async { [self] in wanted ? start() : stop() }
        if wanted, Self.isUndecided {
            DispatchQueue.main.async { (NSApp.delegate as? AppDelegate)?.askForMicrophone() }
        }
    }

    /// Permission was given while an app was already waiting for sound.
    func permissionGiven() {
        queue.async { [self] in if recordingWanted { start() } }
    }

    private func start() {
        recordingWanted = true
        guard recording == nil, Self.permission == .allowed else { return }
        var format = AudioStreamBasicDescription(
            mSampleRate: Double(Wire.soundRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16,
            mReserved: 0)
        var made: AudioQueueRef?
        var status = AudioQueueNewInput(&format, { context, queue, buffer, _, _, _ in
            let microphone = Unmanaged<Microphone>.fromOpaque(context!).takeUnretainedValue()
            let count = Int(buffer.pointee.mAudioDataByteSize) / 2
            let samples = UnsafeBufferPointer(start: buffer.pointee.mAudioData.assumingMemoryBound(to: Int16.self),
                                              count: count)
            // A failed send ends the connection, which the network thread notices.
            if count > 0 { try? microphone.outbox.send(SoundMessage(samples: Array(samples)).encoded()) }
            AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
        }, Unmanaged.passUnretained(self).toOpaque(), nil, nil, 0, &made)
        guard status == noErr, let made else { return retry("cannot record: \(status)") }
        for _ in 0..<4 {
            var buffer: AudioQueueBufferRef?
            if AudioQueueAllocateBuffer(made, Self.bufferBytes, &buffer) == noErr, let buffer {
                AudioQueueEnqueueBuffer(made, buffer, 0, nil)
            }
        }
        status = AudioQueueStart(made, nil)
        guard status == noErr else {
            AudioQueueDispose(made, true)
            return retry("cannot start recording: \(status)")
        }
        recording = made
        log("recording")
    }

    /// E.g. a USB microphone that is just being connected.
    private func retry(_ problem: String) {
        log(problem)
        queue.asyncAfter(deadline: .now() + 1) { [self] in if recordingWanted { start() } }
    }

    private func stop() {
        recordingWanted = false
        guard let recording else { return }
        AudioQueueDispose(recording, true)  // stops first
        self.recording = nil
        log("stopped recording")
    }
}
