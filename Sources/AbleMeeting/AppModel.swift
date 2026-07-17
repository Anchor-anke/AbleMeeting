import Combine
import Foundation

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var meetings: [MeetingRecord]
    @Published private(set) var hasAPIKey: Bool
    @Published private(set) var isRecording = false
    @Published private(set) var recordingDuration: TimeInterval = 0
    @Published private(set) var audioLevel: Float = 0
    @Published private(set) var processingMeetingID: UUID?
    @Published private(set) var processingMessage: String?
    @Published private(set) var selectedMeetingID: UUID?
    @Published private(set) var isValidatingAPIKey = false
    @Published private(set) var apiKeyValidationMessage: String?
    @Published var speakerDiarizationEnabled = true {
        didSet {
            UserDefaults.standard.set(
                speakerDiarizationEnabled,
                forKey: Self.speakerDiarizationEnabledKey
            )
        }
    }
    @Published private(set) var speakerDiarizationModelReady = false
    @Published private(set) var speakerDiarizationMessage: String?
    @Published var errorMessage: String?

    private let store: MeetingStore
    private let recorder: AudioRecorder
    private let keychain: KeychainStore
    private let localAPIKeyStore: LocalAPIKeyStore
    private let client: OpenAIClient
    private let speakerModelStore: SpeakerModelStore
    private var recordingID: UUID?
    private var recordingStartedAt: Date?
    private var metricsTimer: Timer?
    private var processingTask: Task<Void, Never>?

    init(
        store: MeetingStore = MeetingStore(),
        recorder: AudioRecorder = AudioRecorder(),
        keychain: KeychainStore = KeychainStore(),
        localAPIKeyStore: LocalAPIKeyStore = LocalAPIKeyStore(),
        client: OpenAIClient = OpenAIClient(),
        speakerModelStore: SpeakerModelStore = SpeakerModelStore()
    ) {
        self.store = store
        self.recorder = recorder
        self.keychain = keychain
        self.localAPIKeyStore = localAPIKeyStore
        self.client = client
        self.speakerModelStore = speakerModelStore
        meetings = store.loadMeetings().map { meeting in
            guard meeting.status == .processing else {
                return meeting
            }
            var recovered = meeting
            recovered.status = .failed
            recovered.processingError = "应用关闭时处理中断，请重试。"
            try? store.save(recovered)
            return recovered
        }
        let localKey = localAPIKeyStore.read()
        let legacyKey = localKey == nil ? keychain.read() : nil
        hasAPIKey = localKey != nil || legacyKey != nil
        selectedMeetingID = meetings.first?.id
        if let savedSetting = UserDefaults.standard.object(
            forKey: Self.speakerDiarizationEnabledKey
        ) as? Bool {
            speakerDiarizationEnabled = savedSetting
        }
        speakerDiarizationModelReady = speakerModelStore.isInstalled
        speakerDiarizationMessage = nil
    }

    var recentMeetings: [MeetingRecord] {
        Array(meetings.prefix(3))
    }

    func meetings(matching searchText: String) -> [MeetingRecord] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else {
            return meetings
        }
        return meetings.filter { $0.searchableText.contains(query) }
    }

    func selectMeeting(_ meetingID: UUID?) {
        selectedMeetingID = meetingID
    }

    func startRecording() async {
        guard !isRecording else {
            return
        }
        guard processingMeetingID == nil else {
            errorMessage = "上一场会议仍在处理中，请等待当前处理完成后再录音。"
            return
        }

        errorMessage = nil
        apiKeyValidationMessage = nil
        speakerDiarizationMessage = nil
        guard await MicrophonePermission.request() else {
            errorMessage = "麦克风权限未开启，请在系统设置中允许 AbleMeeting 使用麦克风。"
            return
        }

        let id = UUID()
        let audioURL = store.audioURL(for: id)
        do {
            try recorder.start(at: audioURL)
            recordingID = id
            recordingStartedAt = Date()
            isRecording = true
            recordingDuration = 0
            audioLevel = 0
            startMetricsTimer()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func stopRecording() {
        guard isRecording, let id = recordingID else {
            return
        }

        stopMetricsTimer()
        let duration = recorder.stop()
        let startedAt = recordingStartedAt ?? Date().addingTimeInterval(-duration)
        let endedAt = Date()
        let audioURL = store.audioURL(for: id)
        let meeting = MeetingRecord(
            id: id,
            title: "会议 \(Self.titleDateFormatter.string(from: startedAt))",
            startedAt: startedAt,
            endedAt: endedAt,
            audioFileName: audioURL.lastPathComponent,
            duration: max(duration, endedAt.timeIntervalSince(startedAt)),
            status: .processing,
            transcript: [],
            summary: "",
            decisions: [],
            speakerNames: [:],
            processingError: nil
        )

        recordingID = nil
        recordingStartedAt = nil
        isRecording = false
        recordingDuration = 0
        audioLevel = 0
        meetings.insert(meeting, at: 0)
        selectedMeetingID = id
        persist(meeting)

        processingTask?.cancel()
        processingMeetingID = id
        processingMessage = "正在准备音频…"
        processingTask = Task { [weak self] in
            await self?.processMeeting(id: id)
        }
    }

    func processMeeting(id: UUID) async {
        guard let initialMeeting = meeting(withID: id) else {
            return
        }

        selectedMeetingID = id
        errorMessage = nil
        guard let apiKey = readAPIKey() else {
            markProcessingFailed(
                id: id,
                message: "请先在设置中配置 MiMo API Key，然后重试。"
            )
            return
        }

        var meeting = initialMeeting
        meeting.status = .processing
        meeting.processingError = nil
        processingMeetingID = id
        processingMessage = "正在准备音频…"
        replace(meeting)

        do {
            processingMessage = speakerDiarizationEnabled
                ? "正在本地分离发言人并转写…"
                : "正在转写会议音频…"
            let transcription = try await client.transcribe(
                audioURL: store.audioURL(for: id),
                apiKey: apiKey,
                speakerDiarizationEnabled: speakerDiarizationEnabled
            )

            meeting.transcript = transcription.segments
            meeting.speakerNames = Dictionary(
                uniqueKeysWithValues: Set(transcription.segments.map(\.speaker))
                    .sorted()
                    .map { ($0, "") }
            )
            speakerDiarizationModelReady = speakerModelStore.isInstalled
            speakerDiarizationMessage = transcription.warning
            processingMessage = "正在生成会议摘要…"
            replace(meeting)

            let summary = try await client.summarize(
                transcript: transcription.segments,
                speakerNames: meeting.speakerNames,
                apiKey: apiKey
            )
            meeting.summary = summary.summary
            meeting.decisions = summary.decisions.filter {
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            meeting.status = .ready
            meeting.processingError = nil
            replace(meeting)
            processingMessage = nil
            processingMeetingID = nil
        } catch is CancellationError {
            processingMessage = nil
            processingMeetingID = nil
        } catch {
            markProcessingFailed(id: id, message: error.localizedDescription)
        }
    }

    func retryProcessing(_ meeting: MeetingRecord) {
        guard processingMeetingID == nil || processingMeetingID == meeting.id else {
            errorMessage = "另一场会议正在处理中，请稍后再试。"
            return
        }
        errorMessage = nil
        speakerDiarizationMessage = nil
        processingTask?.cancel()
        processingMeetingID = meeting.id
        processingMessage = "正在准备音频…"
        processingTask = Task { [weak self] in
            await self?.processMeeting(id: meeting.id)
        }
    }

    func cancelProcessing(_ meeting: MeetingRecord) {
        guard processingMeetingID == meeting.id else {
            return
        }
        processingTask?.cancel()
        processingTask = nil
        guard var canceledMeeting = self.meeting(withID: meeting.id) else {
            processingMeetingID = nil
            processingMessage = nil
            return
        }
        canceledMeeting.status = .failed
        canceledMeeting.processingError = "处理已取消，可以稍后重试。"
        replace(canceledMeeting)
        processingMeetingID = nil
        processingMessage = nil
    }

    func saveMeeting(_ meeting: MeetingRecord) {
        replace(meeting)
    }

    func deleteMeeting(_ meeting: MeetingRecord) {
        if processingMeetingID == meeting.id {
            processingTask?.cancel()
            processingTask = nil
            processingMeetingID = nil
            processingMessage = nil
        }
        meetings.removeAll { $0.id == meeting.id }
        if selectedMeetingID == meeting.id {
            selectedMeetingID = meetings.first?.id
        }
        do {
            try store.delete(meeting)
        } catch {
            errorMessage = "删除会议失败：\(error.localizedDescription)"
        }
    }

    func saveAPIKey(_ value: String) {
        let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedValue.isEmpty else {
            errorMessage = "API Key 不能为空。"
            return
        }
        do {
            try localAPIKeyStore.save(trimmedValue)
            hasAPIKey = true
            errorMessage = nil
            apiKeyValidationMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func removeAPIKey() {
        localAPIKeyStore.delete()
        keychain.delete()
        hasAPIKey = false
        apiKeyValidationMessage = nil
    }

    func validateAPIKey(_ value: String? = nil) async -> Bool {
        let candidate: String?
        if let value {
            let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
            candidate = trimmedValue.isEmpty ? readAPIKey() : trimmedValue
        } else {
            candidate = readAPIKey()
        }

        guard let candidate, !candidate.isEmpty else {
            apiKeyValidationMessage = "请先输入或保存 OpenAI API Key。"
            return false
        }

        isValidatingAPIKey = true
        apiKeyValidationMessage = nil
        defer {
            isValidatingAPIKey = false
        }

        do {
            try await client.validateAPIKey(candidate)
            apiKeyValidationMessage = "连接成功，API Key 可用。"
            return true
        } catch {
            apiKeyValidationMessage = error.localizedDescription
            return false
        }
    }

    func refreshRecordingMetrics() {
        guard isRecording else {
            return
        }
        recordingDuration = recorder.currentTime
        audioLevel = recorder.audioLevel
    }

    func refreshSpeakerModelStatus() {
        speakerDiarizationModelReady = speakerModelStore.isInstalled
    }

    func audioURL(for meeting: MeetingRecord) -> URL {
        store.audioURL(for: meeting.id)
    }

    private func readAPIKey() -> String? {
        localAPIKeyStore.read() ?? keychain.read()
    }

    private func meeting(withID id: UUID) -> MeetingRecord? {
        meetings.first { $0.id == id }
    }

    private func replace(_ meeting: MeetingRecord) {
        guard let index = meetings.firstIndex(where: { $0.id == meeting.id }) else {
            return
        }
        meetings[index] = meeting
        persist(meeting)
    }

    private func persist(_ meeting: MeetingRecord) {
        do {
            try store.save(meeting)
        } catch {
            errorMessage = "保存会议失败：\(error.localizedDescription)"
        }
    }

    private func markProcessingFailed(id: UUID, message: String) {
        guard var meeting = meeting(withID: id) else {
            return
        }
        meeting.status = .failed
        meeting.processingError = message
        replace(meeting)
        processingMessage = nil
        processingMeetingID = nil
        errorMessage = message
    }

    private func startMetricsTimer() {
        metricsTimer?.invalidate()
        metricsTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshRecordingMetrics()
            }
        }
    }

    private func stopMetricsTimer() {
        metricsTimer?.invalidate()
        metricsTimer = nil
    }

    private static let titleDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "MM月dd日 HH:mm"
        return formatter
    }()

    private static let speakerDiarizationEnabledKey = "speakerDiarizationEnabled"
}
