import SwiftUI
import AppKit
import CCDeskCore

/// 团队窗口（设计 §7，第一期）：左边项目群列表；右边选中的群：名字、模板、状态、打开群目录、成员（负责人、谁在干活）、
/// 群聊、输入框（@ 谁就叫醒谁，没 @ 交给负责人）。新建群在左上角。
struct TeamView: View {
    @ObservedObject var team: TeamModel
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var themes = ThemeStore.shared
    @State private var creating = false
    @State private var draft = ""

    var body: some View {
        let theme = themes.theme(for: colorScheme)
        HStack(spacing: 0) {
            groupList(theme)
                .frame(width: 260)
                .background(theme.side)
            theme.line.frame(width: 1)
            detail(theme)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(theme.main)
        }
        .sheet(isPresented: $creating) { NewGroupSheet(team: team) }
    }

    private func groupList(_ theme: Theme) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(L("team.new")) { creating = true }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(team.groups) { group in
                        let busy = team.running.keys.filter { $0.hasPrefix(group.id + "/") }.count
                        VStack(alignment: .leading, spacing: 2) {
                            Text(group.name).uiFont(size: 12.5, weight: .semibold).foregroundStyle(theme.fg1).lineLimit(1)
                            Text([Self.statusLabel(group.status), group.template,
                                  busy > 0 ? L("team.group.busy", busy) : RelativeTime.short(from: group.updatedAt, now: Date())]
                                    .joined(separator: " · "))
                                .uiFont(size: 11).foregroundStyle(theme.fg3).lineLimit(1)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 7).fill(team.selection == group.id ? theme.sel : Color.clear))
                        .contentShape(Rectangle())
                        .onTapGesture { team.selection = group.id }
                    }
                    if team.groups.isEmpty {
                        Text(L("team.empty")).uiFont(size: 12).foregroundStyle(theme.fg3).padding(.vertical, 20)
                    }
                }
            }
        }
        .padding(12)
    }

    @ViewBuilder
    private func detail(_ theme: Theme) -> some View {
        if let group = team.groups.first(where: { $0.id == team.selection }) {
            VStack(alignment: .leading, spacing: 0) {
                header(group, theme).padding(16)
                theme.line.frame(height: 1)
                messageList(theme)
                theme.line.frame(height: 1)
                HStack(alignment: .bottom, spacing: 8) {
                    TextField(L("team.input.placeholder"), text: $draft, axis: .vertical)
                        .lineLimit(1...4)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(send)
                    Button(L("team.send"), action: send)
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(12)
            }
        } else {
            Text(L("team.placeholder")).uiFont(size: 13).foregroundStyle(theme.fg3)
        }
    }

    private func header(_ group: TeamGroup, _ theme: Theme) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(group.name).uiFont(size: 16, weight: .semibold).foregroundStyle(theme.fg1)
                Text([group.template, Self.statusLabel(group.status)].joined(separator: " · "))
                    .uiFont(size: 11.5).foregroundStyle(theme.fg3)
                Spacer()
                Button(L("team.openFolder")) { team.openFolder(group) }
            }
            HStack(spacing: 12) {
                ForEach(team.members.filter { $0.name != TeamAuthor.you }, id: \.name) { member in
                    memberChip(member, group, theme)
                }
            }
            if let summary = group.summary, !summary.isEmpty {
                Text(summary).uiFont(size: 12).foregroundStyle(theme.fg2).textSelection(.enabled)
            }
        }
    }

    /// 一位成员：在干活显示用时（不能点）；否则点开单聊（在主窗口的终端里接着他的会话），正在单聊的标出来。
    private func memberChip(_ member: TeamMember, _ group: TeamGroup, _ theme: Theme) -> some View {
        let owner = member.name == group.owner ? L("team.member.owner") : ""
        let since = team.isRunning(member.name, in: group.id)
        let chatting = team.isChatting(member.sessionID)
        var label = team.title(of: member.name) + owner
        if let since { label += " · " + L("team.member.running", RelativeTime.short(from: since, now: Date())) }
        if chatting { label += " · " + L("team.member.chatting") }
        return Button { team.openChat(member.name, in: group.id) } label: {
            Label(label, systemImage: since != nil ? "circle.fill" : "bubble.left")
                .uiFont(size: 11.5)
                .foregroundStyle(since != nil || chatting ? theme.fg1 : theme.fg3)
        }
        .buttonStyle(.plain)
        .disabled(since != nil)
        .help(since != nil ? L("team.member.busy.help") : L("team.member.chat.help"))
    }

    private func messageList(_ theme: Theme) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(team.messages) { message in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(team.title(of: message.author) + " · "
                                 + message.at.formatted(date: .omitted, time: .shortened))
                                .uiFont(size: 11, weight: .semibold)
                                .foregroundStyle(message.author == TeamAuthor.system ? Color.orange : theme.fg2)
                            Text(message.text)
                                .uiFont(size: 12.5).foregroundStyle(theme.fg1).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            if !message.files.isEmpty {
                                Text(L("team.files", message.files.joined(separator: "、")))
                                    .uiFont(size: 11).foregroundStyle(theme.fg3).textSelection(.enabled)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 8)
                            .fill(message.author == TeamAuthor.you ? theme.sel : theme.side))
                        .id(message.id)
                    }
                }
                .padding(16)
            }
            .onChange(of: team.messages.last?.id) { _, last in
                if let last { withAnimation { proxy.scrollTo(last, anchor: .bottom) } }
            }
        }
    }

    private func send() {
        team.post(draft)
        draft = ""
    }

    static func statusLabel(_ status: TeamGroup.Status) -> String {
        switch status {
        case .active: return L("team.status.active")
        case .paused: return L("team.status.paused")
        case .done: return L("team.status.done")
        }
    }
}

/// 新建群：群名、模板、负责人（默认组长）、需求（作为第一条消息 @负责人）。
private struct NewGroupSheet: View {
    @ObservedObject var team: TeamModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var template = "临时问答"
    @State private var owner = TeamRoster.leadName
    @State private var requirement = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("team.new.title")).font(.headline)
            TextField(L("team.new.name"), text: $name)
            Picker(L("team.new.template"), selection: $template) {
                ForEach(team.templates, id: \.name) { Text($0.name).tag($0.name) }
            }
            Picker(L("team.new.owner"), selection: $owner) {
                ForEach(team.roster.filter { $0.name != TeamRoster.reviewerName }, id: \.name) { expert in
                    Text(expert.title).tag(expert.name)
                }
            }
            Text(L("team.new.requirement")).font(.subheadline)
            TextEditor(text: $requirement).frame(minHeight: 120)
            HStack {
                Spacer()
                Button(L("action.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("team.new.create")) {
                    if let chosen = team.templates.first(where: { $0.name == template }) {
                        let expert = team.roster.first { $0.name == owner } ?? TeamService.defaultOwner
                        team.createGroup(name: name, template: chosen, owner: expert, requirement: requirement)
                    }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty
                          || requirement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}

/// 侧栏工具栏的团队按钮：有成员在跑时显示个数。
struct TeamToolbarButton: View {
    @ObservedObject var team: TeamModel

    var body: some View {
        Button { team.showWindow() } label: {
            Image(systemName: "person.3")
                .overlay(alignment: .topTrailing) {
                    if !team.running.isEmpty {
                        Text("\(min(team.running.count, 99))")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .background(Capsule().fill(Color.accentColor))
                            .offset(x: 8, y: -6)
                    }
                }
        }
        .help(L("team.toolbar.help"))
    }
}
