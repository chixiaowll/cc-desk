import AppKit
import CCDeskCore

/// 终端里的右键菜单：在这个终端所在的目录里新建终端 / agent 会话（开在右侧分屏里），或者分屏选一个已有的会话——不用把鼠标移到侧栏或工具栏。
extension AppModel {
    func terminalContextMenu(_ tid: UUID) -> NSMenu? {
        guard let terminal = pool.terminal(tid) else { return nil }
        let cwd = row(forTerminal: tid)?.session.cwd ?? terminal.cwd
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(ClosureMenuItem(L("newTerminal.title")) { [weak self] in self?.newSessionBeside(tid, cwd: cwd, kind: .other) })
        menu.addItem(.separator())
        for kind in AgentKind.launchable {
            let availability = availability(of: kind)
            let title = availability.hint.map { L("agentMenu.unavailable", kind.displayName, $0) } ?? L("newSession.title", kind.displayName)
            let item = ClosureMenuItem(title) { [weak self] in self?.newSessionBeside(tid, cwd: cwd, kind: kind) }
            item.isEnabled = availability.isEnabled
            menu.addItem(item)
        }
        // 分屏只在主窗口的窗格里有（拆出去的独立窗口没有）。
        if panes.layout.contains(tid) {
            menu.addItem(.separator())
            for (title, edge) in [(L("menu.splitRight"), PaneEdge.right), (L("menu.splitDown"), PaneEdge.bottom)] {
                let item = ClosureMenuItem(title) { [weak self] in
                    self?.focusPane(tid)
                    self?.requestSplit(edge)
                }
                item.isEnabled = panes.canSplit(tid, edge: edge)
                menu.addItem(item)
            }
        }
        return menu
    }

    /// 新建的终端 / 会话放在这个终端右侧的分屏里，原来的不动；右边分不下了（窗格已满，或这是拆出去的独立窗口）就照平常那样打开。
    private func newSessionBeside(_ tid: UUID, cwd: String, kind: AgentKind) {
        guard panes.layout.contains(tid), panes.canSplit(tid, edge: .right) else {
            _ = newSession(cwd: cwd, kind: kind)
            return
        }
        guard let created = newSession(cwd: cwd, kind: kind, select: false) else { return }
        openInSplit(created, edge: .right, beside: tid)
        focusSelectedTerminal()
    }
}

/// 点了就执行一段代码的菜单项。
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func run() { handler() }
}
