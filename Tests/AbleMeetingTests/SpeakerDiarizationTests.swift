import Foundation
import XCTest
@testable import AbleMeeting

final class SpeakerDiarizationTests: XCTestCase {
    func testOnlineSpeakerClustererReusesSimilarEmbeddingsAndCreatesNewSpeaker() {
        var clusterer = OnlineSpeakerClusterer(matchThreshold: 0.8)

        let first = clusterer.assign([1, 0, 0])
        let sameSpeaker = clusterer.assign([0.98, 0.02, 0])
        let secondSpeaker = clusterer.assign([0, 1, 0])

        XCTAssertEqual(first, "Speaker 1")
        XCTAssertEqual(sameSpeaker, "Speaker 1")
        XCTAssertEqual(secondSpeaker, "Speaker 2")
        XCTAssertEqual(clusterer.clusters.count, 2)
    }

    func testOnlineSpeakerClustererCapsAnonymousSpeakers() {
        var clusterer = OnlineSpeakerClusterer(
            matchThreshold: 0.99,
            maximumSpeakers: 2
        )

        _ = clusterer.assign([1, 0, 0])
        _ = clusterer.assign([0, 1, 0])
        let cappedSpeaker = clusterer.assign([0, 0, 1])

        XCTAssertTrue(["Speaker 1", "Speaker 2"].contains(cappedSpeaker))
        XCTAssertEqual(clusterer.clusters.count, 2)
    }

    func testOfflineClustererRefinesLabelsUsingAllWindows() {
        let labels = OfflineSpeakerClusterer.labels(
            for: [
                [1, 0, 0],
                [0.98, 0.02, 0],
                [0, 1, 0],
                [0.02, 0.98, 0]
            ],
            maximumSpeakers: 2,
            matchThreshold: 0.55
        )

        XCTAssertEqual(labels, [0, 0, 1, 1])
    }

    func testSpeechActivityDetectorFindsSeparateTurns() {
        let sampleRate = 16_000
        var samples = [Float](repeating: 0, count: sampleRate * 4)
        fill(samples: &samples, range: 0.2..<1.4, sampleRate: sampleRate)
        fill(samples: &samples, range: 2.0..<3.2, sampleRate: sampleRate)

        let intervals = SpeechActivityDetector.detect(
            samples: samples,
            sampleRate: sampleRate
        )

        XCTAssertEqual(intervals.count, 2)
        XCTAssertLessThan(intervals[0].startSample, intervals[0].endSample)
        XCTAssertLessThan(intervals[0].endSample, intervals[1].startSample)
    }

    func testFeatureExtractorProducesNormalizedMelFeatures() {
        let sampleRate = 16_000
        let samples = (0..<(sampleRate * 2)).map { index in
            Float(sin(2 * Double.pi * 220 * Double(index) / Double(sampleRate))) * 0.2
        }

        let features = SpeakerFeatureExtractor.logMelFeatures(
            samples: samples,
            sampleRate: sampleRate
        )

        XCTAssertFalse(features.isEmpty)
        XCTAssertEqual(features.count % SpeakerFeatureExtractor.melBinCount, 0)
        XCTAssertTrue(features.allSatisfy(\.isFinite))
        XCTAssertEqual(
            features.count / SpeakerFeatureExtractor.melBinCount,
            200
        )
    }

    func testSpeakerModelStoreUsesApplicationModelsDirectory() {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("AbleMeetingSpeakerModel-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let store = SpeakerModelStore(rootURL: rootURL)

        XCTAssertFalse(store.isInstalled)
        XCTAssertEqual(store.modelURL.deletingLastPathComponent().lastPathComponent, "Models")
        XCTAssertEqual(store.modelURL.lastPathComponent, SpeakerModelStore.modelFileName)
    }

    private func fill(
        samples: inout [Float],
        range: Range<Double>,
        sampleRate: Int
    ) {
        let start = Int(range.lowerBound * Double(sampleRate))
        let end = min(Int(range.upperBound * Double(sampleRate)), samples.count)
        for index in start..<end {
            samples[index] = 0.2
        }
    }
}
