import Foundation

/// Live Claude Code sessions for the Claude Code monitor widget. Claude Code writes one file per running
/// session to ~/.claude/sessions/<pid>.json (status: busy, waiting or idle, plus what it is waiting for);
/// the session's transcript in ~/.claude/projects/*/<sessionId>.jsonl adds its cost and last reply.
final class ClaudeCode {
    private let home = NSHomeDirectory()
    private let lock = NSLock()
    private var cache: [String: (mtime: Date, cost: Double, last: String)] = [:]   // by transcript path

    func snapshot() -> [String: Any] {
        let dir = home + "/.claude/sessions"
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: dir) else { return ["sessions": [], "access": "missing"] }
        var out: [[String: Any]] = []
        for f in files where f.hasSuffix(".json") {
            guard let data = fm.contents(atPath: dir + "/" + f),
                  let s = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let pid = (s["pid"] as? NSNumber)?.int32Value, alive(pid) else { continue }
            let cwd = s["cwd"] as? String ?? ""
            let sid = s["sessionId"] as? String ?? ""
            var name = (s["name"] as? String) ?? ""
            if name.isEmpty { name = cwd.contains("/scratch-workspaces/") ? "No folder" : (cwd as NSString).lastPathComponent }
            let t = transcript(sid)
            out.append([
                "pid": Int(pid), "name": name, "cwd": cwd,
                "status": s["status"] as? String ?? "",
                "waitingFor": s["waitingFor"] as? String ?? "",
                "since": (s["statusUpdatedAt"] as? NSNumber)?.doubleValue ?? (s["updatedAt"] as? NSNumber)?.doubleValue ?? 0,
                "started": (s["startedAt"] as? NSNumber)?.doubleValue ?? 0,
                "app": (s["entrypoint"] as? String) == "claude-desktop" ? "desktop" : "terminal",
                "cost": t.cost, "last": t.last
            ])
        }
        // Waiting first (they need you), then working, then idle; newest change first within each.
        let rank = ["waiting": 0, "busy": 1]
        out.sort {
            let a = rank[$0["status"] as? String ?? ""] ?? 2, b = rank[$1["status"] as? String ?? ""] ?? 2
            return a != b ? a < b : ($0["since"] as? Double ?? 0) > ($1["since"] as? Double ?? 0)
        }
        return ["sessions": out]
    }

    private func alive(_ pid: Int32) -> Bool { pid > 0 && (kill(pid, 0) == 0 || errno == EPERM) }

    /// Cost so far and the last thing Claude said, from the end of the transcript (cached until it changes).
    private func transcript(_ sid: String) -> (cost: Double, last: String) {
        guard !sid.isEmpty, !sid.contains("/") else { return (0, "") }
        let fm = FileManager.default, root = home + "/.claude/projects"
        var path: String?
        for d in (try? fm.contentsOfDirectory(atPath: root)) ?? [] where fm.fileExists(atPath: root + "/" + d + "/" + sid + ".jsonl") {
            path = root + "/" + d + "/" + sid + ".jsonl"; break
        }
        guard let p = path, let mtime = (try? fm.attributesOfItem(atPath: p))?[.modificationDate] as? Date else { return (0, "") }
        lock.lock(); let hit = cache[p]; lock.unlock()
        if let hit, hit.mtime == mtime { return (hit.cost, hit.last) }

        var cost = 0.0, last = ""
        if let h = FileHandle(forReadingAtPath: p) {
            let size = (try? h.seekToEnd()) ?? 0
            try? h.seek(toOffset: size > 400_000 ? size - 400_000 : 0)
            let data = (try? h.readToEnd()) ?? Data()
            try? h.close()
            let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
            for line in lines.reversed() where cost == 0 || last.isEmpty {
                guard let j = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { continue }
                let type = j["type"] as? String
                if cost == 0, type == "cost-state", let c = (j["totalCostUSD"] as? NSNumber)?.doubleValue { cost = c }
                if last.isEmpty, type == "assistant", (j["isSidechain"] as? Bool) != true,
                   let content = (j["message"] as? [String: Any])?["content"] as? [[String: Any]] {
                    for block in content.reversed() where (block["type"] as? String) == "text" {
                        let text = (block["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty { last = String(text.replacingOccurrences(of: "\n", with: " ").prefix(220)); break }
                    }
                }
            }
        }
        lock.lock(); cache[p] = (mtime, cost, last); lock.unlock()
        return (cost, last)
    }
}
