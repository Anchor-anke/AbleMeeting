@preconcurrency import AVFoundation
import Foundation

enum AudioRecorderError: LocalizedError {
    case couldNotStart

    var errorDescription: String? {
        switch self {
        case .couldNotStart:
            return "无法开始录音，请检查麦克风权限和输入设备。"
        }
    }
}

@MainActor
final class AudioRecorder {
    private var recorder: AVAudioRecorder?

    var isRecording: Bool {
        recorder?.isRecording == true
    }

    var currentTime: TimeInterval {
        recorder?.currentTime ?? 0
    }

    var audioLevel: Float {
        guard let recorder else {
            return 0
        }
        recorder.updateMeters()
        let power = recorder.averagePower(forChannel: 0)
        guard power.isFinite else {
            return 0
        }
        let normalized = pow(10, power / 20)
        return min(max(normalized, 0), 1)
    }

    func start(at url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }

        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
            AVEncoderBitRateKey: 128_000
        ]
        let newRecorder = try AVAudioRecorder(url: url, settings: settings)
        newRecorder.isMeteringEnabled = true
        newRecorder.prepareToRecord()
        guard newRecorder.record() else {
            try? FileManager.default.removeItem(at: url)
            throw AudioRecorderError.couldNotStart
        }
        recorder = newRecorder
    }

    func stop() -> TimeInterval {
        let duration = recorder?.currentTime ?? 0
        recorder?.stop()
        recorder = nil
        return duration
    }
}

struct AudioChunk: Sendable {
    let url: URL
    let offset: TimeInterval
    let duration: TimeInterval
}

struct ChunkedAudio: Sendable {
    let chunks: [AudioChunk]
    let temporaryDirectory: URL?
}

enum AudioChunker {
    static let defaultMaximumChunkDuration: TimeInterval = 8 * 60

    static func makeChunks(
        for url: URL,
        maximumChunkDuration: TimeInterval = defaultMaximumChunkDuration
    ) async throws -> ChunkedAudio {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw AudioChunkerError.sourceUnavailable
        }

        let chunkLimit = max(maximumChunkDuration, 1)
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds

        guard duration.isFinite, duration > chunkLimit else {
            return ChunkedAudio(
                chunks: [AudioChunk(url: url, offset: 0, duration: max(duration, 0))],
                temporaryDirectory: nil
            )
        }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AbleMeeting-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )

        do {
            var chunks: [AudioChunk] = []
            var offset: TimeInterval = 0
            var chunkIndex = 0

            while offset < duration {
                let chunkDuration = min(chunkLimit, duration - offset)
                let outputURL = directory.appendingPathComponent("chunk-\(chunkIndex).m4a")
                try await export(
                    asset: asset,
                    timeRange: CMTimeRange(
                        start: CMTime(seconds: offset, preferredTimescale: 600),
                        duration: CMTime(seconds: chunkDuration, preferredTimescale: 600)
                    ),
                    to: outputURL
                )
                chunks.append(
                    AudioChunk(
                        url: outputURL,
                        offset: offset,
                        duration: chunkDuration
                    )
                )
                offset += chunkDuration
                chunkIndex += 1
            }

            return ChunkedAudio(chunks: chunks, temporaryDirectory: directory)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private static func export(
        asset: AVAsset,
        timeRange: CMTimeRange,
        to outputURL: URL
    ) async throws {
        try? FileManager.default.removeItem(at: outputURL)
        guard let exporter = AVAssetExportSession(
            asset: asset,
            presetName: AVAssetExportPresetAppleM4A
        ) else {
            throw AudioChunkerError.exportUnavailable
        }

        exporter.outputURL = outputURL
        exporter.outputFileType = .m4a
        exporter.timeRange = timeRange
        exporter.shouldOptimizeForNetworkUse = true
        let exporterBox = ExportSessionBox(exporter)

        try await withCheckedThrowingContinuation { continuation in
            exporterBox.session.exportAsynchronously {
                switch exporterBox.session.status {
                case .completed:
                    continuation.resume()
                case .failed, .cancelled:
                    continuation.resume(
                        throwing: exporterBox.session.error ?? AudioChunkerError.exportFailed
                    )
                default:
                    continuation.resume(throwing: AudioChunkerError.exportFailed)
                }
            }
        }
    }
}

private final class ExportSessionBox: @unchecked Sendable {
    let session: AVAssetExportSession

    init(_ session: AVAssetExportSession) {
        self.session = session
    }
}

enum AudioChunkerError: LocalizedError {
    case sourceUnavailable
    case exportUnavailable
    case exportFailed

    var errorDescription: String? {
        switch self {
        case .sourceUnavailable:
            return "找不到会议音频文件。"
        case .exportUnavailable:
            return "无法准备长录音分段。"
        case .exportFailed:
            return "长录音分段失败。"
        }
    }
}

enum AudioPayloadError: LocalizedError {
    case conversionUnavailable
    case conversionFailed

    var errorDescription: String? {
        switch self {
        case .conversionUnavailable:
            return "无法将录音转换为 MiMo 支持的音频格式。"
        case .conversionFailed:
            return "录音格式转换失败。"
        }
    }
}

enum AudioPayloadEncoder {
    static func makeWAVData(for url: URL) throws -> Data {
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("AbleMeeting-\(UUID().uuidString).wav")
        defer {
            try? FileManager.default.removeItem(at: outputURL)
        }

        let converterURL = URL(fileURLWithPath: "/usr/bin/afconvert")
        guard FileManager.default.isExecutableFile(atPath: converterURL.path) else {
            throw AudioPayloadError.conversionUnavailable
        }

        let process = Process()
        process.executableURL = converterURL
        process.arguments = [
            "-f", "WAVE",
            "-d", "LEI16@16000",
            url.path,
            outputURL.path
        ]

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            throw AudioPayloadError.conversionFailed
        }

        guard process.terminationStatus == 0 else {
            throw AudioPayloadError.conversionFailed
        }

        let data = try Data(contentsOf: outputURL)
        guard data.count > 44 else {
            throw AudioPayloadError.conversionFailed
        }
        return data
    }
}
