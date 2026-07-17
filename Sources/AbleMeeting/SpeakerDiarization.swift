import Foundation
@preconcurrency import OnnxRuntimeBindings

struct DiarizedAudioSegment: Sendable, Hashable {
    let start: TimeInterval
    let end: TimeInterval
    let speaker: String
    let audioData: Data
}

enum SpeakerDiarizationError: LocalizedError {
    case invalidAudio
    case modelUnavailable
    case inferenceFailed
    case noSpeech

    var errorDescription: String? {
        switch self {
        case .invalidAudio:
            return "无法读取用于说话人识别的音频。"
        case .modelUnavailable:
            return "本地说话人识别模型下载或加载失败。"
        case .inferenceFailed:
            return "本地说话人识别推理失败。"
        case .noSpeech:
            return "没有检测到可用于说话人识别的语音段。"
        }
    }
}

final class SpeakerModelStore: @unchecked Sendable {
    static let modelFileName = "wespeaker_en_voxceleb_CAM++.onnx"

    private let fileManager: FileManager
    private let modelDirectoryURL: URL
    private let remoteURL = URL(
        string: "https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/wespeaker_en_voxceleb_CAM%2B%2B.onnx"
    )!

    init(fileManager: FileManager = .default, rootURL: URL? = nil) {
        self.fileManager = fileManager
        let applicationSupport = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? fileManager.homeDirectoryForCurrentUser
        let appRoot = rootURL ?? applicationSupport.appendingPathComponent(
            "AbleMeeting",
            isDirectory: true
        )
        modelDirectoryURL = appRoot.appendingPathComponent("Models", isDirectory: true)
    }

    var modelURL: URL {
        modelDirectoryURL.appendingPathComponent(Self.modelFileName)
    }

    var isInstalled: Bool {
        guard
            let attributes = try? fileManager.attributesOfItem(atPath: modelURL.path),
            let fileSize = attributes[.size] as? NSNumber
        else {
            return false
        }
        return fileSize.intValue > 1_000_000
    }

    func prepareModel() async throws -> URL {
        if isInstalled {
            return modelURL
        }

        try Task.checkCancellation()
        try fileManager.createDirectory(
            at: modelDirectoryURL,
            withIntermediateDirectories: true
        )

        let (data, response) = try await URLSession.shared.data(from: remoteURL)
        guard
            let httpResponse = response as? HTTPURLResponse,
            (200..<300).contains(httpResponse.statusCode),
            data.count > 1_000_000
        else {
            throw SpeakerDiarizationError.modelUnavailable
        }

        let temporaryURL = modelDirectoryURL
            .appendingPathComponent("\(Self.modelFileName).\(UUID().uuidString).tmp")
        defer {
            try? fileManager.removeItem(at: temporaryURL)
        }
        try data.write(to: temporaryURL, options: [.atomic])
        try fileManager.removeItemIfExists(at: modelURL)
        try fileManager.moveItem(at: temporaryURL, to: modelURL)
        try fileManager.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: modelURL.path
        )
        return modelURL
    }
}

actor SpeakerDiarizer {
    private let modelStore: SpeakerModelStore
    private let clusterMatchThreshold: Float
    private let maximumSpeakers: Int?
    private let embeddingWindowDuration: TimeInterval
    private var environment: ORTEnv?
    private var session: ORTSession?
    private var inputName: String?

    init(
        modelStore: SpeakerModelStore = SpeakerModelStore(),
        clusterMatchThreshold: Float = 0.55,
        maximumSpeakers: Int? = 2,
        embeddingWindowDuration: TimeInterval = 3
    ) {
        self.modelStore = modelStore
        self.clusterMatchThreshold = clusterMatchThreshold
        self.maximumSpeakers = maximumSpeakers
        self.embeddingWindowDuration = embeddingWindowDuration
    }

    func modelIsInstalled() -> Bool {
        modelStore.isInstalled
    }

    func diarize(audioURL: URL) async throws -> [DiarizedAudioSegment] {
        let wavData = try AudioPayloadEncoder.makeWAVData(for: audioURL)
        let wav = try PCM16WAV(data: wavData)
        guard wav.sampleRate == 16_000, wav.channels == 1 else {
            throw SpeakerDiarizationError.invalidAudio
        }

        let intervals = SpeechActivityDetector.detect(samples: wav.samples)
        guard !intervals.isEmpty else {
            throw SpeakerDiarizationError.noSpeech
        }

        let modelURL: URL
        do {
            modelURL = try await modelStore.prepareModel()
            try loadModel(at: modelURL)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as SpeakerDiarizationError {
            throw error
        } catch {
            throw SpeakerDiarizationError.modelUnavailable
        }

        var embeddedWindows: [EmbeddedSampleWindow] = []
        for (intervalIndex, interval) in intervals.enumerated() {
            for window in embeddingWindows(
                for: interval,
                sampleRate: wav.sampleRate
            ) {
                try Task.checkCancellation()
                let samples = embeddingSamples(
                    for: window,
                    source: wav.samples,
                    sampleRate: wav.sampleRate
                )
                let features = SpeakerFeatureExtractor.logMelFeatures(
                    samples: samples,
                    sampleRate: wav.sampleRate
                )
                guard !features.isEmpty else {
                    continue
                }
                let embedding = try makeEmbedding(features: features)
                embeddedWindows.append(
                    EmbeddedSampleWindow(
                        intervalIndex: intervalIndex,
                        embedding: embedding
                    )
                )
            }
        }

        guard !embeddedWindows.isEmpty else {
            throw SpeakerDiarizationError.inferenceFailed
        }
        let speakerLabels = OfflineSpeakerClusterer.labels(
            for: embeddedWindows.map(\.embedding),
            maximumSpeakers: maximumSpeakers,
            matchThreshold: clusterMatchThreshold
        )
        var labelsByInterval = Array(
            repeating: [Int](),
            count: intervals.count
        )
        for (window, label) in zip(embeddedWindows, speakerLabels) {
            labelsByInterval[window.intervalIndex].append(label)
        }
        let labeledIntervals = intervals.enumerated().map { index, interval in
            LabeledSampleInterval(
                startSample: interval.startSample,
                endSample: interval.endSample,
                speaker: "Speaker \((majorityLabel(labelsByInterval[index]) ?? 0) + 1)"
            )
        }
        let mergedIntervals = merge(
            labeledIntervals,
            sampleRate: wav.sampleRate
        )
        guard !mergedIntervals.isEmpty else {
            throw SpeakerDiarizationError.inferenceFailed
        }

        return mergedIntervals.map { interval in
            DiarizedAudioSegment(
                start: Double(interval.startSample) / Double(wav.sampleRate),
                end: Double(interval.endSample) / Double(wav.sampleRate),
                speaker: interval.speaker,
                audioData: PCM16WAV.makeWAVData(
                    samples: Array(wav.samples[interval.startSample..<interval.endSample]),
                    sampleRate: wav.sampleRate
                )
            )
        }
    }

    private func loadModel(at modelURL: URL) throws {
        if session != nil {
            return
        }
        let environment = try ORTEnv(loggingLevel: ORTLoggingLevel.warning)
        let session = try ORTSession(
            env: environment,
            modelPath: modelURL.path,
            sessionOptions: nil
        )
        guard let inputName = try session.inputNames().first else {
            throw SpeakerDiarizationError.inferenceFailed
        }
        self.environment = environment
        self.session = session
        self.inputName = inputName
    }

    private func makeEmbedding(features: [Float]) throws -> [Float] {
        guard
            let session,
            let inputName,
            !features.isEmpty,
            features.count.isMultiple(of: SpeakerFeatureExtractor.melBinCount)
        else {
            throw SpeakerDiarizationError.inferenceFailed
        }

        let inputData = features.withUnsafeBufferPointer { buffer in
            NSMutableData(
                bytes: buffer.baseAddress,
                length: buffer.count * MemoryLayout<Float>.size
            )
        }
        let shape: [NSNumber] = [
            NSNumber(value: 1),
            NSNumber(value: features.count / SpeakerFeatureExtractor.melBinCount),
            NSNumber(value: SpeakerFeatureExtractor.melBinCount)
        ]
        let input = try ORTValue(
            tensorData: inputData,
            elementType: .float,
            shape: shape
        )
        let outputs = try session.run(
            withInputs: [inputName: input],
            outputNames: Set(try session.outputNames()),
            runOptions: nil
        )
        guard let output = outputs.values.first else {
            throw SpeakerDiarizationError.inferenceFailed
        }
        let outputData = try output.tensorData()
        let count = outputData.length / MemoryLayout<Float>.size
        guard count > 0 else {
            throw SpeakerDiarizationError.inferenceFailed
        }
        let pointer = outputData.bytes.assumingMemoryBound(to: Float.self)
        return Array(UnsafeBufferPointer(start: pointer, count: count))
    }

    private func embeddingWindows(
        for interval: SampleInterval,
        sampleRate: Int
    ) -> [SampleInterval] {
        let windowLength = max(
            Int(embeddingWindowDuration * Double(sampleRate)),
            1
        )
        let shiftLength = max(windowLength / 2, 1)
        let intervalLength = interval.endSample - interval.startSample
        guard intervalLength > windowLength else {
            return [interval]
        }

        var windows: [SampleInterval] = []
        var start = interval.startSample
        while start + windowLength <= interval.endSample {
            windows.append(
                SampleInterval(
                    startSample: start,
                    endSample: start + windowLength
                )
            )
            start += shiftLength
        }
        let lastStart = interval.endSample - windowLength
        if windows.last?.startSample != lastStart {
            windows.append(
                SampleInterval(
                    startSample: lastStart,
                    endSample: interval.endSample
                )
            )
        }
        return windows
    }

    private func embeddingSamples(
        for interval: SampleInterval,
        source: [Float],
        sampleRate: Int
    ) -> [Float] {
        let intervalDuration = Double(interval.endSample - interval.startSample)
            / Double(sampleRate)
        guard intervalDuration < embeddingWindowDuration else {
            return Array(source[interval.startSample..<interval.endSample])
        }

        let targetCount = max(
            Int(embeddingWindowDuration * Double(sampleRate)),
            interval.endSample - interval.startSample
        )
        let center = (interval.startSample + interval.endSample) / 2
        let windowStart = center - targetCount / 2
        var window = [Float](repeating: 0, count: targetCount)
        let sourceStart = max(0, windowStart)
        let sourceEnd = min(source.count, windowStart + targetCount)
        guard sourceStart < sourceEnd else {
            return window
        }
        let destinationStart = sourceStart - windowStart
        let sourceSamples = source[sourceStart..<sourceEnd]
        window.replaceSubrange(
            destinationStart..<(destinationStart + sourceSamples.count),
            with: sourceSamples
        )
        return window
    }

    private func majorityLabel(_ labels: [Int]) -> Int? {
        guard !labels.isEmpty else {
            return nil
        }
        var counts: [Int: Int] = [:]
        for label in labels {
            counts[label, default: 0] += 1
        }
        return counts.max { lhs, rhs in
            lhs.value == rhs.value ? lhs.key > rhs.key : lhs.value < rhs.value
        }?.key
    }

    private func merge(
        _ intervals: [LabeledSampleInterval],
        sampleRate: Int
    ) -> [LabeledSampleInterval] {
        guard !intervals.isEmpty else {
            return []
        }
        let maximumDuration = sampleRate * 20
        let mergeGap = sampleRate * 2 / 5
        var merged: [LabeledSampleInterval] = []

        for interval in intervals {
            guard let previous = merged.last else {
                merged.append(interval)
                continue
            }
            let gap = interval.startSample - previous.endSample
            let combinedDuration = interval.endSample - previous.startSample
            if previous.speaker == interval.speaker,
               gap <= mergeGap,
               combinedDuration <= maximumDuration {
                merged[merged.count - 1] = LabeledSampleInterval(
                    startSample: previous.startSample,
                    endSample: interval.endSample,
                    speaker: previous.speaker
                )
            } else {
                merged.append(interval)
            }
        }
        return merged
    }
}

struct SampleInterval: Sendable, Hashable {
    let startSample: Int
    let endSample: Int
}

private struct LabeledSampleInterval: Sendable, Hashable {
    let startSample: Int
    let endSample: Int
    let speaker: String
}

private struct EmbeddedSampleWindow {
    let intervalIndex: Int
    let embedding: [Float]
}

enum SpeechActivityDetector {
    static func detect(
        samples: [Float],
        sampleRate: Int = 16_000,
        frameDuration: TimeInterval = 0.03,
        hopDuration: TimeInterval = 0.01,
        minimumSpeechDuration: TimeInterval = 0.55,
        maximumSpeechDuration: TimeInterval = 12
    ) -> [SampleInterval] {
        let frameLength = max(Int(Double(sampleRate) * frameDuration), 1)
        let hopLength = max(Int(Double(sampleRate) * hopDuration), 1)
        guard samples.count >= frameLength else {
            return []
        }

        var energies: [Float] = []
        var frameStarts: [Int] = []
        var frameStart = 0
        while frameStart + frameLength <= samples.count {
            let frame = samples[frameStart..<(frameStart + frameLength)]
            let meanSquare = frame.reduce(into: Float(0)) { result, sample in
                result += sample * sample
            } / Float(frameLength)
            energies.append(sqrt(meanSquare))
            frameStarts.append(frameStart)
            frameStart += hopLength
        }

        guard let maximumEnergy = energies.max(), maximumEnergy > 0.005 else {
            return []
        }
        let sortedEnergies = energies.sorted()
        let noiseIndex = min(
            sortedEnergies.count - 1,
            max(0, Int(Double(sortedEnergies.count) * 0.2))
        )
        let noiseFloor = sortedEnergies[noiseIndex]
        let threshold = max(0.012, noiseFloor * 2.2)
        let silenceGap = Int(Double(sampleRate) * 0.35)
        let minimumSamples = Int(Double(sampleRate) * minimumSpeechDuration)
        let maximumSamples = Int(Double(sampleRate) * maximumSpeechDuration)
        let padding = Int(Double(sampleRate) * 0.08)

        var detected: [SampleInterval] = []
        var currentStart: Int?
        var currentEnd = 0

        for index in energies.indices {
            let start = frameStarts[index]
            let end = min(start + frameLength, samples.count)
            if energies[index] >= threshold {
                currentStart = currentStart ?? start
                currentEnd = end
                continue
            }

            guard let speechStart = currentStart else {
                continue
            }
            if start - currentEnd <= silenceGap {
                continue
            }
            appendIntervals(
                startSample: speechStart,
                endSample: currentEnd,
                sampleCount: samples.count,
                minimumSamples: minimumSamples,
                maximumSamples: maximumSamples,
                padding: padding,
                to: &detected
            )
            currentStart = nil
            currentEnd = 0
        }

        if let speechStart = currentStart {
            appendIntervals(
                startSample: speechStart,
                endSample: currentEnd,
                sampleCount: samples.count,
                minimumSamples: minimumSamples,
                maximumSamples: maximumSamples,
                padding: padding,
                to: &detected
            )
        }
        return detected
    }

    private static func appendIntervals(
        startSample: Int,
        endSample: Int,
        sampleCount: Int,
        minimumSamples: Int,
        maximumSamples: Int,
        padding: Int,
        to intervals: inout [SampleInterval]
    ) {
        guard endSample - startSample >= minimumSamples else {
            return
        }
        let paddedStart = max(0, startSample - padding)
        let paddedEnd = min(sampleCount, endSample + padding)
        var currentStart = paddedStart
        while currentStart < paddedEnd {
            let currentEnd = min(currentStart + maximumSamples, paddedEnd)
            guard currentEnd - currentStart >= minimumSamples else {
                break
            }
            intervals.append(
                SampleInterval(startSample: currentStart, endSample: currentEnd)
            )
            currentStart = currentEnd
        }
    }
}

enum SpeakerFeatureExtractor {
    static let melBinCount = 80

    static func logMelFeatures(
        samples: [Float],
        sampleRate: Int
    ) -> [Float] {
        let frameLength = Int(Double(sampleRate) * 0.025)
        let hopLength = Int(Double(sampleRate) * 0.01)
        let fftSize = 512
        guard frameLength > 0, hopLength > 0, !samples.isEmpty else {
            return []
        }

        // Match kaldi-native-fbank's `snip_edges = false` behavior. CAM++
        // models are trained with these boundary frames included.
        let frameCount = max(1, (samples.count + hopLength / 2) / hopLength)
        let firstFrameOffset = (hopLength - frameLength) / 2
        let filterBank = makeMelFilterBank(
            sampleRate: sampleRate,
            fftSize: fftSize
        )
        var features = [Float](
            repeating: 0,
            count: frameCount * melBinCount
        )

        for frameIndex in 0..<frameCount {
            let start = frameIndex * hopLength + firstFrameOffset
            var rawFrame = [Float](repeating: 0, count: frameLength)
            for index in 0..<frameLength {
                let sampleIndex = start + index
                if samples.indices.contains(sampleIndex) {
                    rawFrame[index] = samples[sampleIndex]
                }
            }

            let frameMean = rawFrame.reduce(into: Float(0), +=) / Float(frameLength)
            var frame = [Float](repeating: 0, count: fftSize)
            for index in 0..<frameLength {
                let current = rawFrame[index] - frameMean
                let previous = index > 0
                    ? rawFrame[index - 1] - frameMean
                    : 0
                let preEmphasized = current - 0.97 * previous
                let hanning = 0.5 - 0.5 * cos(
                    2 * Double.pi * Double(index) / Double(frameLength - 1)
                )
                // Kaldi's default "povey" window is used by the reference
                // WeSpeaker preprocessing, rather than a Hamming window.
                frame[index] = preEmphasized * Float(pow(hanning, 0.85))
            }

            let powerSpectrum = fftPowerSpectrum(frame)
            for melIndex in 0..<melBinCount {
                var energy: Float = 0
                for bin in filterBank[melIndex].indices {
                    energy += powerSpectrum[bin] * filterBank[melIndex][bin]
                }
                features[frameIndex * melBinCount + melIndex] = log(
                    max(energy, 1e-10)
                )
            }
        }

        for melIndex in 0..<melBinCount {
            var mean: Float = 0
            for frameIndex in 0..<frameCount {
                mean += features[frameIndex * melBinCount + melIndex]
            }
            mean /= Float(frameCount)
            for frameIndex in 0..<frameCount {
                features[frameIndex * melBinCount + melIndex] -= mean
            }
        }
        return features
    }

    private static func makeMelFilterBank(
        sampleRate: Int,
        fftSize: Int
    ) -> [[Float]] {
        let minimumMel = hzToMel(20)
        let maximumMel = hzToMel(Double(sampleRate) / 2)
        let melPoints = (0...(melBinCount + 1)).map { index in
            melToHz(
                minimumMel
                    + (maximumMel - minimumMel)
                    * Double(index)
                    / Double(melBinCount + 1)
            )
        }
        let bins = melPoints.map { frequency in
            min(
                fftSize / 2,
                max(0, Int(floor((Double(fftSize + 1) * frequency) / Double(sampleRate))))
            )
        }

        var filterBank = Array(
            repeating: Array(repeating: Float(0), count: fftSize / 2 + 1),
            count: melBinCount
        )
        for melIndex in 0..<melBinCount {
            let left = bins[melIndex]
            let center = bins[melIndex + 1]
            let right = bins[melIndex + 2]
            if center > left {
                for bin in left..<center {
                    filterBank[melIndex][bin] = Float(bin - left) / Float(center - left)
                }
            }
            if right > center {
                for bin in center..<right {
                    filterBank[melIndex][bin] = Float(right - bin) / Float(right - center)
                }
            }
        }
        return filterBank
    }

    private static func hzToMel(_ frequency: Double) -> Double {
        1127 * log(1 + frequency / 700)
    }

    private static func melToHz(_ mel: Double) -> Double {
        700 * (exp(mel / 1127) - 1)
    }

    private static func fftPowerSpectrum(_ input: [Float]) -> [Float] {
        let count = input.count
        var real = input
        var imaginary = [Float](repeating: 0, count: count)

        var reversed = 0
        if count > 1 {
            for index in 1..<count {
                var bit = count >> 1
                while (reversed & bit) != 0 {
                    reversed ^= bit
                    bit >>= 1
                }
                reversed ^= bit
                if index < reversed {
                    real.swapAt(index, reversed)
                }
            }
        }

        var length = 2
        while length <= count {
            let angle = -2 * Double.pi / Double(length)
            let stepReal = Float(cos(angle))
            let stepImaginary = Float(sin(angle))
            let halfLength = length / 2

            var blockStart = 0
            while blockStart < count {
                var currentReal: Float = 1
                var currentImaginary: Float = 0
                for offset in 0..<halfLength {
                    let evenIndex = blockStart + offset
                    let oddIndex = evenIndex + halfLength
                    let transformedReal = currentReal * real[oddIndex]
                        - currentImaginary * imaginary[oddIndex]
                    let transformedImaginary = currentReal * imaginary[oddIndex]
                        + currentImaginary * real[oddIndex]
                    let evenReal = real[evenIndex]
                    let evenImaginary = imaginary[evenIndex]
                    real[evenIndex] = evenReal + transformedReal
                    imaginary[evenIndex] = evenImaginary + transformedImaginary
                    real[oddIndex] = evenReal - transformedReal
                    imaginary[oddIndex] = evenImaginary - transformedImaginary

                    let nextReal = currentReal * stepReal
                        - currentImaginary * stepImaginary
                    currentImaginary = currentReal * stepImaginary
                        + currentImaginary * stepReal
                    currentReal = nextReal
                }
                blockStart += length
            }
            length <<= 1
        }

        return (0...(count / 2)).map { index in
            let magnitude = real[index] * real[index]
                + imaginary[index] * imaginary[index]
            return magnitude / Float(count)
        }
    }
}

struct OnlineSpeakerClusterer: Sendable {
    let matchThreshold: Float
    let maximumSpeakers: Int?
    private(set) var clusters: [SpeakerCluster] = []

    init(
        matchThreshold: Float = 0.55,
        maximumSpeakers: Int? = nil
    ) {
        self.matchThreshold = matchThreshold
        self.maximumSpeakers = maximumSpeakers
    }

    mutating func assign(_ embedding: [Float]) -> String {
        let normalized = Self.normalized(embedding)
        guard !normalized.isEmpty else {
            return "Speaker 1"
        }

        if let bestIndex = clusters.indices.max(by: {
            Self.cosine(normalized, clusters[$0].centroid)
                < Self.cosine(normalized, clusters[$1].centroid)
        }) {
            let similarity = Self.cosine(normalized, clusters[bestIndex].centroid)
            let reachedSpeakerLimit = maximumSpeakers.map {
                clusters.count >= max($0, 1)
            } ?? false
            if similarity >= matchThreshold || reachedSpeakerLimit {
                let cluster = clusters[bestIndex]
                let weight = Float(cluster.sampleCount)
                let updated = zip(cluster.centroid, normalized).map {
                    ($0 * weight + $1) / (weight + 1)
                }
                clusters[bestIndex].centroid = Self.normalized(updated)
                clusters[bestIndex].sampleCount += 1
                return cluster.id
            }
        }

        let id = "Speaker \(clusters.count + 1)"
        clusters.append(
            SpeakerCluster(
                id: id,
                centroid: normalized,
                sampleCount: 1
            )
        )
        return id
    }

    static func cosine(_ lhs: [Float], _ rhs: [Float]) -> Float {
        guard lhs.count == rhs.count, !lhs.isEmpty else {
            return 0
        }
        var dot: Float = 0
        var lhsMagnitude: Float = 0
        var rhsMagnitude: Float = 0
        for index in lhs.indices {
            dot += lhs[index] * rhs[index]
            lhsMagnitude += lhs[index] * lhs[index]
            rhsMagnitude += rhs[index] * rhs[index]
        }
        guard lhsMagnitude > 0, rhsMagnitude > 0 else {
            return 0
        }
        return dot / sqrt(lhsMagnitude * rhsMagnitude)
    }

    static func normalized(_ values: [Float]) -> [Float] {
        let magnitude = sqrt(values.reduce(into: Float(0)) {
            $0 += $1 * $1
        })
        guard magnitude > 0, magnitude.isFinite else {
            return []
        }
        return values.map { $0 / magnitude }
    }
}

enum OfflineSpeakerClusterer {
    static func labels(
        for embeddings: [[Float]],
        maximumSpeakers: Int?,
        matchThreshold: Float
    ) -> [Int] {
        let normalizedEmbeddings = embeddings.map(OnlineSpeakerClusterer.normalized)
        guard !normalizedEmbeddings.isEmpty else {
            return []
        }

        var clusters = normalizedEmbeddings.enumerated().map { index, embedding in
            Cluster(
                memberIndices: [index],
                centroid: embedding,
                sampleCount: 1
            )
        }
        let targetCount = maximumSpeakers.map {
            min(max($0, 1), clusters.count)
        }

        if let targetCount {
            while clusters.count > targetCount {
                guard let pair = closestPair(in: clusters) else {
                    break
                }
                merge(pair.first, pair.second, in: &clusters)
            }
        }

        if maximumSpeakers == nil {
            while clusters.count > 1,
                  let pair = closestPair(in: clusters),
                  pair.similarity >= matchThreshold {
                merge(pair.first, pair.second, in: &clusters)
            }
        }

        var labels = [Int](repeating: 0, count: embeddings.count)
        let orderedClusters = clusters.sorted {
            ($0.memberIndices.min() ?? .max) < ($1.memberIndices.min() ?? .max)
        }
        for (label, cluster) in orderedClusters.enumerated() {
            for memberIndex in cluster.memberIndices {
                labels[memberIndex] = label
            }
        }
        return labels
    }

    private static func closestPair(
        in clusters: [Cluster]
    ) -> (first: Int, second: Int, similarity: Float)? {
        guard clusters.count > 1 else {
            return nil
        }
        var bestPair: (first: Int, second: Int, similarity: Float)?
        for first in 0..<(clusters.count - 1) {
            for second in (first + 1)..<clusters.count {
                let similarity = OnlineSpeakerClusterer.cosine(
                    clusters[first].centroid,
                    clusters[second].centroid
                )
                if bestPair == nil || similarity > bestPair!.similarity {
                    bestPair = (first, second, similarity)
                }
            }
        }
        return bestPair
    }

    private static func merge(
        _ first: Int,
        _ second: Int,
        in clusters: inout [Cluster]
    ) {
        let firstCluster = clusters[first]
        let secondCluster = clusters[second]
        let firstWeight = Float(firstCluster.sampleCount)
        let secondWeight = Float(secondCluster.sampleCount)
        let centroid = zip(firstCluster.centroid, secondCluster.centroid).map {
            ($0 * firstWeight + $1 * secondWeight)
                / (firstWeight + secondWeight)
        }
        clusters[first] = Cluster(
            memberIndices: firstCluster.memberIndices + secondCluster.memberIndices,
            centroid: OnlineSpeakerClusterer.normalized(centroid),
            sampleCount: firstCluster.sampleCount + secondCluster.sampleCount
        )
        clusters.remove(at: second)
    }

    private struct Cluster {
        let memberIndices: [Int]
        let centroid: [Float]
        let sampleCount: Int
    }
}

struct SpeakerCluster: Sendable, Hashable {
    let id: String
    var centroid: [Float]
    var sampleCount: Int
}

private struct PCM16WAV: Sendable {
    let sampleRate: Int
    let channels: Int
    let samples: [Float]

    init(data: Data) throws {
        guard data.count >= 44 else {
            throw SpeakerDiarizationError.invalidAudio
        }
        guard
            String(data: data[0..<4], encoding: .ascii) == "RIFF",
            String(data: data[8..<12], encoding: .ascii) == "WAVE"
        else {
            throw SpeakerDiarizationError.invalidAudio
        }

        var format: UInt16?
        var channels: UInt16?
        var sampleRate: UInt32?
        var bitsPerSample: UInt16?
        var sampleData: Data?
        var offset = 12

        while offset + 8 <= data.count {
            let chunkID = String(data: data[offset..<(offset + 4)], encoding: .ascii)
            let chunkSize = Int(Self.readUInt32(data, at: offset + 4))
            let contentStart = offset + 8
            let contentEnd = min(contentStart + chunkSize, data.count)
            guard contentStart <= contentEnd else {
                break
            }

            if chunkID == "fmt " && contentEnd - contentStart >= 16 {
                format = Self.readUInt16(data, at: contentStart)
                channels = Self.readUInt16(data, at: contentStart + 2)
                sampleRate = Self.readUInt32(data, at: contentStart + 4)
                bitsPerSample = Self.readUInt16(data, at: contentStart + 14)
            } else if chunkID == "data" {
                sampleData = Data(data[contentStart..<contentEnd])
            }
            offset = contentEnd + (chunkSize.isMultiple(of: 2) ? 0 : 1)
        }

        guard
            format == 1 || format == 0xFFFE,
            let channelCount = channels,
            channelCount == 1,
            let rate = sampleRate,
            rate == 16_000,
            let bits = bitsPerSample,
            bits == 16,
            let sampleData
        else {
            throw SpeakerDiarizationError.invalidAudio
        }

        var samples = [Float]()
        samples.reserveCapacity(sampleData.count / 2)
        var sampleOffset = 0
        while sampleOffset + 1 < sampleData.count {
            let value = Int16(bitPattern: Self.readUInt16(sampleData, at: sampleOffset))
            samples.append(Float(value) / Float(Int16.max))
            sampleOffset += 2
        }
        guard !samples.isEmpty else {
            throw SpeakerDiarizationError.invalidAudio
        }

        self.sampleRate = Int(rate)
        self.channels = Int(channelCount)
        self.samples = samples
    }

    static func makeWAVData(samples: [Float], sampleRate: Int) -> Data {
        let pcmData = samples.withUnsafeBufferPointer { buffer in
            var data = Data()
            data.reserveCapacity(buffer.count * 2)
            for sample in buffer {
                let clamped = max(-1, min(1, sample))
                let value = Int16(clamping: Int(clamped * Float(Int16.max)))
                var littleEndian = value.littleEndian
                withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
            }
            return data
        }

        var result = Data()
        result.append(contentsOf: Data("RIFF".utf8))
        appendUInt32(UInt32(36 + pcmData.count), to: &result)
        result.append(contentsOf: Data("WAVE".utf8))
        result.append(contentsOf: Data("fmt ".utf8))
        appendUInt32(16, to: &result)
        appendUInt16(1, to: &result)
        appendUInt16(1, to: &result)
        appendUInt32(UInt32(sampleRate), to: &result)
        appendUInt32(UInt32(sampleRate * 2), to: &result)
        appendUInt16(2, to: &result)
        appendUInt16(16, to: &result)
        result.append(contentsOf: Data("data".utf8))
        appendUInt32(UInt32(pcmData.count), to: &result)
        result.append(pcmData)
        return result
    }

    private static func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func appendUInt16(_ value: UInt16, to data: inout Data) {
        var littleEndian = value.littleEndian
        withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
    }

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        var littleEndian = value.littleEndian
        withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
    }
}

private extension FileManager {
    func removeItemIfExists(at url: URL) throws {
        if fileExists(atPath: url.path) {
            try removeItem(at: url)
        }
    }
}
