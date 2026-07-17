import Foundation

enum MeetingStatus: String, Codable, Hashable, Sendable {
    case recorded
    case processing
    case ready
    case failed

    var title: String {
        switch self {
        case .recorded:
            return "已录音"
        case .processing:
            return "处理中"
        case .ready:
            return "已完成"
        case .failed:
            return "处理失败"
        }
    }

    var systemImage: String {
        switch self {
        case .recorded:
            return "waveform"
        case .processing:
            return "arrow.triangle.2.circlepath"
        case .ready:
            return "checkmark.circle.fill"
        case .failed:
            return "exclamationmark.triangle.fill"
        }
    }
}

struct TranscriptSegment: Identifiable, Codable, Hashable, Sendable {
    let id: String
    var start: TimeInterval
    var end: TimeInterval
    var speaker: String
    var text: String

    var duration: TimeInterval {
        max(end - start, 0)
    }
}

struct MeetingRecord: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var title: String
    let startedAt: Date
    let endedAt: Date
    let audioFileName: String
    var duration: TimeInterval
    var status: MeetingStatus
    var transcript: [TranscriptSegment]
    var summary: String
    var decisions: [String]
    var speakerNames: [String: String]
    var processingError: String?

    var speakers: [String] {
        Set(transcript.map(\.speaker)).sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
    }

    var wordCount: Int {
        transcript.reduce(into: 0) { count, segment in
            count += segment.text.split(whereSeparator: \.isWhitespace).count
        }
    }

    var searchableText: String {
        [
            title,
            summary,
            decisions.joined(separator: " "),
            transcript.map(\.text).joined(separator: " ")
        ]
        .joined(separator: " ")
        .lowercased()
    }

    func displayName(for speaker: String) -> String {
        let customName = speakerNames[speaker]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return customName.isEmpty ? speaker : customName
    }

    func formattedTranscript() -> String {
        transcript
            .map { segment in
                "[\(Self.formatTimestamp(segment.start))] \(displayName(for: segment.speaker)): \(segment.text)"
            }
            .joined(separator: "\n")
    }

    private static func formatTimestamp(_ time: TimeInterval) -> String {
        let totalSeconds = max(Int(time), 0)
        return String(format: "%02d:%02d", totalSeconds / 60, totalSeconds % 60)
    }
}

struct SummaryResult: Codable, Hashable, Sendable {
    var summary: String
    var decisions: [String]
}
