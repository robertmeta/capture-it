import AVFoundation
import Darwin
import Foundation

/// Selected executables to run after audio and transcript files have finalized.
public struct HookOptions: Sendable {
    public var executables: [URL]
    var agent: String?
    var baseURL: String?
    var aiModel: String?
    var speakerRun: String?
    var reuseSpeakerAnalysis = false
    var usePublishedParts = true
    var silenceOnly = false
    var home: URL?
    var promptForSpeakers = true
    public var timeout: Double

    public init(executables: [URL] = [], timeout: Double = 300) {
        self.executables = executables; self.timeout = timeout
    }

    func validate() throws {
        guard timeout.isFinite, timeout > 0 else { throw CaptureError.message("--hook-timeout must be a positive finite number") }
        for executable in executables {
            guard !executable.path.contains("\0"), FileManager.default.isExecutableFile(atPath: executable.path) else {
                throw CaptureError.message("Hook is not executable: \(executable.path). Supply an executable file, not a shell command.")
            }
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: executable.path, isDirectory: &directory), !directory.boolValue else {
                throw CaptureError.message("Hook must be an executable file: \(executable.path)")
            }
        }
    }
}

/// Setup opts into the first-party hook by installing it beside the CLI.
enum InstalledHooks {
    static func availableAI() -> URL? {
        if let ai = ai() { return ai }
        // Standalone release builds stage the helper for explicit AI use.
        guard let executable = Bundle.main.executableURL else { return nil }
        let hook = executable.resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent("capture-it-query")
        return FileManager.default.isExecutableFile(atPath: hook.path) ? hook : nil
    }

    static func ai(beside executable: URL? = Bundle.main.executableURL) -> URL? {
        guard let executable else { return nil }
        let hook = executable.resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent("capture-it-ai")
        return FileManager.default.fileExists(atPath: hook.path) ? hook : nil
    }

    static func splitter(beside executable: URL? = Bundle.main.executableURL) -> URL? {
        guard let executable else { return nil }
        let hook = executable.resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent("capture-it-split")
        return FileManager.default.fileExists(atPath: hook.path) ? hook : nil
    }

    static func fluid(beside executable: URL? = Bundle.main.executableURL) -> URL? {
        guard let executable else { return nil }
        let hook = executable.resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent("capture-it-fluid")
        return FileManager.default.fileExists(atPath: hook.path) ? hook : nil
    }
}

/// A review always targets the exact analysis created by this invocation.
struct HookRun {
    var complete: Bool
    var reviews: [(session: URL, run: String)] = []

    func review(options: HookOptions, shutdown: ShutdownState) throws {
        for target in reviews {
            if try !HookRunner.reviewIfInteractive(session: target.session, run: target.run, options: options, shutdown: shutdown) { break }
        }
    }
}

/// Versioned file handoff. Paths are absolute; absent transcript artifacts are nil.
struct HookEvent: Codable {
    let version: Int
    let event: String
    let sessionDirectory: String
    let sessionManifest: String
    let wav: String
    var audio: String? = nil
    let transcript: String?
    let segments: String?
    let transcriptSummary: String?
    let transcriptComplete: Bool?
    let recordingStatus: String
    let transcriptionStatus: String
    var meeting: MeetingMetadata? = nil
    var splitOnSilenceOnly: Bool? = nil
    var quietGapsBeforePhrase: [Int: Double]? = nil

    static func load(session: URL, transcriptDirectory: URL?) throws -> HookEvent {
        let directory = session.standardizedFileURL
        let metadata = directory.appendingPathComponent("session.json")
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: metadata))
        guard manifest.recording == "complete" || manifest.recording == "failed",
              manifest.chunks.count == 1, let chunk = manifest.chunks.first,
              chunk.closed, chunk.file == URL(fileURLWithPath: chunk.file).lastPathComponent, SavedAudio.extensions.contains(URL(fileURLWithPath: chunk.file).pathExtension.lowercased()), chunk.frames > 0 else {
            throw CaptureError.message("Hooks require one finalized session audio file; recording is unchanged")
        }
        let wav = directory.appendingPathComponent(chunk.file)
        let audio = try AVAudioFile(forReading: wav)
        guard audio.length == chunk.frames else { throw CaptureError.message("Saved audio frame count differs from session metadata") }
        let transcripts = (transcriptDirectory ?? directory).standardizedFileURL
        func existing(_ name: String) -> String? {
            let path = transcripts.appendingPathComponent(name).path
            return FileManager.default.fileExists(atPath: path) ? path : nil
        }
        let text = existing("transcript.txt")
        if transcriptDirectory != nil, text == nil { throw CaptureError.message("No transcript.txt in \(transcripts.path)") }
        let summary = existing("transcript.json")
        struct Summary: Decodable { let complete: Bool }
        let complete = try summary.map { try JSONDecoder().decode(Summary.self, from: Data(contentsOf: URL(fileURLWithPath: $0))).complete }
        return HookEvent(version: 1, event: "session-finished", sessionDirectory: directory.path,
                         sessionManifest: metadata.path, wav: wav.path, audio: wav.path, transcript: text,
                         segments: existing("transcript.jsonl"), transcriptSummary: summary,
                         transcriptComplete: complete, recordingStatus: manifest.recording,
                         transcriptionStatus: manifest.transcription, meeting: manifest.meeting)
    }
}

struct HookResult: Codable {
    let executable: String
    var status: String
    var exitCode: Int32?
    var terminationSignal: Int32?
    var message: String?
    var meetingDirectories: [String]?
    var duration: Double = 0
    let outputDirectory: String
}

/// Child processes run only after saved artifacts are durable. No pipe connects
/// agent output to transcript stdout, and no shell interprets executable paths.
enum HookRunner {
    static func run(session: URL, transcriptDirectory: URL? = nil, options: HookOptions, shutdown: ShutdownState) async throws -> HookRun {
        guard !options.executables.isEmpty else { return HookRun(complete: true) }
        try options.validate()
        // On a forced recording exit, do not wait for or inspect partial text.
        let input = shutdown.interrupted ? nil : try HookEvent.load(session: session, transcriptDirectory: transcriptDirectory)
        let splitter = InstalledHooks.splitter()?.resolvingSymlinksInPath()
        var executables = options.executables.filter { $0.resolvingSymlinksInPath() != splitter }
        let selectedSplitter = executables.count != options.executables.count
        let original = options.speakerRun == nil && !FileManager.default.fileExists(atPath: session.appendingPathComponent("split-source.json").path)
        if original, options.usePublishedParts, let input {
            let parts = try MeetingSplitter.publishedParts(session: session, input: input)
            if !parts.isEmpty {
                diagnostic("Reusing \(parts.count) recovered meetings in \(session.path)")
                return await runParts(parts, executables: executables, options: options, shutdown: shutdown)
            }
        }
        if original, selectedSplitter, let splitter { executables.insert(splitter, at: 0) }
        guard !executables.isEmpty else { return HookRun(complete: true) }
        let runDirectory = session.standardizedFileURL.appendingPathComponent("hooks/\(UUID().uuidString)")
        try privateDirectory(runDirectory)
        let inputURL = runDirectory.appendingPathComponent("input.json")
        if let input { try atomicJSON(input, at: inputURL) }
        struct Report: Encodable { let version = 1; let results: [HookResult] }
        var results: [HookResult] = []
        var speakerRun: String? = options.speakerRun
        var needsSpeakerSelection = options.reuseSpeakerAnalysis && speakerRun == nil
        let fluid = InstalledHooks.fluid()?.resolvingSymlinksInPath()
        let hint = shutdown.requested ? "Ctrl-C cancels remaining hooks" : "capture continues"
        diagnostic("Post-session hooks → \(runDirectory.path); \(hint)")
        for (index, executable) in executables.enumerated() {
            let detecting = executable.resolvingSymlinksInPath() == splitter
            if !shutdown.interrupted, !detecting, needsSpeakerSelection {
                speakerRun = try selectSpeakerRun(session: session, run: nil)
                needsSpeakerSelection = false
            }
            let output = runDirectory.appendingPathComponent(String(format: "%03d", index + 1))
            try privateDirectory(output)
            var parts: [URL] = []
            var result = HookResult(executable: executable.path, status: "skipped", outputDirectory: output.path)
            if shutdown.interrupted {
                result.message = "User interrupted; saved audio retained"
            } else {
                diagnostic("Running hook \(index + 1)/\(executables.count): \(executable.path)")
                let began = Date()
                do {
                    if detecting, var event = input {
                        event.splitOnSilenceOnly = options.silenceOnly
                        event.quietGapsBeforePhrase = try MeetingSplitter.quietGaps(in: event, cancelled: { shutdown.interrupted })
                        try atomicJSON(event, at: inputURL)
                    }
                    result = try await execute(executable: executable, input: inputURL, event: input!, output: output,
                                               timeout: options.timeout, home: options.home, agent: options.agent,
                                               model: options.aiModel, baseURL: options.baseURL, speakerRun: speakerRun, shutdown: shutdown)
                    if detecting, result.status == "complete" {
                        parts = try MeetingSplitter.apply(session: session, transcriptDirectory: transcriptDirectory,
                                                          report: output.appendingPathComponent("meeting-boundaries.json"),
                                                          cancelled: { shutdown.interrupted })
                        result.meetingDirectories = parts.map(\.path)
                    }
                } catch {
                    result.status = shutdown.interrupted ? "interrupted" : "failed"
                    result.message = String(describing: error)
                }
                result.duration = Date().timeIntervalSince(began)
            }
            if result.status == "complete", executable.resolvingSymlinksInPath() == fluid {
                speakerRun = runDirectory.lastPathComponent + "/" + output.lastPathComponent
            }
            results.append(result)
            try atomicJSON(Report(results: results), at: runDirectory.appendingPathComponent("result.json"))
            diagnostic("Hook \(index + 1): \(result.status)\(result.message.map { "; \($0)" } ?? "")")
            if !parts.isEmpty {
                return await runParts(parts, executables: Array(executables.dropFirst(index + 1)), options: options, shutdown: shutdown)
            }
        }
        return HookRun(complete: results.allSatisfy { $0.status == "complete" },
                       reviews: speakerRun.map { [(session, $0)] } ?? [])
    }

    private static func runParts(_ parts: [URL], executables: [URL], options: HookOptions, shutdown: ShutdownState) async -> HookRun {
        var downstream = options
        downstream.executables = executables
        downstream.speakerRun = nil
        var combined = HookRun(complete: true)
        for part in parts {
            do {
                let child = try await run(session: part, options: downstream, shutdown: shutdown)
                combined.complete = combined.complete && child.complete
                combined.reviews += child.reviews
            } catch {
                combined.complete = false
                diagnostic("Processing failed for \(part.path): \(error)")
            }
        }
        return combined
    }

    private static func execute(executable: URL, input: URL, event: HookEvent, output: URL, timeout: Double, home: URL?, agent: String?, model: String?, baseURL: String?, speakerRun: String?, shutdown: ShutdownState) async throws -> HookResult {
        let stdout = try createPrivateFile(output.appendingPathComponent("stdout.log"))
        let stderr = try createPrivateFile(output.appendingPathComponent("stderr.log"))
        defer { try? stdout.close(); try? stderr.close() }
        var environment = ProcessInfo.processInfo.environment
        if let home { environment["CAPTURE_IT_HOME"] = home.path }
        if let agent { environment["CAPTURE_IT_AI"] = agent }
        if let model { environment["CAPTURE_IT_AI_MODEL"] = model }
        if let baseURL { environment["CAPTURE_IT_BASE_URL"] = baseURL }
        if let speakerRun { environment["CAPTURE_IT_SPEAKER_RUN"] = speakerRun }
        else { environment.removeValue(forKey: "CAPTURE_IT_SPEAKER_RUN") }
        environment["CAPTURE_IT_EVENT"] = input.path
        environment["CAPTURE_IT_SESSION"] = event.sessionDirectory
        environment["CAPTURE_IT_WAV"] = event.wav
        environment["CAPTURE_IT_AUDIO"] = event.audio ?? event.wav
        environment["CAPTURE_IT_TRANSCRIPT"] = event.transcript ?? ""
        environment["CAPTURE_IT_HOOK_OUTPUT"] = output.path
        let pid = try spawn(executable: executable.path, arguments: [input.path], environment: environment,
                            stdout: stdout.fileDescriptor, stderr: stderr.fileDescriptor)
        let result = try await wait(for: pid, executable: executable, output: output, timeout: timeout, cancelled: { shutdown.interrupted })
        try stdout.synchronize(); try stderr.synchronize()
        return result
    }

    static func wait(for pid: pid_t, executable: URL, output: URL, timeout: Double,
                     observe: () throws -> Void = {}, cancelled: () -> Bool) async throws -> HookResult {
        var result = HookResult(executable: executable.path, status: "running", outputDirectory: output.path)
        let began = ContinuousClock.now
        var status: Int32 = 0
        while true {
            do { try observe() }
            catch {
                _ = kill(-pid, SIGKILL)
                while waitpid(pid, &status, 0) < 0, errno == EINTR {}
                throw error
            }
            let waited = waitpid(pid, &status, WNOHANG)
            if waited == pid {
                // Hooks may not leave background descendants behind.
                _ = kill(-pid, SIGKILL)
                if status & 0x7f == 0 {
                    result.exitCode = (status >> 8) & 0xff
                    result.status = result.exitCode == 0 ? "complete" : "failed"
                } else {
                    result.terminationSignal = status & 0x7f
                    result.status = "failed"
                }
                break
            }
            if waited < 0, errno != EINTR {
                let failure = errno
                _ = kill(-pid, SIGKILL)
                throw CaptureError.message("Cannot wait for hook: \(String(cString: strerror(failure)))")
            }
            let elapsed = began.duration(to: .now).components
            let elapsedSeconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            let interrupted = cancelled()
            if interrupted || elapsedSeconds >= timeout {
                result.status = interrupted ? "interrupted" : "timed-out"
                result.message = interrupted ? "User interrupted" : "Exceeded \(timeout)s timeout"
                _ = kill(-pid, SIGTERM)
                try? await Task.sleep(for: .milliseconds(200))
                _ = kill(-pid, SIGKILL)
                // The child is now killed; reap without blocking the audio path.
                while waitpid(pid, &status, 0) < 0, errno == EINTR { }
                result.terminationSignal = status & 0x7f
                break
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return result
    }

    /// Resolve an existing completed analysis without running speech or diarization again.
    static func selectSpeakerRun(session: URL, run: String?) throws -> String? {
        let root = session.standardizedFileURL.appendingPathComponent("hooks")
        guard FileManager.default.fileExists(atPath: root.path) else {
            if run != nil { throw CaptureError.message("No speaker analysis at the requested --run") }
            return nil
        }
        struct Results: Decodable { let results: [HookResult] }
        var choices: [String] = []
        for parent in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            where UUID(uuidString: parent.lastPathComponent) != nil {
            let results = parent.appendingPathComponent("result.json")
            guard FileManager.default.fileExists(atPath: results.path) else { continue }
            for item in try JSONDecoder().decode(Results.self, from: Data(contentsOf: results)).results where item.status == "complete" {
                let output = URL(fileURLWithPath: item.outputDirectory).standardizedFileURL
                guard output.deletingLastPathComponent() == parent, !output.lastPathComponent.isEmpty,
                      output.lastPathComponent.allSatisfy(\.isNumber),
                      FileManager.default.fileExists(atPath: output.appendingPathComponent("diarization.json").path) else { continue }
                choices.append(parent.lastPathComponent + "/" + output.lastPathComponent)
            }
        }
        if let run {
            guard choices.contains(run) else { throw CaptureError.message("Unknown completed speaker analysis --run \(run)") }
            return run
        }
        if choices.count > 1 { throw CaptureError.message("Select an analysis with --run: " + choices.sorted().joined(separator: ", ")) }
        return choices.first
    }

    static var foregroundTerminal: Bool {
        isatty(STDIN_FILENO) == 1 && tcgetpgrp(STDIN_FILENO) == getpgrp()
    }

    @discardableResult static func reviewIfInteractive(session: URL, run: String?, options: HookOptions, shutdown: ShutdownState) throws -> Bool {
        guard options.promptForSpeakers, foregroundTerminal, !shutdown.interrupted, let run else { return false }
        // A core-only upgrade can leave an older helper beside the executable.
        struct Capabilities: Decodable {
            let speakerReviewVersion: Int?
            let meetingReviewVersion: Int?
            let m4aAudioVersion: Int?
            let sourceWav: String?
        }
        let report = session.appendingPathComponent("hooks/\(run)/diarization.json")
        let capabilities = try JSONDecoder().decode(Capabilities.self, from: Data(contentsOf: report))
        let legacyWav = capabilities.sourceWav.map { URL(fileURLWithPath: $0).lastPathComponent == "recording.wav" } ?? false
        let m4a = capabilities.sourceWav.map { URL(fileURLWithPath: $0).pathExtension.lowercased() == "m4a" } ?? false
        guard capabilities.speakerReviewVersion == 1, capabilities.meetingReviewVersion == 1 || legacyWav,
              !m4a || capabilities.m4aAudioVersion == 1 else {
            diagnostic("Speaker analysis saved. Run make setup to update the helper for interactive review.")
            return true
        }
        diagnostic("Speaker review → \(session.path)")
        return try review(session: session, run: run, home: options.home)
    }

    @discardableResult static func review(session: URL, run: String, home: URL?) throws -> Bool {
        guard let helper = InstalledHooks.fluid() else { throw CaptureError.message("Speaker review needs the installed FluidAudio helper. Run make setup.") }
        var environment = ProcessInfo.processInfo.environment
        if let home { environment["CAPTURE_IT_HOME"] = home.path }
        environment["CAPTURE_IT_REVIEW_QUEUE"] = "1"
        // Keep the dialogue in the foreground process group so the terminal can deliver input and Ctrl-C.
        let pid = try spawn(executable: helper.path, arguments: ["--review", session.path, run],
                            environment: environment, stdout: STDERR_FILENO, stderr: STDERR_FILENO, foreground: true)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 {
            if errno != EINTR { throw CaptureError.message("Could not wait for speaker review") }
        }
        if status == (3 << 8) || status & 0x7f == SIGINT { return false }
        guard status == 0 else {
            throw CaptureError.message("Speaker review stopped. Resume with capture-it speakers and the session path.")
        }
        return true
    }

    static func spawn(executable: String, arguments: [String], environment: [String: String], stdout: Int32, stderr: Int32, foreground: Bool = false) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        func check(_ code: Int32) throws {
            guard code == 0 else { throw CaptureError.message("Cannot launch hook: \(String(cString: strerror(code)))") }
        }
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        if foreground {
            try check(posix_spawn_file_actions_addinherit_np(&actions, STDIN_FILENO))
        } else {
            try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        }
        try check(posix_spawn_file_actions_adddup2(&actions, stdout, STDOUT_FILENO))
        try check(posix_spawn_file_actions_adddup2(&actions, stderr, STDERR_FILENO))
        var defaults: sigset_t = 0
        for number in [SIGINT, SIGTERM, SIGPIPE, SIGXFSZ] { sigaddset(&defaults, number) }
        var mask: sigset_t = 0
        try check(posix_spawnattr_setsigdefault(&attributes, &defaults))
        try check(posix_spawnattr_setsigmask(&attributes, &mask))
        var flags = POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT
        if !foreground {
            try check(posix_spawnattr_setpgroup(&attributes, 0))
            flags |= POSIX_SPAWN_SETPGROUP
        }
        try check(posix_spawnattr_setflags(&attributes, Int16(flags)))
        let argv = ([executable] + arguments).map { strdup($0)! } + [nil]
        let env = environment.sorted(by: { $0.key < $1.key }).map { strdup("\($0.key)=\($0.value)")! } + [nil]
        defer { for pointer in argv + env { free(pointer) } }
        var pid: pid_t = 0
        try argv.withUnsafeBufferPointer { args in
            try env.withUnsafeBufferPointer { vars in
                try check(posix_spawn(&pid, executable, &actions, &attributes, args.baseAddress!, vars.baseAddress!))
            }
        }
        return pid
    }
}
