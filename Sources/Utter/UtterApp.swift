import SwiftUI
import UtterCore

struct UtterApp: App {
    @StateObject private var controller = DictationController()

    var body: some Scene {
        MenuBarExtra {
            MenuContent(
                controller: controller,
                settings: controller.settings,
                permissions: controller.permissions,
                launchAtLogin: controller.launchAtLogin)
        } label: {
            Image(systemName: controller.menuBarSymbol)
        }

        Window("Utter Settings", id: "settings") {
            SettingsView(controller: controller)
        }
        .windowResizability(.contentSize)
    }
}

private struct MenuContent: View {
    @ObservedObject var controller: DictationController
    @ObservedObject var settings: Settings
    @ObservedObject var permissions: Permissions
    @ObservedObject var launchAtLogin: LaunchAtLogin
    @Environment(\.openWindow) private var openWindow

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    var body: some View {
        Text(controller.statusText)

        if case .failed = controller.phase {
            Button("Try Again") { controller.retry() }
        }
        if !permissions.accessibility {
            Button("Grant Accessibility (to type into apps)…") { permissions.openAccessibilitySettings() }
            Button("Already Granted? Relaunch Utter") { permissions.relaunch() }
        }
        if permissions.microphone != .authorized {
            Button("Grant Microphone Access…") { permissions.openMicrophoneSettings() }
        }

        Divider()

        Picker("Language", selection: $settings.localeID) {
            ForEach(controller.languages) { language in
                Text(language.name).tag(language.id)
            }
        }
        .disabled(controller.isBusy)

        Picker("Speech Engine", selection: $settings.speechEngine) {
            Text("Whisper large-v3-turbo (on-device)").tag(SpeechEngineChoice.whisper)
            Text("Apple").tag(SpeechEngineChoice.apple)
        }
        .disabled(controller.isBusy)
        Text(controller.speechEngineStatus)

        Picker("Hold to Talk", selection: $settings.triggerKey) {
            ForEach(TriggerKey.allCases) { key in
                Text(key.label).tag(key)
            }
        }

        Toggle("Tidy Up Text (On-Device)", isOn: $settings.cleanupEnabled)
        Toggle("Restore Clipboard After Inserting", isOn: $settings.restoreClipboard)
        Toggle("Add Space After Text", isOn: $settings.addTrailingSpace)

        Button("Vocabulary & Cleanup Settings…") {
            openWindow(id: "settings")
            NSApp.activate()
        }
        .keyboardShortcut(",")

        Divider()

        if launchAtLogin.isInstalled {
            Toggle(
                "Launch at Login",
                isOn: Binding(get: { launchAtLogin.isEnabled }, set: { launchAtLogin.setEnabled($0) }))
            if launchAtLogin.needsApproval {
                Button("Approve in Login Items…") { launchAtLogin.openLoginItemsSettings() }
            }
        } else {
            Text("Launch at Login: install to Applications first")
        }

        Divider()

        Text("Tap the key for hands-free · Esc cancels")
        Text("Speech stays on this Mac and is never saved")

        Divider()

        Button("Quit Utter \(version)") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
