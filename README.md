# CC Desk

**A macOS desk for your coding agents.** CC Desk lists every Claude Code, Codex, pi and OpenCode session on your Mac — grouped by project, with live status — and hosts them in embedded terminals that keep running even when the app quits. It notifies you when an agent needs approval or finishes, lets you approve from the notification (or your phone), and comes with a local voice assistant.

> 一个管理本机 coding agent 会话的 macOS 应用：左侧按项目列出所有 Claude Code / Codex / pi / OpenCode 会话和实时状态，右侧内嵌终端；会话由 tmux 托管，App 退出、重启也不中断。需要批准或任务完成时提醒你，可以直接在通知里批准，还带一个本地语音助手。

![CC Desk 主界面：左侧按项目分组的会话和状态，中间是内嵌终端，右侧是「改动的文件」面板](docs/images/main-window.png)

---

## 功能

**会话管理**
- 自动发现本机所有 Claude Code、Codex、pi、OpenCode 会话（包括在 Terminal、VS Code 里启动的），按项目目录分组；git worktree 单独成组并显示分支。
- 状态一目了然：处理中 / 等你批准 / 已完成未读 / 空闲 / 已结束；Claude 这一轮结束但后台 shell 还在跑时显示「空闲 · 后台任务」。状态来自 agent 的 hook、会话记录和屏幕规则三路合并。
- 内嵌终端（SwiftTerm）托管在独立的 tmux 服务器里：**退出、重启、更新甚至崩溃都不会中断 agent**，重开后直接接回。
- 外部终端里的会话可以一键（或用语音）接管到 CC Desk。
- 显示每个会话当前用的模型：标题栏、窗格标题、侧栏第二行（「空闲 · Claude · Fable 5.1」，可在设置 › 通用关掉）和菜单栏菜单；悬停看完整模型 id 与推理强度。取自会话记录尾部，还没有回复的新会话不显示。
- 侧栏固定顺序，可拖拽或右键调整；重启后选回上次的会话。
- 历史会话搜索与恢复（⇧⌘H）。
- 分屏：详情区最多同时显示 4 个会话（⌘D 向右、⇧⌘D 向下，或把侧栏会话拖到窗格的四边 / 中间），分隔线可拖动，按住窗格标题条拖到另一个窗格的四边 / 中间可挪动 / 互换，双击标题条或 ⇧⌘↩ 放大单个窗格；关闭分屏不结束会话，布局重启后恢复。
- 独立窗口：右键会话或窗格标题条「在新窗口中打开」，或把窗格标题条拖出窗格区域松手，会话移到自己的窗口里（拖出时窗口出现在松手处）（侧栏显示小窗口图标，点它把窗口拿到最前）；关闭窗口（或 ⌘W）放回主窗口，不结束会话；重启后窗口与位置一并恢复。

**提醒**
- 系统通知 + Dock 角标 + 菜单栏图标计数。
- **通知里直接「批准 / 拒绝」**：按下时会再核对会话仍在等同一个请求，避免批错。
- 推送到手机：Bark、ntfy 或自定义 Webhook（只在你离开电脑时推送，有频率限制）。

**看 agent 的产出**
- 「改动的文件」面板（⇧⌘F）：列出当前会话里 agent 新建或修改过的文件，文档类排在前面；另有「提到 / 生成的文件」：agent 在回复里提到的文件，以及选中会话期间脚本 / 命令在项目目录里生成的文件（图片、视频、文档在前）。空格快速查看，双击用默认 App 打开。
- 终端里 ⌘ 点文件路径直接快速查看。
- 技能库（⇧⌘K）：只读汇总本机 Claude Code（个人、claude.ai 同步、已安装插件、项目）、Codex、pi 的技能和 CC Desk 专业 agent，按来源分组，标出已停用的插件和能用它的 agent；可搜索、按 agent 过滤或只看当前会话能用的，查看 SKILL.md 内容、快速查看或用编辑器打开。
- MCP 一览（技能库窗口的「MCP」页）：只读汇总 Claude Code（全局、项目、本地、插件）、Codex、OpenCode 配置的 MCP，密钥打码；「检查连接」会列出 claude.ai 连接器并显示每个 MCP 能否连上。

**语音**
- 按住右 ⌥ 说话：本地 Whisper（WhisperKit / CoreML）识别，只填入不发送。
- 对话模式（⌥⌘V，或全局 ⌃⌥V）：唤醒词唤起，说「发送」「取消」「批准」即可。
- 语音助手：用工具操作 CC Desk——切换、新建、恢复、关闭会话，往任意会话里打字，读屏回答「它卡在哪了」，把复杂问题交给更强的模型只读分析，或派一个新会话去干活。有副作用的操作会先口头确认。
- 通用助手：与 CC Desk、写代码无关的话（天气新闻、生活常识、心情、闲聊）交给一个更有温度、有长期记忆的通用助手（Claude Code 时是 Sonnet，可上网搜索），回答直接朗读，长的只念开头、说「继续说」接着念、说「算了」取消；名字、性格、怎么称呼你都可以在设置 › 语音 › 通用助手里改。
- 助手的「大脑」可选（设置 › 语音 › 助手模型）：本机 Claude Code（常驻 haiku 会话，顾问用 Sonnet / Opus），或任意 OpenAI 兼容接口——OpenRouter、DeepSeek、通义千问、Kimi，以及本机的 Ollama / LM Studio；都没有时只用本地规则（发送 / 取消 / 转述等照常可用）。
- 可选本地自然语音（Qwen3-TTS，经 mlx-audio），不可用时自动退回系统声音。

**其他**
- 14 套配色主题（Catppuccin、Rosé Pine、Everforest、Tokyo Night、Solarized、Gruvbox、Nord 等），浅色 / 深色各选一套；Claude Code 设为 `/theme` → Auto 后会跟着切换。
- Claude 订阅用量显示（5 小时 / 7 天），会话完成时自动刷新。
- 菜单栏图标、登录时启动、全局快捷键（⌃⌥C 呼出窗口）。
- 界面文字四档大小（设置 › 通用「界面文字」：小 / 标准 / 大 / 特大）；终端字号用 ⌘= / ⌘- 随时调整。
- 中文 / English 界面。

## 截图

| 14 套配色主题 | 语音与对话模式设置 |
|---|---|
| ![设置 › 通用：浅色 / 深色主题选择](docs/images/settings-themes.png) | ![设置 › 语音：按住说话、对话模式、唤醒词、朗读声音](docs/images/settings-voice.png) |

## 系统要求

- macOS 14 或更高，Apple 芯片或 Intel。
- 至少装了一个 agent：[Claude Code](https://docs.anthropic.com/en/docs/claude-code)、[Codex CLI](https://github.com/openai/codex)、[pi](https://github.com/earendil-works/pi) 或 [OpenCode](https://opencode.ai)。
- 语音助手可以用 Claude Code（你自己的 Claude 订阅），也可以用任意支持函数调用的 OpenAI 兼容接口（自己的 API 密钥，或本机 Ollama / LM Studio）；都没有时只有本地语音指令。

## 安装

### 从源码构建

需要 Xcode 16 / Swift 6.0 工具链。

```bash
git clone https://github.com/chixiaowll/cc-desk.git
cd cc-desk
./scripts/bundle.sh          # 生成 build/CCDesk.app
open build/CCDesk.app
```

本地构建使用 Homebrew 的 tmux（`brew install tmux`）；没有 tmux 时会退回普通终端，只是重启 App 会中断会话。

### 打包 DMG

```bash
./scripts/dmg.sh             # 生成 build/CCDesk-<version>.dmg（通用二进制，内置静态链接的 tmux）
```

DMG 未经苹果公证，首次打开会被系统拦下：

- macOS 14：在「应用程序」里**右键 → 打开**，再点「打开」。
- macOS 15 及以上：先双击打开一次（会提示无法打开），再到「系统设置 › 隐私与安全性」底部点「仍要打开」。
- 或者在终端执行：`xattr -dr com.apple.quarantine /Applications/CCDesk.app`

### 语音功能的额外条件

语音模型不随 DMG 安装，第一次用到时才下载到 `~/Library/Application Support/CC Desk/`：

| 功能 | 大小 | 条件 |
|---|---|---|
| 本地语音识别（Whisper large-v3 turbo） | 约 630 MB | Apple 芯片最佳；Intel Mac 可用但可能很慢 |
| 自然朗读声音（Qwen3-TTS） | 约 2.5 GB（含 Python 依赖） | 只支持 Apple 芯片；需要先装 [uv](https://docs.astral.sh/uv/)（`brew install uv`） |

- 模型从 Hugging Face 下载。国内网络连不上时，「设置 › 语音 › 模型下载源」默认的「自动」会改用镜像 hf-mirror.com（自然语音的 Python 依赖也改用国内源），也可以手动指定。
- 「设置 › 语音 › 检查环境」可以一键检查芯片、uv 与两个下载源能否连上；条件不满足时，下载或安装前会直接提醒原因。
- 不下载模型也能用其他所有功能，朗读会使用系统自带的声音。

## 使用

| 操作 | 快捷键 |
|---|---|
| 新建会话 | ⌘N |
| 新建终端（当前会话的目录，不启动 agent） | ⌘T |
| 切换会话（按侧栏从上到下的顺序；按住 ⌘ 显示编号） | ⌘1 … ⌘9 |
| 快速切换会话（搜索名字 / 项目 / agent / 模型） | ⌘P |
| 下一个 / 上一个会话 | ⌘] / ⌘[ |
| 关闭会话 | ⌘W |
| 向右 / 向下分屏 | ⌘D / ⇧⌘D |
| 关闭分屏（会话继续运行） | ⌥⌘W |
| 放大 / 还原窗格 | ⇧⌘↩ |
| 在窗格间移动焦点 | ⌥⌘← / → / ↑ / ↓ |
| 历史会话 | ⇧⌘H |
| 改动的文件 | ⇧⌘F |
| 技能库 | ⇧⌘K |
| 助手结果 | ⇧⌘R |
| 对话模式 | ⌥⌘V（全局 ⌃⌥V） |
| 呼出 / 隐藏 CC Desk | ⌃⌥C（全局） |
| 放大 / 缩小终端文字（所有终端，含独立窗口） | ⌘= 或 ⌘+ / ⌘- |
| 恢复默认终端字号（13 pt） | ⌥⌘0 |
| 显示主窗口 | ⌘0 |
| 设置 | ⌘, |

首次使用建议在「设置 → 集成」里安装 Claude / Codex / pi 的状态 hook，状态识别会更准确。

## 隐私与数据

- 语音识别完全在本机进行，录音不会离开电脑。
- 模型按需下载到 `~/Library/Application Support/CC Desk/`：Whisper 约 630MB（第一次用语音时），自然语音约 2.2GB（手动选择时）。
- 语音助手把识别出的文字、侧栏会话列表以及它读取的屏幕 / 会话记录片段发给你选的模型：用 Claude Code 时经本机 `claude` 命令发给 Anthropic（计入 Claude 订阅额度）；用通用 API 时发给你配置的接口地址（顾问还会发送它读到的项目文件），按该服务的规则计费与保存；Ollama / LM Studio 在本机运行，不出本机。接口密钥存放在 macOS 钥匙串，对话历史在 `~/.cc-desk/assistant/api-history.json`（仅本用户可读）。通用助手的问题与对话同样发给 Anthropic 或你配置的接口（上网搜索经由它们进行），记忆在 `~/.cc-desk/companion/`，可在设置里一键清空。
- 手机推送只发送项目名、会话标题和简短原因；推送密钥存放在 macOS 钥匙串。
- CC Desk 的状态文件在 `~/.cc-desk/`；控制接口是仅本用户可访问的 Unix socket，并要求每次启动生成的随机令牌。

## 开发

```bash
swift build
swift test                   # 纯逻辑都在 CCDeskCore，可脱离界面测试
./scripts/bundle.sh
```

- `Sources/CCDeskCore`：会话发现、状态合并、侧栏模型、tmux 托管规划、MCP / 控制协议、主题与配色等纯逻辑。
- `Sources/CCDesk`：SwiftUI + AppKit 界面、终端、语音、助手。
- 设计文档：`docs/specs/2026-10-02-cc-desk-design.md`。
- 无界面自检：`CCDesk --tmux-selftest`、`CCDesk --layout-selftest`、`CCDesk --ui-scale-selftest`（屏幕外按各档界面文字渲染侧栏行、目录行、窗格标题条、设置行，检查不裁字）、`CCDesk --skills-selftest`、`CCDesk --files-selftest`（临时目录里检查项目监视与提到的文件）、`CCDesk --tts-test "你好"`、`CCDesk --consult-test`、`CCDesk --companion-test`（真实 claude，验证通用助手只有上网工具、读不到本机文件、记忆与人设）、`CCDesk --assistant-api-selftest`（本机假接口，不调用真实服务）、`CCDesk --proc-selftest`（对照原生进程表与 `ps`，并打印两者耗时）、`CCDesk --perf-selftest`（侧栏时钟前进次数与重绘开销、轮询节奏、进程表耗时；加 `--whisper` 时量语音模型加载 / 卸载前后的内存）。
- 性能约定（设计 §26）：每次轮询的工作要极小（进程表用 sysctl / libproc，不起子进程）；看着 CC Desk 时每秒轮询，否则每 4 秒，hook 状态与 Claude 注册表文件一变就立即补一次；侧栏时钟只在可见的相对时间会变时前进；语音模型不用 10 分钟后卸载。

## 致谢

- [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)（MIT）—— 终端模拟
- [WhisperKit](https://github.com/argmaxinc/argmax-oss-swift)（MIT）—— 本地语音识别
- [herdr](https://github.com/herdrdev/herdr)（Apache-2.0）—— Codex / pi 屏幕状态规则
- [tmux](https://github.com/tmux/tmux)（ISC）—— 会话托管
- [mlx-audio](https://github.com/Blaizzy/mlx-audio)（MIT）与 Qwen3-TTS（Apache-2.0）—— 可选自然语音
- 配色来自 Catppuccin、Rosé Pine、Everforest、Tokyo Night、Solarized、Gruvbox、Nord

完整的第三方声明见 [NOTICE](NOTICE)。

## License

[MIT](LICENSE) © 2026 chixiaowll
