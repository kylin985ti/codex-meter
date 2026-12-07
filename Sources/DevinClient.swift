import Darwin
import Foundation

struct DevinFetchResult {
    let plan: String?
    let session: RateLimitWindow?
    let weekly: RateLimitWindow?
    let extraBalance: String?
    let diagnostic: String?
}

final class DevinClient: @unchecked Sendable {
    static let dailyWindowMinutes = 24 * 60
    static let weeklyWindowMinutes = 7 * 24 * 60

    private let timeout: TimeInterval
    private let fileManager: FileManager

    init(timeout: TimeInterval = 15, fileManager: FileManager = .default) {
        self.timeout = timeout
        self.fileManager = fileManager
    }

    func fetch() -> DevinFetchResult {
        guard let binary = resolveBinary() else {
            return DevinFetchResult(
                plan: nil,
                session: nil,
                weekly: nil,
                extraBalance: nil,
                diagnostic: "未找到 Devin CLI（请确认已安装 devin）"
            )
        }

        let captured = runUsageCommand(binary: binary)
        if let error = captured.error, captured.output.isEmpty {
            return DevinFetchResult(
                plan: nil,
                session: nil,
                weekly: nil,
                extraBalance: nil,
                diagnostic: error
            )
        }

        var parsed = Self.parse(output: captured.output)
        if parsed.session == nil && parsed.weekly == nil && parsed.diagnostic == nil {
            parsed = DevinFetchResult(
                plan: parsed.plan,
                session: nil,
                weekly: nil,
                extraBalance: parsed.extraBalance,
                diagnostic: captured.error ?? "Devin /usage 暂未返回额度数据"
            )
        }
        return parsed
    }

    private func resolveBinary() -> String? {
        let env = ProcessInfo.processInfo.environment
        if let override = env["CODEX_METER_DEVIN_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty,
           fileManager.isExecutableFile(atPath: override) {
            return override
        }

        let home = fileManager.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/.local/bin/devin",
            "/opt/homebrew/bin/devin",
            "/usr/local/bin/devin"
        ]
        if let found = candidates.first(where: { fileManager.isExecutableFile(atPath: $0) }) {
            return found
        }

        if let pathEnv = env["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = "\(dir)/devin"
                if fileManager.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    private func runUsageCommand(binary: String) -> (output: String, error: String?) {
        var masterFD: Int32 = -1
        var slaveFD: Int32 = -1
        var win = winsize(ws_row: 40, ws_col: 120, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&masterFD, &slaveFD, nil, nil, &win) == 0 else {
            return ("", "无法创建 Devin PTY 会话")
        }

        let slaveHandle = FileHandle(fileDescriptor: slaveFD, closeOnDealloc: false)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = []
        process.currentDirectoryURL = URL(fileURLWithPath: "/tmp", isDirectory: true)

        var env = ProcessInfo.processInfo.environment
        let home = fileManager.homeDirectoryForCurrentUser.path
        let extraPaths = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        let currentPath = env["PATH"] ?? "/usr/bin:/bin"
        env["PATH"] = (extraPaths + [currentPath]).joined(separator: ":")
        env["TERM"] = "xterm-256color"
        process.environment = env

        process.standardInput = slaveHandle
        process.standardOutput = slaveHandle
        process.standardError = slaveHandle

        do {
            try process.run()
        } catch {
            close(slaveFD)
            close(masterFD)
            return ("", "启动 Devin CLI 失败：\(error.localizedDescription)")
        }

        close(slaveFD)
        let flags = fcntl(masterFD, F_GETFL)
        if flags >= 0 {
            _ = fcntl(masterFD, F_SETFL, flags | O_NONBLOCK)
        }

        defer {
            if process.isRunning {
                process.terminate()
                let stopDeadline = Date().addingTimeInterval(0.5)
                while process.isRunning && Date() < stopDeadline {
                    usleep(50_000)
                }
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
            process.waitUntilExit()
            close(masterFD)
        }

        var buffer = Data()
        var readChunk = [UInt8](repeating: 0, count: 8192)
        let start = Date()
        let deadline = start.addingTimeInterval(timeout)

        enum Stage {
            case waitingReady
            case sentCommandText
            case waitingUsagePanel(sentAt: Date)
        }
        var stage = Stage.waitingReady
        var commandEchoedAt: Date?

        while Date() < deadline {
            var pfd = pollfd(fd: masterFD, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 150)
            if ready > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                while true {
                    let count = read(masterFD, &readChunk, readChunk.count)
                    if count > 0 {
                        buffer.append(readChunk, count: count)
                    } else {
                        break
                    }
                }
            }

            let text = Self.stripANSI(String(decoding: buffer, as: UTF8.self))

            switch stage {
            case .waitingReady:
                let isReady = text.contains("remaining")
                    || text.contains("Ask Devin")
                    || Date().timeIntervalSince(start) > 4.0
                if isReady {
                    usleep(150_000)
                    _ = Self.writeAll(fd: masterFD, bytes: Array("/usage".utf8))
                    stage = .sentCommandText
                    commandEchoedAt = Date()
                }
            case .sentCommandText:
                let elapsedSinceText = Date().timeIntervalSince(commandEchoedAt ?? Date())
                if text.contains("/usage") || elapsedSinceText > 0.3 {
                    usleep(150_000)
                    _ = Self.writeAll(fd: masterFD, bytes: [0x0d])
                    stage = .waitingUsagePanel(sentAt: Date())
                }
            case .waitingUsagePanel(let sentAt):
                let hasPanel = text.contains("% used")
                    || text.contains("No quota data available")
                    || text.contains("Not logged in")
                    || text.contains("Please authenticate")
                if hasPanel {
                    usleep(250_000)
                    while true {
                        let count = read(masterFD, &readChunk, readChunk.count)
                        if count > 0 {
                            buffer.append(readChunk, count: count)
                        } else {
                            break
                        }
                    }
                    let finalText = Self.stripANSI(String(decoding: buffer, as: UTF8.self))
                    return (finalText, nil)
                }
                if Date().timeIntervalSince(sentAt) > 6.5 {
                    return (text, "Devin /usage 响应超时")
                }
            }

            if !process.isRunning && (pfd.revents & Int16(POLLHUP)) != 0 {
                break
            }
        }

        let finalText = Self.stripANSI(String(decoding: buffer, as: UTF8.self))
        return (finalText, "Devin CLI 读取超时")
    }

    private static func writeAll(fd: Int32, bytes: [UInt8]) -> Bool {
        bytes.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return false }
            var written = 0
            while written < ptr.count {
                let n = write(fd, base.advanced(by: written), ptr.count - written)
                if n <= 0 { return false }
                written += n
            }
            return true
        }
    }

    static func stripANSI(_ raw: String) -> String {
        var result = raw
        // OSC sequences: ESC ] ... BEL or ESC \
        result = result.replacingOccurrences(
            of: #"\x1B\][^\x07\x1B]*(?:\x07|\x1B\\)"#,
            with: "",
            options: .regularExpression
        )
        // CSI sequences: ESC [ ... final byte
        result = result.replacingOccurrences(
            of: #"\x1B\[[0-9;?]*[ -/]*[@-~]"#,
            with: "",
            options: .regularExpression
        )
        return result.replacingOccurrences(of: "\r", with: "\n")
    }

    static func parse(output: String, now: Date = Date()) -> DevinFetchResult {
        if output.contains("Not logged in") || output.contains("Please authenticate") {
            return DevinFetchResult(
                plan: nil,
                session: nil,
                weekly: nil,
                extraBalance: nil,
                diagnostic: "Devin CLI 未登录（请先运行 devin auth login）"
            )
        }
        if output.contains("No quota data available") {
            return DevinFetchResult(
                plan: parsePlan(output: output),
                session: nil,
                weekly: nil,
                extraBalance: parseExtraBalance(output: output),
                diagnostic: "当前 Devin 账号无额度数据"
            )
        }

        let plan = parsePlan(output: output)
        let daily = parseUsageWindow(label: "Daily", minutes: dailyWindowMinutes, output: output, now: now)
            ?? parseUsageWindow(label: "5h", minutes: 5 * 60, output: output, now: now)
        var weekly = parseUsageWindow(label: "Weekly", minutes: weeklyWindowMinutes, output: output, now: now)
        if weekly == nil {
            weekly = parseStartupRemainingWindow(output: output, now: now)
        }
        let extraBalance = parseExtraBalance(output: output)

        return DevinFetchResult(
            plan: plan,
            session: daily,
            weekly: weekly,
            extraBalance: extraBalance,
            diagnostic: nil
        )
    }

    private static func parsePlan(output: String) -> String? {
        // Example: "Max · 99% remaining (resets in 6d 5h)"
        guard let regex = try? NSRegularExpression(
            pattern: #"([A-Za-z][A-Za-z0-9 ]{1,20})\s*·\s*\d+(?:\.\d+)?%\s*remaining"#
        ) else { return nil }
        let nsRange = NSRange(output.startIndex..<output.endIndex, in: output)
        guard let match = regex.firstMatch(in: output, range: nsRange),
              let range = Range(match.range(at: 1), in: output) else {
            return nil
        }
        let plan = output[range].trimmingCharacters(in: .whitespacesAndNewlines)
        return plan.isEmpty ? nil : plan
    }

    private static func parseUsageWindow(
        label: String,
        minutes: Int,
        output: String,
        now: Date
    ) -> RateLimitWindow? {
        // Example: "Weekly  ■■■■■■■■■■■■■■■■■■■■  1% used · resets in 6d 5h"
        let pattern = #"(?i)\b"# + NSRegularExpression.escapedPattern(for: label)
            + #"\b[^\n]*?(\d+(?:\.\d+)?)\s*%\s*used(?:\s*·\s*resets\s+in\s+([^\n]+))?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let nsRange = NSRange(output.startIndex..<output.endIndex, in: output)
        guard let match = regex.firstMatch(in: output, range: nsRange),
              let pctRange = Range(match.range(at: 1), in: output),
              let usedPercent = Double(output[pctRange]) else {
            return nil
        }

        var resetsAt: Date?
        if match.range(at: 2).location != NSNotFound,
           let resetRange = Range(match.range(at: 2), in: output) {
            resetsAt = parseRelativeDuration(String(output[resetRange]), now: now)
        }

        return RateLimitWindow(
            usedPercent: min(100, max(0, usedPercent)),
            windowMinutes: minutes,
            resetsAt: resetsAt
        )
    }

    private static func parseStartupRemainingWindow(output: String, now: Date) -> RateLimitWindow? {
        // Fallback from startup banner: "Max · 99% remaining (resets in 6d 5h)"
        guard let regex = try? NSRegularExpression(
            pattern: #"(\d+(?:\.\d+)?)\s*%\s*remaining(?:\s*\(resets\s+in\s+([^)]+)\))?"#
        ) else { return nil }
        let nsRange = NSRange(output.startIndex..<output.endIndex, in: output)
        guard let match = regex.firstMatch(in: output, range: nsRange),
              let pctRange = Range(match.range(at: 1), in: output),
              let remaining = Double(output[pctRange]) else {
            return nil
        }

        var resetsAt: Date?
        if match.range(at: 2).location != NSNotFound,
           let resetRange = Range(match.range(at: 2), in: output) {
            resetsAt = parseRelativeDuration(String(output[resetRange]), now: now)
        }

        return RateLimitWindow(
            usedPercent: min(100, max(0, 100 - remaining)),
            windowMinutes: weeklyWindowMinutes,
            resetsAt: resetsAt
        )
    }

    private static func parseExtraBalance(output: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: #"Extra usage balance[:\s]+(\$[0-9]+(?:\.[0-9]+)?)"#
        ) else { return nil }
        let nsRange = NSRange(output.startIndex..<output.endIndex, in: output)
        guard let match = regex.firstMatch(in: output, range: nsRange),
              let range = Range(match.range(at: 1), in: output) else {
            return nil
        }
        return String(output[range])
    }

    static func parseRelativeDuration(_ text: String, now: Date = Date()) -> Date? {
        guard let regex = try? NSRegularExpression(pattern: #"(\d+)\s*([dhm])"#) else { return nil }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = regex.matches(in: text, range: nsRange)
        guard !matches.isEmpty else { return nil }

        var seconds: TimeInterval = 0
        for match in matches {
            guard let numRange = Range(match.range(at: 1), in: text),
                  let unitRange = Range(match.range(at: 2), in: text),
                  let value = Double(text[numRange]) else { continue }
            switch text[unitRange] {
            case "d": seconds += value * 86_400
            case "h": seconds += value * 3_600
            case "m": seconds += value * 60
            default: break
            }
        }
        return seconds > 0 ? now.addingTimeInterval(seconds) : nil
    }
}
