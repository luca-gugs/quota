import Foundation

enum ProviderError: LocalizedError {
    case timedOut, unauthorized, rateLimited, http(Int), failed(String)

    var errorDescription: String? {
        switch self {
        case .timedOut: "Timed out."
        case .unauthorized: "Not authorized."
        case .rateLimited: "Rate limited; will retry later."
        case .http(let status): "Server returned HTTP \(status)."
        case .failed(let message): message
        }
    }
}

struct ProcessResult {
    let status: Int32
    let output: Data
}

/// Resumes as soon as either the operation or the deadline finishes, so a child process that
/// never closes its output can't wedge a refresh.
func withDeadline<T>(_ seconds: TimeInterval, onTimeout: @escaping @Sendable () -> Void,
                     _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        let race = Race(continuation)
        race.timer = Task {
            guard (try? await Task.sleep(for: .seconds(seconds))) != nil else { return }
            onTimeout()
            race.finish(.failure(ProviderError.timedOut))
        }
        Task {
            do { race.finish(.success(try await operation())) } catch { race.finish(.failure(error)) }
        }
    }
}

private final class Race<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    var timer: Task<Void, Never>? {
        get { lock.withLock { storedTimer } }
        set { lock.withLock { storedTimer = newValue } }
    }
    private var storedTimer: Task<Void, Never>?

    init(_ continuation: CheckedContinuation<T, Error>) { self.continuation = continuation }

    func finish(_ result: Result<T, Error>) {
        let pending = lock.withLock { () -> CheckedContinuation<T, Error>? in
            defer { continuation = nil }
            return continuation
        }
        guard let pending else { return }
        timer?.cancel()
        pending.resume(with: result)
    }
}

/// Runs a fixed executable with an argument array (never through a shell string), bounded by a timeout.
func runProcess(_ executable: URL, _ arguments: [String], timeout: TimeInterval) async throws -> ProcessResult {
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments
    let stdout = Pipe()
    process.standardOutput = stdout
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    // waitUntilExit() depends on a run loop that Swift concurrency threads don't service and can
    // hang after the child has exited; the termination handler fires on its own queue.
    let exited = AsyncStream<Void> { continuation in
        process.terminationHandler = { _ in continuation.finish() }
    }
    try process.run()
    return try await withDeadline(timeout, onTimeout: { if process.isRunning { process.terminate() } }) {
        // Read while the child runs so a full pipe can't stall it.
        async let output = Task.detached { stdout.fileHandleForReading.readDataToEndOfFile() }.value
        for await _ in exited {}
        return ProcessResult(status: process.terminationStatus, output: await output)
    }
}

// MARK: - Claude

/// Prefers claude-swap, which reports every account it manages. Without it (or if it fails),
/// reads whichever account Claude Code is signed in to. Read-only either way: Quota never
/// refreshes, persists, or logs a token.
enum ClaudeSource {
    static let keychainService = "Claude Code-credentials"
    static let expiredMessage = "Claude Code's login has expired. Using Claude Code refreshes it."
    private static let session = URLSession(configuration: .ephemeral)

    static func refresh(at date: Date) async -> RefreshOutcome {
        // The direct read runs alongside claude-swap: it's the fallback, and it also freshens
        // the signed-in account, whose session window claude-swap may have last seen idle.
        async let direct = readSignedIn(at: date)
        if let cswap = await ExecutableLocator.claudeSwap.executable(),
           let result = try? await runProcess(cswap, ["list", "--json"], timeout: 45),
           case .readings(let accounts)? = try? ClaudeSwapUsage.outcome(list: result.output), !accounts.isEmpty {
            guard case .reading(let signedIn) = await direct else { return .readings(accounts) }
            return .readings(ClaudeSwapUsage.overlay(accounts, with: signedIn))
        }
        return await direct
    }

    private static func readSignedIn(at date: Date) async -> RefreshOutcome {
        let config = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json")
        let signedIn = (try? Data(contentsOf: config)).flatMap(ClaudeUsage.signedInAccount(fromConfig:))
        let stored: ProcessResult
        do {
            stored = try await runProcess(URL(fileURLWithPath: "/usr/bin/security"),
                                          ["find-generic-password", "-s", keychainService, "-w"], timeout: 10)
        } catch {
            return .failed(signedIn, "Couldn't read Claude Code's login from Keychain.")
        }
        if stored.status == 44 { return .signedOut } // errSecItemNotFound
        guard stored.status == 0, let credential = try? ClaudeUsage.credential(from: stored.output) else {
            return .failed(signedIn, "Couldn't read Claude Code's login from Keychain.")
        }
        if let expiry = credential.expiresAt, expiry <= date { return .failed(signedIn, expiredMessage) }
        do {
            async let profile = get("/api/oauth/profile", token: credential.accessToken)
            async let usage = get("/api/oauth/usage", token: credential.accessToken)
            return .reading(try ClaudeUsage.account(profile: try await profile, usage: try await usage,
                                                    plan: credential.subscriptionType, at: date))
        } catch ProviderError.unauthorized {
            return .failed(signedIn, expiredMessage)
        } catch {
            return .failed(signedIn, "Couldn't read Claude usage: \(error.localizedDescription)")
        }
    }

    private static func get(_ path: String, token: String) async throws -> Data {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com\(path)")!, timeoutInterval: 15)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200: return data
        case 401, 403: throw ProviderError.unauthorized
        case 429: throw ProviderError.rateLimited
        case let status: throw ProviderError.http(status)
        }
    }
}

// MARK: - Switching (claude-swap)

enum ClaudeSwap {
    /// Points the default Claude Code login at another account. claude-swap takes Claude
    /// Code's own credential locks, so this is safe while Claude Code is running.
    static func switchTo(_ id: String) async throws {
        guard let cswap = await ExecutableLocator.claudeSwap.executable() else {
            throw SwitchError.refused("claude-swap isn't installed.")
        }
        let listing = try await runProcess(cswap, ["list", "--json"], timeout: 45)
        guard let slot = try ClaudeSwapUsage.slot(for: id, list: listing.output) else {
            throw SwitchError.refused("claude-swap no longer manages this account.")
        }
        let result = try await runProcess(cswap, ["switch", String(slot), "--json"], timeout: 45)
        try ClaudeSwapUsage.checkSwitch(result.output)
    }
}

// MARK: - Codex

/// Reads the Codex CLI's signed-in account through its documented app-server
/// (`account/read`, `account/rateLimits/read`). Codex owns authentication.
enum CodexSource {
    static let pathKey = "codexPath"

    static func refresh(at date: Date) async -> RefreshOutcome {
        guard let codex = await ExecutableLocator.codex.executable() else {
            return .failed(nil, "Codex CLI not found. Set its path in Settings.")
        }
        do {
            let (account, limits) = try await read(codex, timeout: 20)
            return try CodexUsage.outcome(account: account, rateLimits: limits, at: date)
        } catch {
            return .failed(nil, "Couldn't read Codex usage: \(error.localizedDescription)")
        }
    }

    private static func read(_ codex: URL, timeout: TimeInterval) async throws -> (Data, Data?) {
        let process = Process()
        process.executableURL = codex
        process.arguments = ["app-server"]
        // npm installs launch through `env node`, which lives beside the codex shim.
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = ([codex.deletingLastPathComponent().path, environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"])
            .joined(separator: ":")
        process.environment = environment
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }

        return try await withDeadline(timeout, onTimeout: { if process.isRunning { process.terminate() } }) {
            var lines = output.fileHandleForReading.bytes.lines.makeAsyncIterator()
            func send(_ message: [String: Any]) throws {
                var data = try JSONSerialization.data(withJSONObject: message)
                data.append(0x0A)
                try input.fileHandleForWriting.write(contentsOf: data)
            }
            func result(_ id: Int) async throws -> Data {
                while let line = try await lines.next() {
                    guard let message = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                          message["id"] as? Int == id else { continue }
                    if let error = message["error"] as? [String: Any] {
                        throw ProviderError.failed(error["message"] as? String ?? "Codex request failed.")
                    }
                    return try JSONSerialization.data(withJSONObject: message["result"] ?? NSNull(), options: .fragmentsAllowed)
                }
                throw ProviderError.failed("Codex app-server exited unexpectedly.")
            }
            try send(["method": "initialize", "id": 0,
                      "params": ["clientInfo": ["name": "quota", "title": "Quota", "version": "0.2.0"]]])
            _ = try await result(0)
            try send(["method": "initialized"])
            try send(["method": "account/read", "id": 1, "params": ["refreshToken": false]])
            let account = try await result(1)
            let signedIn = ((try? JSONSerialization.jsonObject(with: account)) as? [String: Any])?["account"] is [String: Any]
            guard signedIn else { return (account, nil) }
            try send(["method": "account/rateLimits/read", "id": 2, "params": ["excludeResetCreditDetails": true]])
            return (account, try await result(2))
        }
    }
}

/// GUI apps don't inherit the login shell's PATH, so ask the shell once (picks up nvm,
/// uv, Homebrew, etc.), then fall back to common install locations.
actor ExecutableLocator {
    static let codex = ExecutableLocator(name: "codex", pathKey: CodexSource.pathKey)
    static let claudeSwap = ExecutableLocator(name: "cswap", pathKey: nil)

    private let name: String
    private let pathKey: String?
    private var cached: URL?

    init(name: String, pathKey: String?) {
        self.name = name
        self.pathKey = pathKey
    }

    func executable() async -> URL? {
        if let pathKey, let custom = UserDefaults.standard.string(forKey: pathKey), !custom.isEmpty {
            let path = (custom as NSString).expandingTildeInPath
            return FileManager.default.isExecutableFile(atPath: path) ? URL(fileURLWithPath: path) : nil
        }
        if let cached, FileManager.default.isExecutableFile(atPath: cached.path) { return cached }
        cached = await search()
        return cached
    }

    private func search() async -> URL? {
        let shell = ProcessInfo.processInfo.environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        if let result = try? await runProcess(URL(fileURLWithPath: shell), ["-ilc", "command -v \(name)"], timeout: 10) {
            let lines = String(decoding: result.output, as: UTF8.self).split(separator: "\n").reversed()
            if let path = lines.map({ $0.trimmingCharacters(in: .whitespaces) })
                .first(where: { $0.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: $0) }) {
                return URL(fileURLWithPath: path)
            }
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.bun/bin"]
            .map { "\($0)/\(name)" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }
}
