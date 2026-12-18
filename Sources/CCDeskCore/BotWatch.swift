import Foundation

/// 侧栏点开一个正在跑的机器人对话：先实时显示它每一步在干什么（读运行日志），跑完再接上那个会话让你接着聊。
/// 不直接 `claude --resume` 正在跑的会话：后台进程和你开的会话同时写同一个会话文件，记录会乱。
public enum BotWatch {
    /// 跟日志的小脚本（python3，系统自带）。参数：日志、进程号、家目录、接上会话用的命令。
    public static let script = #"""
import json, os, sys, time
log, pid, home, launch = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
DIM, BOLD, RESET = "\033[2m", "\033[1m", "\033[0m"
def alive():
    try:
        os.kill(pid, 0); return True
    except OSError:
        return False
def short(s, n=100):
    s = " ".join(str(s or "").split())
    return s if len(s) <= n else s[:n-1] + "…"
def tool(name, inp):
    inp = inp or {}
    what = inp.get("description") or inp.get("command") or inp.get("file_path") or inp.get("pattern") or inp.get("query") or inp.get("skill") or ""
    if name.startswith("mcp__"):
        name = name.split("__", 2)[-1]
    return f"{DIM}  ▸ {name}{(': ' + short(what)) if what else ''}{RESET}"
sid = ""
print(f"{BOLD}正在跑，下面是它每一步在做什么；跑完会接上这个会话，你可以接着聊。{RESET}\n", flush=True)
pos, idle = 0, 0
while True:
    try:
        with open(log, encoding="utf-8", errors="replace") as f:
            f.seek(pos); chunk = f.read(); pos = f.tell()
    except OSError:
        chunk = ""
    lines = chunk.split("\n")
    if lines and lines[-1]:
        pos -= len(lines[-1].encode("utf-8")); lines = lines[:-1]
    for line in lines:
        try:
            ev = json.loads(line)
        except Exception:
            continue
        sid = ev.get("session_id") or sid
        if ev.get("type") == "assistant":
            for c in (ev.get("message") or {}).get("content") or []:
                if c.get("type") == "text" and c.get("text", "").strip():
                    print(c["text"].strip() + "\n", flush=True)
                elif c.get("type") == "tool_use":
                    print(tool(c.get("name") or "", c.get("input")), flush=True)
        elif ev.get("type") == "result":
            print(f"\n{BOLD}这一轮跑完了。{RESET}", flush=True)
    if not chunk:
        if not alive():
            idle += 1
            if idle > 2: break
        time.sleep(1)
    else:
        idle = 0
if not sid:
    print("没找到会话号，接不上。"); sys.exit(0)
try:
    input(f"\n按回车接上这个会话接着聊（Ctrl-C 退出）… ")
except (KeyboardInterrupt, EOFError):
    sys.exit(0)
os.chdir(home)
os.execvp("/bin/zsh", ["/bin/zsh", "-lc", f"{launch} --resume {sid}"])
"""#

    public static let scriptName = "bot-watch"

    /// 写到 ~/.cc-desk/bin/bot-watch（内容变了才写）。返回路径。
    @discardableResult
    public static func install(binDirectory: URL) throws -> URL {
        let url = binDirectory.appendingPathComponent(scriptName)
        if (try? String(contentsOf: url, encoding: .utf8)) != script {
            try FileManager.default.createDirectory(at: binDirectory, withIntermediateDirectories: true)
            try script.write(to: url, atomically: true, encoding: .utf8)
        }
        return url
    }

    /// 终端里跑的命令。
    public static func command(script: URL, log: URL, pid: Int32, home: URL, launch: String) -> String {
        ["python3", script.path, log.path, String(pid), home.path, launch].map(ShellQuote.quote).joined(separator: " ")
    }

    /// 运行日志的位置：家目录 logs/runs/<id>.jsonl。
    public static func log(home: URL, runID: Int64) -> URL {
        home.appendingPathComponent("logs/runs/\(runID).jsonl")
    }
}
