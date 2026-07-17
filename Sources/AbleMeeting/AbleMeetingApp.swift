import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
}

@main
struct AbleMeetingApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            MenuBarView()
                .environmentObject(model)
        } label: {
            MenuBarLabel(
                isRecording: model.isRecording,
                recordingDuration: model.recordingDuration
            )
        }
        .menuBarExtraStyle(.window)

        WindowGroup("会议", id: "main") {
            MainWindowView()
                .environmentObject(model)
        }

        Window("设置", id: "settings") {
            SettingsView()
                .environmentObject(model)
        }
    }
}

private struct MenuBarLabel: View {
    @Environment(\.openWindow) private var openWindow
    @State private var didRequestMainWindow = false

    let isRecording: Bool
    let recordingDuration: TimeInterval

    var body: some View {
        HStack(spacing: 4) {
            if isRecording {
                RecordingIndicator(size: 6)
                Text(formatDuration(recordingDuration))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.red)
            } else {
                Image(systemName: "waveform")
                    .foregroundStyle(.primary)
            }
        }
            .onAppear {
                guard !didRequestMainWindow else {
                    return
                }
                didRequestMainWindow = true
                Task { @MainActor in
                    openWindow(id: "main")
                }
            }
    }
}
