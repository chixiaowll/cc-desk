import SwiftUI
import AppKit
import CCDeskCore

/// 设置 › 通知：系统通知权限、按事件开关、测试通知与角标，以及推送到手机。
struct SettingsNotificationsTab: View {
    let model: AppModel
    @AppStorage(NotificationPreferences.waitingKey) private var notifyWaiting = true
    @AppStorage(NotificationPreferences.finishedKey) private var notifyFinished = true
    @State private var authorization: Notifier.Authorization?

    var body: some View {
        SettingsForm {
            Section(L("settings.notify.system")) {
                LabeledContent(L("settings.notify.permission")) {
                    HStack(spacing: 8) {
                        permissionStatus
                        Button(L("action.openSystemSettings")) {
                            if let url = Notifier.systemSettingsURL { NSWorkspace.shared.open(url) }
                        }
                    }
                }
                Toggle(L("settings.notify.onWaiting"), isOn: $notifyWaiting)
                Toggle(L("settings.notify.onFinished"), isOn: $notifyFinished)
                HStack {
                    Button(L("settings.notify.test")) { model.testNotificationAndBadge() }
                    Spacer()
                }
                SettingsNote(text: L("settings.notify.note"))
            }
            SettingsPushSection(push: model.push)
            SlackListenSection(slack: model.slack)
        }
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }

    @ViewBuilder private var permissionStatus: some View {
        switch authorization {
        case .allowed?: SettingsStatus(text: L("settings.notify.allowed"), tone: .success)
        case .denied?: SettingsStatus(text: L("settings.notify.denied"), tone: .warning)
        case .notDetermined?: SettingsStatus(text: L("settings.notify.notDetermined"), tone: .secondary)
        case .unavailable?: SettingsStatus(text: L("settings.notify.unavailable"), tone: .secondary)
        case nil: ProgressView().controlSize(.small)
        }
    }

    private func refresh() {
        model.notifier.authorization { authorization = $0 }
    }
}

/// 设置 › 通知 › Slack 实时消息（可选，需要本机装了 slackeye）。
struct SlackListenSection: View {
    @ObservedObject var slack: SlackListener
    @AppStorage(InboxTodo.autoKey) private var autoTodo = false
    @AppStorage(SlackListen.confirmKey) private var confirmInSlack = false
    @AppStorage(SlackListen.commandKey) private var commandsInSlack = true
    @AppStorage(InboxModel.autoModeKey) private var assistantAuto = InboxModel.AutoMode.off.rawValue

    var body: some View {
        Section(L("settings.slack.title")) {
            Toggle(L("settings.slack.enable"), isOn: Binding(get: { slack.enabled }, set: { slack.enabled = $0 }))
            LabeledContent(L("settings.slack.status")) { Text(status) }
            SettingsNote(text: L("settings.slack.note"))
            Toggle(L("settings.slack.confirm"), isOn: $confirmInSlack)
            SettingsNote(text: L("settings.slack.confirm.note"))
            Toggle(L("settings.slack.command"), isOn: $commandsInSlack)
            SettingsNote(text: L("settings.slack.command.note"))
            Picker(L("settings.inbox.autoMode"), selection: $assistantAuto) {
                Text(L("settings.inbox.autoMode.off")).tag(InboxModel.AutoMode.off.rawValue)
                Text(L("settings.inbox.autoMode.draft")).tag(InboxModel.AutoMode.draft.rawValue)
                Text(L("settings.inbox.autoMode.auto")).tag(InboxModel.AutoMode.auto.rawValue)
            }
            .pickerStyle(.segmented)
            SettingsNote(text: L("settings.inbox.autoMode.note"))
            Toggle(L("settings.slack.todo"), isOn: $autoTodo)
            SettingsNote(text: L("settings.slack.todo.note"))
        }
    }

    private var status: String {
        switch slack.state {
        case .off: return L("settings.slack.state.off")
        case .notInstalled: return L("settings.slack.state.notInstalled")
        case .connecting: return L("settings.slack.state.connecting")
        case .online(let workspace): return workspace.map { L("settings.slack.state.onlineIn", $0) } ?? L("settings.slack.state.online")
        case .failed(let reason): return L("settings.slack.state.failed", reason)
        }
    }
}
