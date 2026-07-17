import AppKit
import SwiftUI

struct MenuBarView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("AbleMeeting")
                        .font(.headline)
                    Text(model.isRecording ? "正在录音" : "本地会议助手")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: model.isRecording ? "record.circle.fill" : "waveform")
                    .foregroundStyle(model.isRecording ? .red : .accentColor)
                    .font(.title3)
            }

            if model.isRecording {
                recordingControls
            } else {
                Button {
                    Task {
                        await model.startRecording()
                    }
                } label: {
                    Label("开始录音", systemImage: "record.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }

            if let processingMessage = model.processingMessage {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(processingMessage)
                        .font(.caption)
                        .lineLimit(2)
                }
                .padding(.vertical, 2)
            }

            if let errorMessage = model.errorMessage {
                ErrorBanner(message: errorMessage) {
                    model.errorMessage = nil
                }
            }

            Divider()

            HStack {
                Text("最近会议")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button("打开全部") {
                    openWindow(id: "main")
                }
                .buttonStyle(.link)
                .font(.caption)
            }

            if model.recentMeetings.isEmpty {
                Text("还没有会议记录")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ForEach(model.recentMeetings) { meeting in
                    Button {
                        model.selectMeeting(meeting.id)
                        openWindow(id: "main")
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: meeting.status.systemImage)
                                .foregroundStyle(statusColor(for: meeting.status))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(meeting.title)
                                    .lineLimit(1)
                                Text(meeting.startedAt.formatted(
                                    .dateTime.month().day().hour().minute()
                                ))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider()

            HStack {
                Button {
                    openWindow(id: "settings")
                } label: {
                    Label("设置", systemImage: "gearshape")
                }
                .buttonStyle(.borderless)
                Spacer()
                Button("退出") {
                    NSApplication.shared.terminate(nil)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(width: 340)
    }

    private func statusColor(for status: MeetingStatus) -> Color {
        switch status {
        case .ready:
            return .green
        case .failed:
            return .orange
        case .processing:
            return .accentColor
        case .recorded:
            return .secondary
        }
    }

    private var recordingControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                RecordingIndicator(size: 9)
                VStack(alignment: .leading, spacing: 2) {
                    Text("正在录音")
                        .font(.subheadline.weight(.semibold))
                    Text("麦克风已开启")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(formatDuration(model.recordingDuration))
                    .font(.system(.title3, design: .monospaced).weight(.semibold))
            }

            AudioLevelMeter(level: model.audioLevel, barCount: 24)
                .frame(maxWidth: .infinity)

            Button("停止录音", role: .destructive) {
                model.stopRecording()
            }
            .buttonStyle(.bordered)
            .frame(maxWidth: .infinity)
        }
        .padding(12)
        .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .stroke(.red.opacity(0.22), lineWidth: 1)
        }
    }
}

struct MainWindowView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @State private var searchText = ""

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                List(
                    selection: Binding(
                        get: { model.selectedMeetingID },
                        set: { model.selectMeeting($0) }
                    )
                ) {
                    if model.meetings.isEmpty {
                        ContentUnavailableView(
                            "还没有会议",
                            systemImage: "waveform",
                            description: Text("从下方直接新建一个会议。")
                        )
                    } else if model.meetings(matching: searchText).isEmpty {
                        ContentUnavailableView.search(text: searchText)
                    } else {
                        ForEach(model.meetings(matching: searchText)) { meeting in
                            MeetingRow(meeting: meeting)
                                .tag(meeting.id)
                        }
                        .onDelete(perform: deleteMeetings)
                    }
                }
                .listStyle(.sidebar)
                .searchable(text: $searchText, prompt: "搜索会议")

                Divider()

                newMeetingButton
            }
            .navigationTitle("会议库")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        if model.isRecording {
                            model.stopRecording()
                        } else {
                            Task {
                                await model.startRecording()
                            }
                        }
                    } label: {
                        if model.isRecording {
                            Label(
                                "停止 \(formatDuration(model.recordingDuration))",
                                systemImage: "stop.circle.fill"
                            )
                        } else {
                            Label("开始录音", systemImage: "record.circle")
                        }
                    }
                    .tint(model.isRecording ? .red : .accentColor)
                    .help(model.isRecording ? "停止录音" : "开始录音")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        openWindow(id: "settings")
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .help("设置")
                }
            }
        } detail: {
            ZStack {
                if let selectedMeetingID = model.selectedMeetingID,
                   let meeting = model.meetings.first(where: { $0.id == selectedMeetingID }) {
                    MeetingDetailView(meeting: meeting)
                        .id(meeting.id)
                } else {
                    ContentUnavailableView(
                        "选择一个会议",
                        systemImage: "text.bubble",
                        description: Text("会议转写和总结会显示在这里。")
                    )
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if model.isRecording {
                    RecordingStatusBar(
                        duration: model.recordingDuration,
                        audioLevel: model.audioLevel,
                        stop: model.stopRecording
                    )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .frame(minWidth: 1_020, minHeight: 680)
        .overlay(alignment: .bottom) {
            if let errorMessage = model.errorMessage {
                ErrorBanner(message: errorMessage) {
                    model.errorMessage = nil
                }
                .frame(maxWidth: 620)
                .padding()
            }
        }
        .onAppear {
            NSApp.activate(ignoringOtherApps: true)
            if model.selectedMeetingID == nil {
                model.selectMeeting(model.meetings.first?.id)
            }
        }
        .onChange(of: model.meetings) { _, meetings in
            guard let selectedMeetingID = model.selectedMeetingID else {
                model.selectMeeting(meetings.first?.id)
                return
            }
            if !meetings.contains(where: { $0.id == selectedMeetingID }) {
                model.selectMeeting(meetings.first?.id)
            }
        }
    }

    private var newMeetingButton: some View {
        Button {
            Task {
                await model.startRecording()
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "plus.circle.fill")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("直接新建一个会议")
                        .font(.subheadline.weight(.semibold))
                    Text(model.isRecording ? "当前正在录音" : "点击后立即开始录音")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .padding(10)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .stroke(.separator.opacity(0.5), lineWidth: 1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .disabled(model.isRecording || model.processingMeetingID != nil)
    }

    private func deleteMeetings(at offsets: IndexSet) {
        let visibleMeetings = model.meetings(matching: searchText)
        for index in offsets {
            guard visibleMeetings.indices.contains(index) else {
                continue
            }
            model.deleteMeeting(visibleMeetings[index])
        }
    }
}

private struct MeetingRow: View {
    let meeting: MeetingRecord

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: iconName)
                .foregroundStyle(iconColor)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                Text(meeting.title)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(meeting.startedAt.formatted(
                        .dateTime.year().month().day().hour().minute()
                    ))
                    Text(formatDuration(meeting.duration))
                    if !meeting.transcript.isEmpty {
                        Text("\(meeting.transcript.count) 段")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
    }

    private var iconName: String {
        meeting.status.systemImage
    }

    private var iconColor: Color {
        switch meeting.status {
        case .ready:
            return .green
        case .failed:
            return .orange
        default:
            return .secondary
        }
    }
}

struct MeetingDetailView: View {
    @EnvironmentObject private var model: AppModel
    let meeting: MeetingRecord

    @State private var title: String
    @State private var speakerNames: [String: String]
    @State private var showingDeleteConfirmation = false
    @State private var copiedSection: String?

    init(meeting: MeetingRecord) {
        self.meeting = meeting
        _title = State(initialValue: meeting.title)
        _speakerNames = State(initialValue: meeting.speakerNames)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header

                if let processingError = meeting.processingError {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 8) {
                            Text(processingError)
                                .font(.subheadline)
                            Button("重试处理") {
                                model.retryProcessing(meeting)
                            }
                            .buttonStyle(.bordered)
                        }
                        Spacer()
                    }
                    .padding(14)
                    .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                }

                if meeting.status == .processing {
                    processingCard
                }

                if model.selectedMeetingID == meeting.id,
                   let speakerMessage = model.speakerDiarizationMessage {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "person.2.wave.2")
                            .foregroundStyle(.orange)
                        Text(speakerMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(12)
                    .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                }

                if !meeting.summary.isEmpty {
                    summarySection
                }

                if !meeting.decisions.isEmpty {
                    decisionsSection
                }

                transcriptSection
            }
            .padding(26)
        }
        .toolbar {
            ToolbarItem {
                Button("保存修改") {
                    saveChanges()
                }
                .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            ToolbarItem {
                Button(role: .destructive) {
                    showingDeleteConfirmation = true
                } label: {
                    Image(systemName: "trash")
                }
            }
        }
        .confirmationDialog(
            "删除这条会议记录？",
            isPresented: $showingDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) {
                model.deleteMeeting(meeting)
            }
            Button("取消", role: .cancel) {}
        }
        .onChange(of: meeting.speakerNames) { _, names in
            speakerNames = names
        }
        .onChange(of: meeting.title) { _, newTitle in
            if title == meeting.title {
                title = newTitle
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("会议标题", text: $title)
                .font(.title2.weight(.semibold))
                .textFieldStyle(.plain)
            HStack(spacing: 10) {
                Label(
                    meeting.startedAt.formatted(
                        .dateTime.year().month().day().hour().minute()
                    ),
                    systemImage: "calendar"
                )
                Label(formatDuration(meeting.duration), systemImage: "clock")
                StatusBadge(status: meeting.status)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private var processingCard: some View {
        HStack(spacing: 12) {
            ProgressView()
            VStack(alignment: .leading, spacing: 4) {
                Text(model.processingMeetingID == meeting.id
                    ? (model.processingMessage ?? "正在处理…")
                    : "等待处理")
                    .font(.headline)
                Text("录音已保存在本机，处理完成后会显示转写和总结。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if model.processingMeetingID == meeting.id {
                Button("停止处理") {
                    model.cancelProcessing(meeting)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
    }

    private var summarySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("会议摘要", systemImage: "sparkles")
                    .font(.headline)
                Spacer()
                Button(copiedSection == "summary" ? "已复制" : "复制") {
                    copyToPasteboard(meeting.summary)
                    copiedSection = "summary"
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
            Text(meeting.summary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        .background(.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }

    private var decisionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("关键决定", systemImage: "checkmark.seal")
                    .font(.headline)
                Spacer()
                Button(copiedSection == "decisions" ? "已复制" : "复制") {
                    copyToPasteboard(meeting.decisions.joined(separator: "\n"))
                    copiedSection = "decisions"
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
            ForEach(Array(meeting.decisions.enumerated()), id: \.offset) { _, decision in
                Label(decision, systemImage: "checkmark")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
        .background(.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }

    private var transcriptSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("完整转写", systemImage: "text.quote")
                    .font(.headline)
                Spacer()
                if !meeting.transcript.isEmpty {
                    Text("\(meeting.transcript.count) 段 · \(meeting.speakers.count) 位发言人")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button(copiedSection == "transcript" ? "已复制" : "复制全部") {
                        copyToPasteboard(meeting.formattedTranscript())
                        copiedSection = "transcript"
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
            }

            if meeting.transcript.isEmpty {
                Text(meeting.status == .failed
                    ? "处理失败，请重试。"
                    : "处理完成后会显示按发言人整理的转写内容。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 16)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(meeting.transcript) { segment in
                        TranscriptSegmentRow(
                            segment: segment,
                            speakerName: speakerBinding(for: segment.speaker)
                        )
                        Divider()
                    }
                }
            }
        }
    }

    private func speakerBinding(for speaker: String) -> Binding<String> {
        Binding(
            get: { speakerNames[speaker] ?? "" },
            set: { speakerNames[speaker] = $0 }
        )
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func saveChanges() {
        var updatedMeeting = meeting
        updatedMeeting.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        updatedMeeting.speakerNames = speakerNames
        model.saveMeeting(updatedMeeting)
    }
}

private struct TranscriptSegmentRow: View {
    let segment: TranscriptSegment
    @Binding var speakerName: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(formatDuration(segment.start))
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .leading)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    SpeakerBadge(speaker: segment.speaker)
                    TextField("发言人名称", text: $speakerName)
                        .font(.subheadline.weight(.semibold))
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 180)
                }
                Text(segment.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(12)
        .background(color.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
        .overlay(alignment: .leading) {
            Capsule()
                .fill(color)
                .frame(width: 4)
                .padding(.vertical, 8)
        }
        .padding(.vertical, 4)
    }

    private var color: Color {
        SpeakerPalette.color(for: segment.speaker)
    }
}

private struct SpeakerBadge: View {
    let speaker: String

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(speaker)
                .font(.caption.weight(.semibold))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(color.opacity(0.14), in: Capsule())
        .foregroundStyle(color)
            .accessibilityLabel("说话人 \(speaker)")
    }

    private var color: Color {
        SpeakerPalette.color(for: speaker)
    }
}

private enum SpeakerPalette {
    static func color(for speaker: String) -> Color {
        let colors: [Color] = [.blue, .purple, .orange, .teal, .pink, .indigo]
        let hash = speaker.utf8.reduce(into: 0) { result, value in
            result = (result &* 31) &+ Int(value)
        }
        return colors[abs(hash) % colors.count]
    }
}

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var apiKey = ""
    @State private var didSave = false

    var body: some View {
        Form {
            Section("云端处理") {
                Text("AbleMeeting 使用 Xiaomi MiMo 完成中英混合转写和会议总结。API Key 保存在应用专用的本地凭据文件中（仅当前用户可读），不会写入会议文件或项目目录。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                SecureField("MiMo API Key", text: $apiKey)
                    .textFieldStyle(.roundedBorder)

                HStack {
                    Button("保存 API Key") {
                        model.saveAPIKey(apiKey)
                        if model.hasAPIKey {
                            didSave = true
                            apiKey = ""
                        }
                    }
                    .buttonStyle(.borderedProminent)

                    if model.hasAPIKey {
                        Label("已配置", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }

                    Spacer()

                    Button("删除 Key", role: .destructive) {
                        model.removeAPIKey()
                        apiKey = ""
                    }
                    .disabled(!model.hasAPIKey)
                }

                Button {
                    Task {
                        _ = await model.validateAPIKey(
                            apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? nil
                                : apiKey
                        )
                    }
                } label: {
                    if model.isValidatingAPIKey {
                        ProgressView()
                            .controlSize(.small)
                        Text("正在验证…")
                    } else {
                        Label("测试连接", systemImage: "network")
                    }
                }
                .disabled(model.isValidatingAPIKey)

                if let message = model.apiKeyValidationMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(message.contains("成功") ? .green : .red)
                }

                Link(
                    "在 MiMo 控制台管理 API Key",
                    destination: URL(string: "https://mimo.mi.com")!
                )
                .font(.caption)
            }

            Section("本地说话人识别") {
                Toggle("自动区分不同发言人", isOn: $model.speakerDiarizationEnabled)

                Text("使用本机 CAM++ 声纹模型为每个语音段分配 Speaker 1、Speaker 2 等标签。声纹向量不会上传；MiMo 只负责对应语音段的文字识别。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if model.speakerDiarizationModelReady {
                    Label("CAM++ 模型已准备", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    Label("首次处理会议时会下载约 28 MB 模型", systemImage: "arrow.down.circle")
                        .foregroundStyle(.secondary)
                }

                if let message = model.speakerDiarizationMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Section("录音与隐私") {
                Label("仅采集本机麦克风，不采集电脑系统声音。", systemImage: "mic")
                Label("音频、转写和总结默认保存在本机。", systemImage: "internaldrive")
                Label("会议结束后才上传音频进行处理，不做实时转写。", systemImage: "lock.shield")
            }

            Section("处理流程") {
                Label("录音结束后自动分段上传，适配长会议。", systemImage: "square.stack.3d.up")
                Label("转写完成后再生成摘要和关键决定。", systemImage: "sparkles")
                Label("网络失败或应用中断后，可以从会议详情重试。", systemImage: "arrow.clockwise")
            }

            if didSave {
                Section {
                    Label("API Key 已安全保存。", systemImage: "checkmark.circle")
                        .foregroundStyle(.green)
                }
            }

            if let errorMessage = model.errorMessage {
                Section {
                    ErrorBanner(message: errorMessage) {
                        model.errorMessage = nil
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 560, height: 570)
        .padding()
        .onAppear {
            model.refreshSpeakerModelStatus()
        }
    }
}

private struct StatusBadge: View {
    let status: MeetingStatus

    var body: some View {
        Text(status.title)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(color.opacity(0.14), in: Capsule())
            .foregroundStyle(color)
    }

    private var color: Color {
        switch status {
        case .recorded:
            return .secondary
        case .processing:
            return .orange
        case .ready:
            return .green
        case .failed:
            return .red
        }
    }
}

struct RecordingIndicator: View {
    let size: CGFloat

    var body: some View {
        TimelineView(.animation) { context in
            let phase = context.date.timeIntervalSinceReferenceDate * 4
            let pulse = (sin(phase) + 1) / 2

            ZStack {
                Circle()
                    .fill(.red.opacity(0.14 + 0.18 * pulse))
                    .frame(width: size * 2.8, height: size * 2.8)
                    .scaleEffect(CGFloat(0.82 + 0.18 * pulse))
                Circle()
                    .fill(.red)
                    .frame(width: size, height: size)
            }
            .frame(width: size * 2.8, height: size * 2.8)
        }
        .accessibilityLabel("正在录音")
    }
}

private struct AudioLevelMeter: View {
    let level: Float
    let barCount: Int

    private var activeBars: Int {
        guard level.isFinite, level > 0.01 else {
            return 0
        }
        return min(barCount, max(1, Int(ceil(Double(level) * Double(barCount)))))
    }

    var body: some View {
        HStack(alignment: .center, spacing: 3) {
            ForEach(0..<barCount, id: \.self) { index in
                Capsule()
                    .fill(index < activeBars ? .red : .secondary.opacity(0.18))
                    .frame(width: 3, height: CGFloat(7 + ((index * 7) % 15)))
            }
        }
        .frame(height: 24)
        .animation(.easeOut(duration: 0.15), value: activeBars)
        .accessibilityLabel("麦克风音量")
    }
}

private struct RecordingStatusBar: View {
    let duration: TimeInterval
    let audioLevel: Float
    let stop: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            RecordingIndicator(size: 10)

            VStack(alignment: .leading, spacing: 3) {
                Text("正在录音")
                    .font(.headline)
                Text("麦克风正在工作，录音结束后会自动保存")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 16)

            AudioLevelMeter(level: audioLevel, barCount: 18)
                .frame(width: 92)

            Text(formatDuration(duration))
                .font(.system(.body, design: .monospaced).weight(.semibold))
                .foregroundStyle(.red)
                .frame(minWidth: 58, alignment: .trailing)

            Button("停止录音", role: .destructive, action: stop)
                .buttonStyle(.borderedProminent)
                .tint(.red)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .stroke(.red.opacity(0.28), lineWidth: 1)
        }
        .shadow(color: .red.opacity(0.1), radius: 8, y: 3)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("正在录音，已录制 \(formatDuration(duration))")
    }
}

private struct ErrorBanner: View {
    let message: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
        }
        .padding(10)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }
}

func formatDuration(_ duration: TimeInterval) -> String {
    let totalSeconds = max(Int(duration), 0)
    let hours = totalSeconds / 3_600
    let minutes = (totalSeconds % 3_600) / 60
    let seconds = totalSeconds % 60
    if hours > 0 {
        return String(format: "%02d:%02d:%02d", hours, minutes, seconds)
    }
    return String(format: "%02d:%02d", minutes, seconds)
}
