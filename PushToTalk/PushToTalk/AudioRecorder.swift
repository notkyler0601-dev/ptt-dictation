import AVFoundation
import Accelerate
import CoreAudio
import os

/// Captures mic audio between hotkey press and release.
///
/// Mirrors the prototype's Recorder: the engine runs only while the key is
/// held, so the mic (and the orange privacy indicator) is live only during
/// dictation. Starting costs a few tens of ms — inaudible at speech pace.
///
/// Bluetooth headphones: a headset can either play music in full quality
/// (A2DP) or run its microphone (HFP "call mode", low-bitrate mono) — never
/// both. macOS makes AirPods the default input when they connect, so
/// recording from "the default mic" drops whatever is playing (Spotify…) to
/// phone-call quality for every dictation. To avoid that we record from the
/// Mac's built-in mic whenever the default input is a Bluetooth device
/// (Prefs.avoidBluetoothMic, on by default). The headset's mic is then never
/// opened, so it never leaves music mode.
final class AudioRecorder {
    /// Latest input level (0–1), called on the main thread per tap buffer
    /// (~10–12×/s). Drives the HUD bars.
    var onLevel: ((Float) -> Void)?

    /// Whisper's native input rate. Everything downstream assumes this.
    static let sampleRate: Double = 16_000

    private static let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: sampleRate,
        channels: 1,
        interleaved: false
    )!

    /// One engine per recording, created in start() and dropped in stop().
    /// An engine caches its input node's device and format, and both go
    /// stale when we point it at a different device or headphones connect —
    /// a fresh engine always starts from the system's current state.
    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var samples: [Float] = []
    // The tap callback runs on an internal audio queue while stop() is
    // called from main — guard the shared sample buffer (and the level
    // bookkeeping below).
    private let lock = NSLock()
    /// Loudness (RMS) of the newest tap buffer and of the loudest one in
    /// this recording — together they answer "is the user still mid-word?"
    private var lastRMS: Float = 0
    private var peakRMS: Float = 0
    /// When start() was called, to log how long capture took to begin.
    private var startRequested: CFAbsoluteTime = 0
    private var sawFirstBuffer = false

    private static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "PushToTalk", category: "audio")

    enum RecorderError: Error {
        case noInputFormat
    }

    /// Ask for mic access up front (at launch) so the system dialog doesn't
    /// eat the first dictation.
    func requestPermission() {
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
    }

    /// True when the newest buffer still carries speech-level sound: at
    /// least a tenth as loud as the loudest moment of this recording. Room
    /// noise sits far below that; the tail of a word does not. The app
    /// checks this at key release to decide whether to keep listening for
    /// a moment (releasing mid-word otherwise clips the last word).
    var isSpeechActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return peakRMS > 0 && lastRMS > peakRMS * 0.1
    }

    func start() throws {
        lock.lock()
        samples.removeAll(keepingCapacity: true)
        lastRMS = 0
        peakRMS = 0
        sawFirstBuffer = false
        startRequested = CFAbsoluteTimeGetCurrent()
        lock.unlock()

        if UserDefaults.standard.bool(forKey: Prefs.avoidBluetoothMic),
           let builtIn = Self.builtInMicIfDefaultIsBluetooth() {
            do {
                try startEngine(on: builtIn)
                Self.log.notice("recording from the built-in mic (default input is Bluetooth)")
                return
            } catch {
                // Never lose a dictation over this: fall through and record
                // from the default device like before.
                Self.log.notice("built-in mic unavailable (\(String(describing: error), privacy: .public)); using the default input")
            }
        }
        try startEngine(on: nil)
    }

    /// Builds a fresh engine and starts capturing. `device` nil = the
    /// system's default input.
    private func startEngine(on device: AudioDeviceID?) throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        if let device {
            // The input node is a wrapper around a HAL audio unit, which is
            // what actually talks to the hardware; this re-points it from
            // the default device to ours. Must happen before the tap is
            // installed, because the tap format is device-specific.
            try input.auAudioUnit.setDeviceID(device)
        }

        // inputFormat = what the hardware delivers; outputFormat = what the
        // node hands to taps. They normally match. If they disagree right
        // after a device switch, the hardware one is the truth — and a tap
        // whose sample rate differs from the hardware's raises an Obj-C
        // exception (a crash; Swift can't catch those).
        let hardware = input.inputFormat(forBus: 0)
        var native = input.outputFormat(forBus: 0)
        if native.sampleRate != hardware.sampleRate { native = hardware }

        // A 0 Hz native format means no usable input (typically mic
        // permission not granted yet) — AVAudioConverter would crash on it.
        guard native.sampleRate > 0,
              let converter = AVAudioConverter(from: native, to: Self.outputFormat)
        else { throw RecorderError.noInputFormat }
        // One converter per recording session: a sample-rate converter keeps
        // internal filter state between buffers, so the same instance must
        // see the whole stream for seam-free resampling.
        self.converter = converter

        input.installTap(onBus: 0, bufferSize: 4096, format: native) { [weak self] buffer, _ in
            self?.ingest(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            self.converter = nil
            throw error
        }
        self.engine = engine
    }

    /// Stops the engine and returns everything captured, as 16 kHz mono
    /// Float32 — exactly what Whisper wants.
    func stop() -> [Float] {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        converter = nil

        lock.lock()
        defer { lock.unlock() }
        let captured = samples
        samples = []
        return captured
    }

    private func ingest(_ buffer: AVAudioPCMBuffer) {
        // The format check is a rail: feeding a converter buffers in a
        // format it wasn't built for produces garbage or crashes.
        guard let converter, buffer.frameLength > 0,
              buffer.format.sampleRate == converter.inputFormat.sampleRate,
              buffer.format.channelCount == converter.inputFormat.channelCount
        else { return }

        // Level for the HUD, from the raw buffer before any conversion.
        if let channel = buffer.floatChannelData?[0] {
            let rms = vDSP.rootMeanSquare(
                UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            lock.lock()
            lastRMS = rms
            peakRMS = max(peakRMS, rms)
            let isFirst = !sawFirstBuffer
            sawFirstBuffer = true
            let requested = startRequested
            lock.unlock()
            if isFirst {
                // How much of the start of a dictation the mic misses: the
                // gap between the key going down and the first captured
                // sample (this buffer's arrival minus its own length).
                // Speech in that gap is lost, so it is worth knowing.
                let length = Double(buffer.frameLength) / buffer.format.sampleRate
                let gap = CFAbsoluteTimeGetCurrent() - requested - length
                Self.log.notice("capture began \(Int(max(0, gap) * 1000)) ms after key-down")
            }
            // Speech RMS lives roughly in 0.01–0.3; scale so normal talking
            // visibly moves the bars and loud speech saturates.
            let level = min(1, rms * 10)
            DispatchQueue.main.async { self.onLevel?(level) }
        }

        // Convert this chunk to 16 kHz mono. The output buffer is freshly
        // allocated and ours; the *input* buffer belongs to the engine and is
        // reused after this callback returns (Gotcha 5), so all data must be
        // out of it before we return — which the convert call does.
        let ratio = Self.outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 16
        guard let converted = AVAudioPCMBuffer(
            pcmFormat: Self.outputFormat, frameCapacity: capacity) else { return }

        var fed = false
        var conversionError: NSError?
        converter.convert(to: converted, error: &conversionError) { _, status in
            // Feed exactly this one buffer, then report "dry for now" (NOT
            // end-of-stream, which would flush the resampler's state and
            // click at every chunk boundary).
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return buffer
        }

        guard conversionError == nil,
              converted.frameLength > 0,
              let channel = converted.floatChannelData?[0]
        else { return }

        lock.lock()
        samples.append(contentsOf: UnsafeBufferPointer(
            start: channel, count: Int(converted.frameLength)))
        lock.unlock()
    }
}

// MARK: - Picking the input device (Core Audio)

/// Core Audio describes hardware as numbered "objects" with properties you
/// read by address (selector + scope + element) — a C API, hence the
/// pointers. Everything here is a cheap property read; nothing opens a
/// device.
private extension AudioRecorder {
    /// The built-in mic's device ID — but only when the system's default
    /// input is a Bluetooth device and this Mac has a usable built-in mic
    /// (a closed-lid MacBook or a Mac mini doesn't). nil means "just use the
    /// default input".
    static func builtInMicIfDefaultIsBluetooth() -> AudioDeviceID? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard let current = uint32Property(system, kAudioHardwarePropertyDefaultInputDevice),
              let transport = uint32Property(current, kAudioDevicePropertyTransportType),
              transport == kAudioDeviceTransportTypeBluetooth
                || transport == kAudioDeviceTransportTypeBluetoothLE
        else { return nil }

        return allDevices().first { device in
            uint32Property(device, kAudioDevicePropertyTransportType)
                == kAudioDeviceTransportTypeBuiltIn && hasInputStreams(device)
        }
    }

    static func uint32Property(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector
    ) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr
        else { return nil }
        return value
    }

    static func allDevices() -> [AudioDeviceID] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        var devices = [AudioDeviceID](
            repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &devices) == noErr
        else { return [] }
        return devices
    }

    /// The built-in speakers are a "built-in" device too; only the mic has
    /// streams on the input side.
    static func hasInputStreams(_ device: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr
            && size > 0
    }
}
