import Foundation

/// 主人在 CC Desk 里直接和某个机器人开新对话（交互式）：工作目录是它的家目录，带上它的身份（规则 + SOUL.md）、
/// 权限和代码目录，环境里标明是它（ccdesk item 等命令按它的身份记）。要批准的操作照常弹出来等你点。
public enum BotChat {
    static let note = """


        # 这次是主人在 CC Desk 里直接和你聊（交互式）
        - 开始前先读家目录的 MEMORY.md（这次没有附在消息里）。
        - 主人当面交代的事不用再请示；红线照旧（推 master、上线、线上写操作先问）。
        - 聊完把以后用得上的写进记忆（MEMORY.md / memory/），查实的结论写进知识库。
        """

    /// 写好系统提示和权限文件（家目录 tmp/），返回终端里跑的命令。
    public static func command(home: BotHome, launch: String) throws -> String {
        let tmp = home.directory.appendingPathComponent("tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let promptFile = tmp.appendingPathComponent("chat-system.md")
        try (BotPreamble.systemPrompt(bot: home) + note).write(to: promptFile, atomically: true, encoding: .utf8)
        var parts = ["CC_DESK_BOT=" + ShellQuote.quote(home.name), "CC_DESK_BOT_HOME=" + ShellQuote.quote(home.directory.path),
                     launch, "--append-system-prompt", "\"$(cat \(ShellQuote.quote(promptFile.path)))\""]
        if let json = home.config.permissionSettingsJSON(mode: .auto) {
            let settingsFile = tmp.appendingPathComponent("chat-settings.json")
            try json.write(to: settingsFile, atomically: true, encoding: .utf8)
            parts += ["--settings", ShellQuote.quote(settingsFile.path)]
        }
        if let model = home.config.model { parts += ["--model", ShellQuote.quote(model)] }
        for dir in home.config.dirs { parts += ["--add-dir", ShellQuote.quote((dir as NSString).expandingTildeInPath)] }
        return parts.joined(separator: " ")
    }
}
