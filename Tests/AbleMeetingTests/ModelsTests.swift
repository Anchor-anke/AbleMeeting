import Foundation
import XCTest
@testable import AbleMeeting

final class ModelsTests: XCTestCase {
    func testMeetingRecordRoundTripsThroughJSON() throws {
        let date = Date(timeIntervalSince1970: 1_725_000_000)
        let meeting = MeetingRecord(
            id: UUID(),
            title: "产品讨论",
            startedAt: date,
            endedAt: date.addingTimeInterval(900),
            audioFileName: "meeting.m4a",
            duration: 900,
            status: .ready,
            transcript: [
                TranscriptSegment(
                    id: "segment-1",
                    start: 0,
                    end: 4.5,
                    speaker: "A",
                    text: "我们先确认范围。"
                )
            ],
            summary: "确认第一版范围。",
            decisions: ["先实现本地会议历史"],
            speakerNames: ["A": "主持人"],
            processingError: nil
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let data = try encoder.encode(meeting)
        let decoded = try decoder.decode(MeetingRecord.self, from: data)

        XCTAssertEqual(decoded, meeting)
    }

    func testDisplayNameFallsBackToOriginalSpeakerLabel() {
        let date = Date()
        let meeting = MeetingRecord(
            id: UUID(),
            title: "测试",
            startedAt: date,
            endedAt: date,
            audioFileName: "meeting.m4a",
            duration: 0,
            status: .recorded,
            transcript: [],
            summary: "",
            decisions: [],
            speakerNames: ["A": "  "],
            processingError: nil
        )

        XCTAssertEqual(meeting.displayName(for: "A"), "A")
        XCTAssertEqual(meeting.displayName(for: "B"), "B")
    }

    func testMeetingRecordProvidesTranscriptStatsAndSearchText() {
        let date = Date(timeIntervalSince1970: 1_725_000_000)
        let meeting = MeetingRecord(
            id: UUID(),
            title: "季度产品评审",
            startedAt: date,
            endedAt: date.addingTimeInterval(120),
            audioFileName: "review.m4a",
            duration: 120,
            status: .ready,
            transcript: [
                TranscriptSegment(
                    id: "one",
                    start: 0,
                    end: 4,
                    speaker: "speaker_1",
                    text: "We should ship the beta next week."
                ),
                TranscriptSegment(
                    id: "two",
                    start: 4,
                    end: 8,
                    speaker: "speaker_2",
                    text: "同意，周五前完成验收。"
                )
            ],
            summary: "确认 beta 发布计划。",
            decisions: ["周五前完成验收"],
            speakerNames: ["speaker_1": "Alex", "speaker_2": "李明"],
            processingError: nil
        )

        XCTAssertEqual(meeting.speakers, ["speaker_1", "speaker_2"])
        XCTAssertEqual(meeting.wordCount, 8)
        XCTAssertTrue(meeting.searchableText.contains("beta"))
        XCTAssertTrue(meeting.formattedTranscript().contains("Alex"))
        XCTAssertTrue(meeting.formattedTranscript().contains("周五前完成验收"))
    }

    func testMeetingStorePersistsAndDeletesMeetingFiles() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("AbleMeetingTests-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let store = MeetingStore(rootURL: rootURL)
        let date = Date(timeIntervalSince1970: 1_725_000_000)
        let meeting = MeetingRecord(
            id: UUID(),
            title: "存储测试",
            startedAt: date,
            endedAt: date.addingTimeInterval(30),
            audioFileName: "\(UUID().uuidString).m4a",
            duration: 30,
            status: .recorded,
            transcript: [],
            summary: "",
            decisions: [],
            speakerNames: [:],
            processingError: nil
        )

        try store.save(meeting)
        let audioURL = store.audioURL(for: meeting.id)
        try Data("audio".utf8).write(to: audioURL)

        XCTAssertEqual(store.loadMeetings(), [meeting])
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))

        try store.delete(meeting)

        XCTAssertTrue(store.loadMeetings().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path))
    }

    func testDefaultAIConfigurationTargetsMiMo() {
        let configuration = OpenAIConfiguration()

        XCTAssertEqual(configuration.provider, .mimo)
        XCTAssertEqual(configuration.baseURL.absoluteString, "https://api.xiaomimimo.com/v1")
        XCTAssertEqual(configuration.transcriptionModel, "mimo-v2.5-asr")
        XCTAssertEqual(configuration.summaryModel, "mimo-v2.5")
        XCTAssertTrue(configuration.speakerDiarizationEnabled)
    }
}
