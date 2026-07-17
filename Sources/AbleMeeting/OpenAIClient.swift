import Foundation

enum AIProvider: String, Equatable, Sendable {
    case mimo
    case openAI

    var displayName: String {
        switch self {
        case .mimo:
            return "Xiaomi MiMo"
        case .openAI:
            return "OpenAI"
        }
    }
}

enum OpenAIClientError: LocalizedError {
    case invalidAPIKey
    case invalidResponse
    case requestFailed(String)
    case emptyTranscription
    case emptySummary

    var errorDescription: String? {
        switch self {
        case .invalidAPIKey:
            return "请先在设置中配置 MiMo API Key。"
        case .invalidResponse:
            return "云端返回了无法识别的结果。"
        case let .requestFailed(message):
            return message
        case .emptyTranscription:
            return "没有识别到有效的语音内容。"
        case .emptySummary:
            return "没有生成有效的会议总结。"
        }
    }
}

struct OpenAIConfiguration: Sendable {
    var provider: AIProvider = .mimo
    var baseURL: URL = URL(string: "https://api.xiaomimimo.com/v1")!
    var transcriptionModel = "mimo-v2.5-asr"
    var summaryModel = "mimo-v2.5"
    var audioChunkDuration: TimeInterval = 60
    var requestTimeout: TimeInterval = 600
    var speakerDiarizationEnabled = true
}

struct TranscriptionResult: Sendable {
    let segments: [TranscriptSegment]
    let usedSpeakerDiarization: Bool
    let warning: String?
}

actor OpenAIClient {
    private let session: URLSession
    private let configuration: OpenAIConfiguration
    private let transcriptionEndpoint: URL
    private let chatEndpoint: URL
    private let modelsEndpoint: URL
    private let diarizer: SpeakerDiarizer

    init(
        session: URLSession = .shared,
        configuration: OpenAIConfiguration = OpenAIConfiguration(),
        diarizer: SpeakerDiarizer = SpeakerDiarizer()
    ) {
        self.session = session
        self.configuration = configuration
        self.diarizer = diarizer
        transcriptionEndpoint = configuration.baseURL
            .appendingPathComponent("audio/transcriptions")
        chatEndpoint = configuration.baseURL
            .appendingPathComponent("chat/completions")
        modelsEndpoint = configuration.baseURL.appendingPathComponent("models")
    }

    func validateAPIKey(_ apiKey: String) async throws {
        guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw OpenAIClientError.invalidAPIKey
        }

        if configuration.provider == .mimo {
            let requestBody = ChatCompletionRequest(
                model: configuration.summaryModel,
                messages: [
                    ChatMessage(role: "user", content: "请只回复：OK")
                ],
                responseFormat: ResponseFormat(type: "json_object"),
                temperature: 0,
                thinking: ThinkingConfiguration(type: "disabled")
            )
            var request = URLRequest(url: chatEndpoint)
            request.httpMethod = "POST"
            applyAuthentication(apiKey, to: &request)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(requestBody)
            _ = try await perform(request)
            return
        }

        var request = URLRequest(url: modelsEndpoint)
        request.httpMethod = "GET"
        applyAuthentication(apiKey, to: &request)
        _ = try await perform(request)
    }

    func transcribe(
        audioURL: URL,
        apiKey: String,
        speakerDiarizationEnabled: Bool? = nil
    ) async throws -> TranscriptionResult {
        guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw OpenAIClientError.invalidAPIKey
        }

        let shouldDiarize = speakerDiarizationEnabled ?? configuration.speakerDiarizationEnabled
        if configuration.provider == .mimo, shouldDiarize {
            do {
                let diarizedAudio = try await diarizer.diarize(audioURL: audioURL)
                guard !diarizedAudio.isEmpty else {
                    throw SpeakerDiarizationError.noSpeech
                }
                let segments = try await transcribeMiMoSegments(
                    diarizedAudio,
                    apiKey: apiKey
                )
                guard !segments.isEmpty else {
                    throw SpeakerDiarizationError.inferenceFailed
                }
                return TranscriptionResult(
                    segments: segments,
                    usedSpeakerDiarization: true,
                    warning: nil
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as OpenAIClientError {
                throw error
            } catch {
                let fallbackSegments = try await transcribeUsingChunks(
                    audioURL: audioURL,
                    apiKey: apiKey
                )
                return TranscriptionResult(
                    segments: fallbackSegments,
                    usedSpeakerDiarization: false,
                    warning: "本地说话人识别不可用，已回退到普通转写。"
                )
            }
        }

        let segments = try await transcribeUsingChunks(
            audioURL: audioURL,
            apiKey: apiKey
        )
        return TranscriptionResult(
            segments: segments,
            usedSpeakerDiarization: false,
            warning: nil
        )
    }

    private func transcribeUsingChunks(
        audioURL: URL,
        apiKey: String
    ) async throws -> [TranscriptSegment] {
        let chunkedAudio = try await AudioChunker.makeChunks(
            for: audioURL,
            maximumChunkDuration: configuration.audioChunkDuration
        )
        defer {
            if let temporaryDirectory = chunkedAudio.temporaryDirectory {
                try? FileManager.default.removeItem(at: temporaryDirectory)
            }
        }

        var allSegments: [TranscriptSegment] = []
        for chunk in chunkedAudio.chunks {
            try Task.checkCancellation()
            let response = try await transcribeChunk(
                chunk: chunk,
                apiKey: apiKey,
                offset: chunk.offset
            )
            allSegments.append(contentsOf: response)
        }

        guard !allSegments.isEmpty else {
            throw OpenAIClientError.emptyTranscription
        }
        return allSegments
    }

    private func transcribeMiMoSegments(
        _ segments: [DiarizedAudioSegment],
        apiKey: String
    ) async throws -> [TranscriptSegment] {
        var transcript: [TranscriptSegment] = []
        transcript.reserveCapacity(segments.count)

        for (index, segment) in segments.enumerated() {
            try Task.checkCancellation()
            guard let text = try await requestMiMoTranscription(
                audioData: segment.audioData,
                apiKey: apiKey
            ) else {
                continue
            }
            transcript.append(
                TranscriptSegment(
                    id: "diarized-\(index)-\(Int(segment.start * 1_000))",
                    start: segment.start,
                    end: segment.end,
                    speaker: segment.speaker,
                    text: text
                )
            )
        }
        return transcript
    }

    func summarize(
        transcript: [TranscriptSegment],
        speakerNames: [String: String],
        apiKey: String
    ) async throws -> SummaryResult {
        guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw OpenAIClientError.invalidAPIKey
        }

        let transcriptText = transcript
            .map { segment in
                let name = speakerNames[segment.speaker] ?? segment.speaker
                return "[\(formatTimestamp(segment.start))] \(name): \(segment.text)"
            }
            .joined(separator: "\n")
        let boundedTranscript = String(transcriptText.prefix(120_000))

        let requestBody = ChatCompletionRequest(
            model: configuration.summaryModel,
            messages: [
                ChatMessage(
                    role: "system",
                    content: """
                    你是一个可靠的会议记录助手。输入可能是中文、英文或中英混合的会议转写。
                    请只根据转写内容生成结果，不要补充或猜测未提及的信息。
                    返回严格的 JSON 对象，不要使用 Markdown 代码围栏，格式必须是：
                    {"summary":"简洁的会议摘要","decisions":["明确的关键决定"]}
                    summary 使用与会议最主要语言一致的表达；没有明确决定时 decisions 返回空数组。
                    """
                ),
                ChatMessage(
                    role: "user",
                    content: "请整理以下会议转写：\n\n\(boundedTranscript)"
                )
            ],
            responseFormat: ResponseFormat(type: "json_object"),
            temperature: 0.2,
            thinking: configuration.provider == .mimo
                ? ThinkingConfiguration(type: "disabled")
                : nil
        )

        var request = URLRequest(url: chatEndpoint)
        request.httpMethod = "POST"
        applyAuthentication(apiKey, to: &request)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(requestBody)

        let data = try await perform(request)
        let response = try JSONDecoder().decode(ChatCompletionResponse.self, from: data)
        guard let content = response.choices.first?.message.content?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !content.isEmpty
        else {
            throw OpenAIClientError.emptySummary
        }

        let normalizedContent = content
            .replacingOccurrences(of: "```json", with: "")
            .replacingOccurrences(of: "```", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = try? JSONDecoder().decode(
            SummaryResult.self,
            from: Data(normalizedContent.utf8)
        ) {
            return parsed
        }

        return SummaryResult(summary: normalizedContent, decisions: [])
    }

    private func transcribeChunk(
        chunk: AudioChunk,
        apiKey: String,
        offset: TimeInterval
    ) async throws -> [TranscriptSegment] {
        switch configuration.provider {
        case .mimo:
            return try await transcribeMiMoChunk(
                chunk: chunk,
                apiKey: apiKey
            )
        case .openAI:
            return try await transcribeOpenAIChunk(
                audioURL: chunk.url,
                apiKey: apiKey,
                offset: offset
            )
        }
    }

    private func transcribeMiMoChunk(
        chunk: AudioChunk,
        apiKey: String
    ) async throws -> [TranscriptSegment] {
        let audioData = try AudioPayloadEncoder.makeWAVData(for: chunk.url)
        guard let text = try await requestMiMoTranscription(
            audioData: audioData,
            apiKey: apiKey
        ) else {
            return []
        }
        return [
            TranscriptSegment(
                id: "\(chunk.url.deletingPathExtension().lastPathComponent)-asr",
                start: chunk.offset,
                end: chunk.offset + chunk.duration,
                speaker: "发言人",
                text: text
            )
        ]
    }

    private func requestMiMoTranscription(
        audioData: Data,
        apiKey: String
    ) async throws -> String? {
        let base64Audio = audioData.base64EncodedString()
        let requestBody = MiMoAudioRequest(
            model: configuration.transcriptionModel,
            messages: [
                MiMoAudioMessage(
                    role: "user",
                    content: [
                        MiMoAudioContent(
                            type: "input_audio",
                            inputAudio: MiMoInputAudio(
                                data: "data:audio/wav;base64,\(base64Audio)"
                            )
                        )
                    ]
                )
            ],
            asrOptions: MiMoASROptions(language: "auto")
        )

        var request = URLRequest(url: chatEndpoint)
        request.httpMethod = "POST"
        applyAuthentication(apiKey, to: &request)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(requestBody)

        let data = try await perform(request)
        let response = try JSONDecoder().decode(ChatCompletionResponse.self, from: data)
        guard let text = response.choices.first?.message.content?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !text.isEmpty
        else {
            return nil
        }
        return text
    }

    private func transcribeOpenAIChunk(
        audioURL: URL,
        apiKey: String,
        offset: TimeInterval
    ) async throws -> [TranscriptSegment] {
        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()
        appendField(
            name: "model",
            value: configuration.transcriptionModel,
            boundary: boundary,
            to: &body
        )
        appendField(name: "response_format", value: "diarized_json", boundary: boundary, to: &body)
        appendField(name: "chunking_strategy", value: "auto", boundary: boundary, to: &body)

        let audioData = try Data(contentsOf: audioURL)
        appendFile(
            name: "file",
            filename: audioURL.lastPathComponent,
            mimeType: mimeType(for: audioURL),
            data: audioData,
            boundary: boundary,
            to: &body
        )
        body.append(Data("--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: transcriptionEndpoint)
        request.httpMethod = "POST"
        applyAuthentication(apiKey, to: &request)
        request.setValue(
            "multipart/form-data; boundary=\(boundary)",
            forHTTPHeaderField: "Content-Type"
        )
        request.httpBody = body

        let data = try await perform(request)
        let response = try JSONDecoder().decode(TranscriptionResponse.self, from: data)
        let responseSegments = response.segments ?? response.utterances
        if let segments = responseSegments, !segments.isEmpty {
            return segments.enumerated().compactMap { index, segment in
                let text = segment.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !text.isEmpty else {
                    return nil
                }
                let start = max(segment.start ?? 0, 0)
                let end = max(segment.end ?? start, start)
                let segmentID = segment.id ?? "\(index)"
                let speaker = segment.speaker?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return TranscriptSegment(
                    id: "\(audioURL.deletingPathExtension().lastPathComponent)-\(segmentID)",
                    start: start + offset,
                    end: end + offset,
                    speaker: speaker.isEmpty ? "发言人" : speaker,
                    text: text
                )
            }
        }

        guard let text = response.text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty
        else {
            return []
        }
        return [
            TranscriptSegment(
                id: "\(audioURL.lastPathComponent)-0",
                start: offset,
                end: offset,
                speaker: "发言人",
                text: text
            )
        ]
    }

    private func applyAuthentication(_ apiKey: String, to request: inout URLRequest) {
        switch configuration.provider {
        case .mimo:
            request.setValue(apiKey, forHTTPHeaderField: "api-key")
        case .openAI:
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
    }

    private func perform(_ request: URLRequest) async throws -> Data {
        var request = request
        request.timeoutInterval = configuration.requestTimeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw OpenAIClientError.invalidResponse
            }
            guard (200..<300).contains(httpResponse.statusCode) else {
                let fallbackMessage = "云端请求失败（HTTP \(httpResponse.statusCode)）。"
                throw OpenAIClientError.requestFailed(
                    sanitizeAPIError(
                        parseAPIError(from: data) ?? fallbackMessage
                    )
                )
            }
            return data
        } catch let error as OpenAIClientError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw OpenAIClientError.requestFailed("网络请求失败：\(error.localizedDescription)")
        }
    }

    private func appendField(
        name: String,
        value: String,
        boundary: String,
        to data: inout Data
    ) {
        data.append(Data("--\(boundary)\r\n".utf8))
        data.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
        data.append(Data("\(value)\r\n".utf8))
    }

    private func appendFile(
        name: String,
        filename: String,
        mimeType: String,
        data fileData: Data,
        boundary: String,
        to data: inout Data
    ) {
        data.append(Data("--\(boundary)\r\n".utf8))
        data.append(
            Data(
                "Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\n"
                    .utf8
            )
        )
        data.append(Data("Content-Type: \(mimeType)\r\n\r\n".utf8))
        data.append(fileData)
        data.append(Data("\r\n".utf8))
    }

    private func mimeType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "wav":
            return "audio/wav"
        case "mp3":
            return "audio/mpeg"
        case "mp4", "m4a":
            return "audio/mp4"
        default:
            return "application/octet-stream"
        }
    }

    private func parseAPIError(from data: Data) -> String? {
        guard
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let error = object["error"] as? [String: Any],
            let message = error["message"] as? String
        else {
            return nil
        }
        if let code = error["code"] as? String, !code.isEmpty {
            return "\(message)（\(code)）"
        }
        return message
    }

    private func sanitizeAPIError(_ message: String) -> String {
        var sanitized = message
        for marker in ["data:audio/", "data:image/"] {
            guard let range = sanitized.range(of: marker, options: .caseInsensitive) else {
                continue
            }
            sanitized = String(sanitized[..<range.lowerBound]) + "（音频数据已省略）"
        }
        if sanitized.count > 500 {
            sanitized = String(sanitized.prefix(500)) + "…"
        }
        return sanitized
    }

    private func formatTimestamp(_ time: TimeInterval) -> String {
        let totalSeconds = max(Int(time), 0)
        return String(format: "%02d:%02d", totalSeconds / 60, totalSeconds % 60)
    }
}

private struct TranscriptionResponse: Decodable {
    let text: String?
    let segments: [TranscriptionSegmentResponse]?
    let utterances: [TranscriptionSegmentResponse]?
}

private struct TranscriptionSegmentResponse: Decodable {
    let id: String?
    let start: TimeInterval?
    let end: TimeInterval?
    let speaker: String?
    let text: String?
}

private struct ChatCompletionRequest: Encodable {
    let model: String
    let messages: [ChatMessage]
    let responseFormat: ResponseFormat
    let temperature: Double
    let thinking: ThinkingConfiguration?

    enum CodingKeys: String, CodingKey {
        case model
        case messages
        case responseFormat = "response_format"
        case temperature
        case thinking
    }
}

private struct ChatMessage: Encodable {
    let role: String
    let content: String
}

private struct ResponseFormat: Encodable {
    let type: String
}

private struct ThinkingConfiguration: Encodable {
    let type: String
}

private struct ChatCompletionResponse: Decodable {
    let choices: [ChatChoice]
}

private struct ChatChoice: Decodable {
    let message: ChatMessageResponse
}

private struct ChatMessageResponse: Decodable {
    let content: String?
}

private struct MiMoAudioRequest: Encodable {
    let model: String
    let messages: [MiMoAudioMessage]
    let asrOptions: MiMoASROptions

    enum CodingKeys: String, CodingKey {
        case model
        case messages
        case asrOptions = "asr_options"
    }
}

private struct MiMoAudioMessage: Encodable {
    let role: String
    let content: [MiMoAudioContent]
}

private struct MiMoAudioContent: Encodable {
    let type: String
    let inputAudio: MiMoInputAudio

    enum CodingKeys: String, CodingKey {
        case type
        case inputAudio = "input_audio"
    }
}

private struct MiMoInputAudio: Encodable {
    let data: String
}

private struct MiMoASROptions: Encodable {
    let language: String
}
