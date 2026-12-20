import AudioIO
import Foundation
#if canImport(AVFoundation)
import AVFoundation
#endif

// Off Apple, core reads and writes WAV only, so every other format goes through ffmpeg.

enum Media {
    static func decodeMono(_ path: String, sampleRate: Double) async throws -> [Float] {
        #if canImport(AVFoundation)
        return try await AudioIO.decode(path: path, sampleRate: sampleRate)
        #else
        if isWAV(path) { return try await AudioIO.decode(path: path, sampleRate: sampleRate) }
        let tools = try FFmpeg.require(for: path, fallback: "pass a WAV file")
        return try FFmpeg.decodeAudio(path, sampleRate: sampleRate, channels: 1, tools: tools)[0]
        #endif
    }

    static func decodeChannels(_ path: String, sampleRate: Double) async throws -> [[Float]] {
        #if canImport(AVFoundation)
        return try await AudioIO.decodeChannels(path: path, sampleRate: sampleRate)
        #else
        if isWAV(path) { return try await AudioIO.decodeChannels(path: path, sampleRate: sampleRate) }
        let tools = try FFmpeg.require(for: path, fallback: "pass a WAV file")
        return try FFmpeg.decodeAudio(path, sampleRate: sampleRate, tools: tools)
        #endif
    }

    static func write(_ channels: [[Float]], sampleRate: Double, to path: String) throws {
        let wav = Data(AudioIO.encodeWAV(Resample.interleave(channels), sampleRate: Int(sampleRate),
                                         channels: channels.count))
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        if ext == "wav" || ext == "wave" {
            try wav.write(to: URL(fileURLWithPath: path))
            return
        }
        let tools = try FFmpeg.require(for: path, fallback: "pass --output with a .wav name")
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("desertant-\(UUID().uuidString).wav")
        try wav.write(to: scratch)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try FFmpeg.encode(wav: scratch.path, to: path, tools: tools)
    }

    static func convertAudio(_ input: String, to output: String) async throws {
        let channels = try await decodeChannels(input, sampleRate: 48_000)
        #if canImport(AVFoundation)
        let ext = URL(fileURLWithPath: output).pathExtension.lowercased()
        guard ext != "wav" else { return try write(channels, sampleRate: 48_000, to: output) }
        let settings: [String: Any] = switch ext {
        case "m4a": [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: channels.count, AVEncoderBitRateKey: 192_000]
        default: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: channels.count,
                  AVLinearPCMBitDepthKey: 16, AVLinearPCMIsBigEndianKey: ext == "aiff" || ext == "aif", AVLinearPCMIsFloatKey: false]
        }
        guard !channels.isEmpty else { throw RunError("audio file has no channels.") }
        let frames = channels.first?.count ?? 0
        let file = try AVAudioFile(forWriting: URL(fileURLWithPath: output), settings: settings)
        guard frames > 0 else { return }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(frames)),
              let data = buffer.floatChannelData else { throw RunError("could not write \(URL(fileURLWithPath: output).lastPathComponent).") }
        for (c, samples) in channels.enumerated() where c < Int(file.processingFormat.channelCount) {
            let count = min(frames, samples.count)
            samples.withUnsafeBufferPointer { ptr in
                guard let base = ptr.baseAddress, count > 0 else { return }
                data[c].update(from: base, count: count)
            }
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        try file.write(from: buffer)
        #else
        try requireWriter(for: output)
        try write(channels, sampleRate: 48_000, to: output)
        #endif
    }

    static func requireWriter(for path: String) throws {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        guard ext != "wav", ext != "wave", FFmpeg.tools == nil else { return }
        let name = URL(fileURLWithPath: path).lastPathComponent
        throw RunError("writing \(name) needs ffmpeg, which is not installed. Install ffmpeg with \(FFmpeg.installHint), or pass --output with a .wav name.")
    }

    static func isWAV(_ path: String) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        let head = [UInt8](handle.readData(ofLength: 12))
        return head.count == 12 && Array(head[0..<4]) == Array("RIFF".utf8) && Array(head[8..<12]) == Array("WAVE".utf8)
    }
}
