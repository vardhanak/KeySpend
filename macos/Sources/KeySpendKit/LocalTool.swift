import Foundation

/// Runs a command-line tool the user already has installed and reads its
/// answer. Its output is only ever parsed: never logged, stored or shown.
struct LocalTool: Sendable {
    /// Shown in messages, e.g. "Claude Code".
    let name: String
    let command: String
    /// Places outside the usual ones, relative to nothing (absolute paths).
    var extraPaths: [String] = []

    private static let outputLimit = 1_000_000

    /// An app started from Finder doesn't get the shell's PATH, so look where
    /// the installers put things.
    func find(home: String = NSHomeDirectory(), files: FileManager = .default) -> String? {
        var folders = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.claude/local",
                       "\(home)/.npm-global/bin", "\(home)/.bun/bin", "\(home)/.volta/bin"]
        let nvm = "\(home)/.nvm/versions/node"
        let versions = ((try? files.contentsOfDirectory(atPath: nvm)) ?? [])
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
        folders += versions.map { "\(nvm)/\($0)/bin" }
        return (folders.map { "\($0)/\(command)" } + extraPaths).first { files.isExecutableFile(atPath: $0) }
    }

    /// Starts the tool, sends `input`, and returns its output once `isComplete`
    /// says so or the tool ends. The tool is always stopped afterwards.
    func run(_ arguments: [String], input: String = "", extra: [String: String] = [:], timeout: TimeInterval = 30,
             isComplete: @escaping @Sendable (Data) -> Bool = { _ in false }) async throws -> Data {
        guard let path = find() else { throw ProviderError.toolMissing(name) }
        let name = name
        return try await withCheckedThrowingContinuation { continuation in
            // Blocking reads, so on their own thread rather than Swift's pool.
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result {
                    guard let data = try? Self.runBlocking(path, arguments, input: input, extra: extra, timeout: timeout,
                                                           isComplete: isComplete)
                    else { throw ProviderError.toolUnreadable(name) }
                    return data
                })
            }
        }
    }

    private struct TimedOut: Error {}

    private static func runBlocking(_ path: String, _ arguments: [String], input: String,
                                    extra: [String: String], timeout: TimeInterval,
                                    isComplete: (Data) -> Bool) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = environment(for: path).merging(extra) { _, new in new }
        if let folder = AppFolder.url {
            // A fixed, empty-of-projects folder: the tools note where they ran.
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            process.currentDirectoryURL = folder
        }
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { stop(process) }

        let writer = stdin.fileHandleForWriting
        // Without this, writing to a tool that already quit would end this app.
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        if input.isEmpty { try? writer.close() } else { try writer.write(contentsOf: Data(input.utf8)) }
        defer { try? writer.close() }

        let descriptor = stdout.fileHandleForReading.fileDescriptor
        let deadline = Date().addingTimeInterval(timeout)
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let left = deadline.timeIntervalSinceNow
            guard left > 0, output.count < outputLimit else { throw TimedOut() }
            var ready = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let count = poll(&ready, 1, Int32(left * 1000) + 1)
            if count == 0 || (count < 0 && errno == EINTR) { continue }
            let length = read(descriptor, &buffer, buffer.count)
            guard length > 0 else { return output }  // the tool is done
            output.append(contentsOf: buffer[0..<length])
            if isComplete(output) { return output }
        }
    }

    private static func stop(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    /// Only what the tools need: no variables from whatever started this app,
    /// which could point them at another account or an API key.
    private static func environment(for path: String) -> [String: String] {
        let own = ProcessInfo.processInfo.environment
        var result: [String: String] = [:]
        for key in ["HOME", "USER", "LOGNAME", "TMPDIR", "CLAUDE_CONFIG_DIR", "CODEX_HOME"] { result[key] = own[key] }
        let folder = (path as NSString).deletingLastPathComponent
        // Tools installed with npm are scripts that need `node` beside them.
        result["PATH"] = "\(folder):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        result["LANG"] = "en_US.UTF-8"
        return result
    }
}
