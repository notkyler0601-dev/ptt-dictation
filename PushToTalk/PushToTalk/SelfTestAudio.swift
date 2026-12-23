import AVFoundation

/// Reads an audio file as the 16 kHz mono Float32 samples the recognizers
/// expect — the self-test's stand-in for the microphone.
enum SelfTestAudio {
    enum LoadError: Error {
        case unreadable
    }

    static func load(_ path: String) throws -> [Float] {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let source = file.processingFormat
        guard let target = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: AudioRecorder.sampleRate,
                channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source, to: target),
              let input = AVAudioPCMBuffer(
                pcmFormat: source, frameCapacity: AVAudioFrameCount(file.length))
        else { throw LoadError.unreadable }
        try file.read(into: input)

        let capacity = AVAudioFrameCount(
            Double(input.frameLength) * target.sampleRate / source.sampleRate) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity)
        else { throw LoadError.unreadable }

        // Whole file in one go: hand the converter the single input buffer,
        // then tell it the stream has ended so it flushes its tail.
        var fed = false
        var conversionError: NSError?
        converter.convert(to: output, error: &conversionError) { _, status in
            if fed {
                status.pointee = .endOfStream
                return nil
            }
            fed = true
            status.pointee = .haveData
            return input
        }
        if let conversionError { throw conversionError }
        guard let channel = output.floatChannelData?[0] else { throw LoadError.unreadable }
        return Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
    }
}
