import CapturePaths
import AVFoundation
import Foundation

public enum CLI {
    public static let help = """
    capture-it \(captureItVersion) — app audio + microphone, M4A + live local transcript

    Usage:
      capture-it provider [codex|claude|agy|openai|off] [--ai-model MODEL] [--base-url URL] [--home DIR]
      capture-it --ai-help                     # dense operational guide for AI agents
      capture-it NAME_OR_PATTERN [NAME_OR_PATTERN ...] [record options]
      capture-it apps [--json]
      capture-it devices [--json]
      capture-it doctor [--locale en-US] [--json]
      capture-it setup-speech [--locale en-US]   # explicit Apple model download
      capture-it setup-accessibility           # request window-title permission
      capture-it record [NAME_OR_PATTERN ... | --app NAME_OR_PATTERN] [options]
      capture-it transcribe SESSION_DIRECTORY_OR_AUDIO_FILE [--out DIRECTORY] [--locale en-US]
      capture-it hooks SESSION_DIRECTORY [--hook EXECUTABLE ...]
      capture-it enrich SESSION_DIRECTORY [--ai codex|claude|agy|openai] [--run UUID/NNN]

      capture-it people                         # remembered names and sample counts
      capture-it speakers SESSION_DIRECTORY [--list] [--run UUID/NNN]
      capture-it speakers SESSION_DIRECTORY --match [--run UUID/NNN]
      capture-it speakers SESSION_DIRECTORY --listen SPEAKER_ID
      capture-it speakers SESSION_DIRECTORY --assign SPEAKER_ID --name "Joe Smith"

    Naming a speaker saves local voice samples for recognition in future recordings.
    After record or hooks, a foreground terminal plays unmatched voices for naming.
    Type :replay to hear the sample again. Enter skips, :quit finishes, and speakers SESSION resumes. --list prints the IDs.
    Use --home with record, transcribe, hooks, speakers or people.

    Record options:
      --app NAME_OR_PATTERN  Name/bundle substring or quoted * / ? wildcard
                             One match auto-selects; multiple matches prompt
      --home DIRECTORY       Default: ~/Documents/capture-it (or CAPTURE_IT_HOME)
      --out DIRECTORY        Exact session folder; default: HOME/recordings/APPS-YYYY-MM-DD-01
      --format m4a|wav       Saved audio format; default: lossless M4A
      --no-review            Skip the interactive speaker prompts after analysis
      --mic DEVICE_UID       Override app input detection / system-default fallback
      --locale LOCALE        Default: en-US
      --duration SECONDS     Stop automatically; otherwise q or Ctrl-C stops and saves
      --no-transcribe        Record audio without speech recognition
      --no-split             Process the original combined meeting
      --split-on-silence     Split on five-minute quiet gaps without consulting AI
      --no-fluid             Skip automatic FluidAudio speaker labeling
      --ai AGENT             Override the saved provider (codex, claude, agy, openai, off)
      --ai-model MODEL       Override the provider model for this run
      --base-url URL         OpenAI-compatible API base URL (include /v1 if required)
      --no-ai                Skip AI enrichment and keep processing local
      --query-hook EXECUTABLE  Override the executable for on-demand meeting questions
      --hook EXECUTABLE      Run after saved files finalize (repeatable; no shell)
      --hook-timeout SECONDS Per-hook limit; default: 900 with installed FluidAudio, else 300
      --title TITLE          Explicit meeting title; otherwise best-effort AX title

    Hook options also apply to transcribe and hooks. `hooks --transcript DIRECTORY`
    selects a saved transcript directory; otherwise use the session's transcript.

    Final transcript lines are teed to stdout and DIRECTORY/transcript.txt.
    The saved M4A shares the numbered meeting's name. Its channels are selected apps L/R and microphone.
    Capture checkpoints a recovery WAV, then saves lossless M4A when the meeting ends.
    Transcribe also accepts M4A/WAV/MP3/AIFF/CAF files with one, two or three channels.
    One mono downmix feeds a single live transcription stream.
    Audio, transcript file and stdout workers run independently with bounded queues.
    Status and errors go to stderr. Capture/speech never upload audio.
    After make setup, the installed FluidAudio hook runs locally after saving.
    First Ctrl-C saves audio, finishes speech, then labels; Ctrl-C again skips/cancels.
    In a terminal, n starts a new meeting recording; q saves and quits. Neither key needs Enter.
    Press ? to type a question. Enter sends current transcript text to the question hook. Esc cancels.
    Repeated q never cancels finishing work. Escape has no stop action.
    FluidAudio runs before explicit hooks unless you place it explicitly yourself.
    Installed AI enrichment sends transcript text to the selected provider.
    First interactive use saves a provider choice. --no-ai keeps built-in processing local.
    The splitter runs before speaker analysis. Recovered meetings appear under SESSION/meetings/.
    CAPTURE_IT_AGENT_BIN overrides the AI executable. No audio is attached.
    Explicit hooks run your code and may use remote agents.
    Exit: 0 complete, 1 recording/usage failure, 2 saved audio/partial transcript or output.
    """

    public static func run(_ arguments: [String]) async throws -> Int32 {
        guard let first = arguments.first else {
            _ = try AISettings.resolve(home: nil, provider: nil, model: nil, baseURL: nil, prompt: true)
            print(help); return 0
        }
        if arguments.contains("--ai-help") { print(aiHelp); return 0 }
        if first == "--help" || first == "-h" || arguments.dropFirst().contains("--help") { print(help); return 0 }
        if first == "--version" { print(captureItVersion); return 0 }
        let commands: Set<String> = ["provider", "apps", "devices", "doctor", "setup-speech", "setup-accessibility", "record", "transcribe", "hooks", "enrich", "speakers", "people"]
        let command = commands.contains(first) ? first : "record"
        let args = try Arguments(commands.contains(first) ? Array(arguments.dropFirst()) : arguments)
        if args.values["--home"] == "" { throw CaptureError.message("--home needs a directory") }
        let home = args.values["--home"].map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
        switch command {
        case "provider":
            try args.validate(allowed: ["--base-url", "--ai-model", "--home"], positionals: 0...1)
            if let kind = args.positionals.first {
                let selected = AISettings(provider: kind, model: args.values["--ai-model"], baseURL: args.values["--base-url"])
                try selected.save(home: home)
                diagnostic("Saved provider to \(AISettings.file(home: home).path)")
            } else if args.values["--ai-model"] != nil || args.values["--base-url"] != nil {
                throw CaptureError.message("Specify the provider to configure")
            }
            let selected = try AISettings.load(home: home) ?? AISettings(provider: "codex")
            try json(AISettings(provider: selected.provider, model: selected.model ?? AISettings.models[selected.provider], baseURL: selected.baseURL))
        case "setup-accessibility":
            try args.validate(allowed: [])
            if MeetingObserver.requestPermission() { diagnostic("Accessibility is ready for selected-app window titles") }
            else {
                diagnostic("Allow this terminal/CLI under System Settings → Privacy & Security → Accessibility, then rerun doctor. Audio capture works without it.")
                return 2
            }
        case "setup-speech":
            try args.validate(allowed: ["--locale"])
            diagnostic("Installing on-device language assets from Apple; no audio is uploaded")
            try await LocalSpeech.install(locale: args.values["--locale"] ?? "en-US")
            diagnostic("Local speech assets are ready")
        case "apps":
            try args.validate(allowed: ["--json"])
            let apps = try Hardware.apps()
            if args.flags.contains("--json") { try json(apps) }
            else { for app in apps { print("\(app.bundleID)\tpid=\(app.pid)\t\(app.playing ? "playing" : "idle")\t\(app.name)") } }
        case "devices":
            try args.validate(allowed: ["--json"])
            let devices = try Hardware.devices()
            if args.flags.contains("--json") { try json(devices) }
            else { for device in devices { print("\(device.uid)\t\(device.isDefault ? "default" : "")\t\(device.name)") } }
        case "doctor":
            try args.validate(allowed: ["--json", "--locale", "--home"])
            let selected = try AISettings.resolve(home: home, provider: nil, model: nil, baseURL: nil, prompt: false)
            let speech = await LocalSpeech.status(locale: args.values["--locale"] ?? "en-US")
            let screenRecordingGranted = ScreenCaptureAccess.screenRecordingGranted
            if args.flags.contains("--json") {
                struct Report: Encodable {
                    let available: Bool; let locale: String; let assets: String; let ready: Bool
                    let accessibilityTrusted: Bool
                    let screenRecordingGranted: Bool
                    let fluidHook: String?
                    let aiHook: String?
                    let aiAgent: String
                    let aiModel: String
                }
                try json(Report(available: speech.available, locale: speech.locale, assets: speech.assets,
                                ready: speech.ready, accessibilityTrusted: MeetingObserver.isTrusted,
                                screenRecordingGranted: screenRecordingGranted,
                                fluidHook: InstalledHooks.fluid()?.path, aiHook: InstalledHooks.availableAI()?.path,
                                aiAgent: selected.provider,
                                aiModel: selected.model ?? ""))
            }
            else {
                print("macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)")
                print("Microphone permission: \(AVCaptureDevice.authorizationStatus(for: .audio).rawValue)")
                print("Screen Recording permission for this launch: \(screenRecordingGranted ? "granted" : "not granted")")
                print("On-device speech: \(speech.ready ? "ready" : speech.assets) (\(speech.locale))")
                print("Automatic model downloads: disabled; run setup-speech to explicitly install assets")
                print("Accessibility for window titles: \(MeetingObserver.isTrusted ? "ready" : "not granted; run setup-accessibility or use --title")")
                print("AI enrichment: \(InstalledHooks.availableAI().map { _ in "installed; \(selected.provider) \(selected.model ?? "") (--no-ai to skip)" } ?? "not installed; run make install")")
                print("FluidAudio: \(InstalledHooks.fluid().map { "installed at \($0.path); runs after saving (--no-fluid to skip)" } ?? "not installed; run make setup")")
            }
        case "people", "speakers":
            let helperArguments: [String]
            if command == "people" {
                try args.validate(allowed: ["--home"])
                helperArguments = ["--people"]
            } else {
                try args.validate(allowed: ["--home", "--run", "--list", "--match", "--listen", "--assign", "--name"], positionals: 1...1)
                let assign = args.values["--assign"]
                let listen = args.values["--listen"]
                let matching = args.flags.contains("--match")
                guard (assign == nil) == (args.values["--name"] == nil), assign == nil || listen == nil,
                      assign != "", listen != "", !(args.flags.contains("--list") && (assign != nil || listen != nil || matching)),
                      !(matching && (assign != nil || listen != nil)) else {
                    throw CaptureError.message("Use --list, --match, --listen ID or --assign ID --name NAME separately")
                }
                if assign == nil, listen == nil, !args.flags.contains("--list"), !matching, HookRunner.foregroundTerminal {
                    // Keep the parent alive when Ctrl-C ends the foreground dialogue.
                    let stop = StopSignal()
                    defer { withExtendedLifetime(stop) {} }
                    try HookRunner.review(session: URL(fileURLWithPath: args.positionals[0]), run: args.values["--run"] ?? "", home: home)
                    return 0
                }
                if matching { helperArguments = ["--match", args.positionals[0], args.values["--run"] ?? ""] }
                else {
                    helperArguments = ["--speakers", args.positionals[0], args.values["--run"] ?? "",
                                       assign ?? listen ?? ""] + (args.values["--name"].map { [$0] } ?? [])
                }
            }
            guard let helper = InstalledHooks.fluid() else {
                throw CaptureError.message("Speaker review needs the installed capture-it-fluid helper. Run make setup.")
            }
            let process = Process()
            process.executableURL = helper
            process.arguments = helperArguments
            if let home {
                var environment = ProcessInfo.processInfo.environment
                environment["CAPTURE_IT_HOME"] = home.path
                process.environment = environment
            }
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        case "record":
            try args.validate(allowed: ["--format", "--home", "--no-review", "--app", "--out", "--mic", "--locale", "--duration", "--no-transcribe", "--no-split", "--split-on-silence", "--no-fluid", "--base-url", "--ai", "--ai-model", "--no-ai", "--hook", "--hook-timeout", "--query-hook", "--title"], positionals: 0...Int.max)
            let hooks = try args.hookOptions(home: home)
            guard let container = RecordingContainer(rawValue: args.values["--format"] ?? "m4a") else {
                throw CaptureError.message("--format must be m4a or wav")
            }
            if let title = args.values["--title"], MeetingTitlePolicy.clean(title).isEmpty { throw CaptureError.message("--title must not be empty") }
            guard args.values["--app"] == nil || args.positionals.isEmpty else { throw CaptureError.message("Use either a positional app name or --app, not both") }
            let queries = args.values["--app"].map { [$0] } ?? args.positionals
            guard !queries.isEmpty else { throw CaptureError.message("Choose an app: capture-it teams, or capture-it record --app NAME") }
            var duration: Double?
            if let raw = args.values["--duration"] {
                guard let value = Double(raw), value.isFinite, value > 0 else { throw CaptureError.message("--duration must be a positive finite number") }
                duration = value
            }
            var targets: [AppChoice] = []
            var stems: [String] = []
            for query in queries {
                let target = try await AppSelection.resolve(query)
                if !targets.contains(where: { $0.bundleID == target.bundleID }) {
                    targets.append(target)
                    stems.append(CaptureDefaults.stem(query, fallback: target.name))
                }
            }
            let exact = args.values["--out"].map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
            var options = RecordOptions(app: targets[0].bundleID, output: exact ?? CaptureHome(override: home).recordings,
                                        microphone: args.values["--mic"], locale: args.values["--locale"] ?? "en-US",
                                        transcribe: !args.flags.contains("--no-transcribe"), duration: duration,
                                        processID: targets[0].pid, hooks: hooks, title: args.values["--title"])
            if let path = args.values["--query-hook"] {
                options.queryHook = URL(fileURLWithPath: path).standardizedFileURL
            } else if hooks.agent != "off" {
                options.queryHook = InstalledHooks.availableAI()
            }
            options.container = container
            options.targets = targets
            options.meetingStem = stems.joined(separator: "-")
            options.numberFirstMeeting = exact == nil
            return try await Sessions.record(options)
        case "transcribe":
            try args.validate(allowed: ["--home", "--out", "--locale", "--no-review", "--no-split", "--split-on-silence", "--no-fluid", "--base-url", "--ai", "--ai-model", "--no-ai", "--hook", "--hook-timeout"], positionals: 1...1)
            let hooks = try args.hookOptions(home: home)
            return try await Sessions.transcribe(session: URL(fileURLWithPath: args.positionals[0]), output: args.values["--out"].map { URL(fileURLWithPath: $0) }, locale: args.values["--locale"] ?? "en-US", hooks: hooks)
        case "hooks", "enrich":
            try args.validate(allowed: ["--home", "--no-review", "--base-url", "--ai", "--ai-model", "--no-ai", "--hook", "--hook-timeout", "--transcript", "--no-split", "--split-on-silence", "--no-fluid", "--run"], positionals: 1...1)
            var hooks = try args.hookOptions(home: home, required: true, enrich: command == "enrich")
            if command == "enrich" {
                guard args.values["--transcript"] == nil else { throw CaptureError.message("Use hooks --transcript to analyze a replacement transcript before enrichment") }
                if let run = args.values["--run"] {
                    hooks.speakerRun = try HookRunner.selectSpeakerRun(session: URL(fileURLWithPath: args.positionals[0]), run: run)
                }
            } else if args.values["--run"] != nil { throw CaptureError.message("--run is for enrich or speakers") }
            let stop = StopSignal()
            stop.state.beginDraining()
            let session = URL(fileURLWithPath: args.positionals[0])
            let run = try await HookRunner.run(session: session, transcriptDirectory: args.values["--transcript"].map { URL(fileURLWithPath: $0) }, options: hooks, shutdown: stop.state)
            try run.review(options: hooks, shutdown: stop.state)
            return run.complete ? 0 : 2
        default: throw CaptureError.message("Unknown command \(command). Run capture-it --help.")
        }
        return 0
    }

    private static func json<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: try encoder.encode(value), as: UTF8.self))
    }
}

private struct Arguments {
    var values: [String: String] = [:]
    var flags: Set<String> = []
    var positionals: [String] = []
    var hooks: [String] = []
    init(_ arguments: [String]) throws {
        var index = 0
        while index < arguments.count {
            let value = arguments[index]
            if value.hasPrefix("--") {
                if value == "--hook" {
                    index += 1
                    guard index < arguments.count, !arguments[index].hasPrefix("--") else { throw CaptureError.message("Missing value for --hook") }
                    hooks.append(arguments[index]); index += 1; continue
                }
                guard values[value] == nil, !flags.contains(value) else { throw CaptureError.message("Repeated option \(value)") }
                if value == "--json" || value == "--no-transcribe" || value == "--no-fluid" || value == "--no-split" || value == "--split-on-silence" || value == "--list" || value == "--match" || value == "--no-review" || value == "--no-ai" { flags.insert(value) }
                else {
                    index += 1
                    guard index < arguments.count, !arguments[index].hasPrefix("--") else { throw CaptureError.message("Missing value for \(value)") }
                    values[value] = arguments[index]
                }
            } else { positionals.append(value) }
            index += 1
        }
    }
    func validate(allowed: Set<String>, positionals count: ClosedRange<Int> = 0...0) throws {
        let supplied = Set(values.keys).union(flags).union(hooks.isEmpty ? [] : ["--hook"])
        guard supplied.isSubset(of: allowed) else { throw CaptureError.message("Unsupported option: \(supplied.subtracting(allowed).sorted().joined(separator: ", "))") }
        guard count.contains(positionals.count) else { throw CaptureError.message("Expected \(count) positional argument(s). Run capture-it --help.") }
    }

    func hookOptions(home: URL?, required: Bool = false, enrich: Bool = false) throws -> HookOptions {
        var executables = hooks.map { URL(fileURLWithPath: $0).standardizedFileURL }
        let fluid = flags.contains("--no-fluid") || enrich ? nil : InstalledHooks.fluid()
        if let fluid, !executables.contains(where: { $0.resolvingSymlinksInPath() == fluid.resolvingSymlinksInPath() }) {
            executables.insert(fluid, at: 0)
        }
        guard !(flags.contains("--no-ai") && (values["--ai"] != nil || values["--ai-model"] != nil)) else {
            throw CaptureError.message("Use --ai or --no-ai, not both")
        }
        let settings = try AISettings.resolve(home: home, provider: flags.contains("--no-ai") ? "off" : values["--ai"],
                                              model: values["--ai-model"], baseURL: values["--base-url"], prompt: true)
        let agent = settings.provider
        let explicitlySelected = enrich || values["--ai"] != nil || values["--ai-model"] != nil
            || ProcessInfo.processInfo.environment["CAPTURE_IT_AI"] != nil
            || FileManager.default.fileExists(atPath: AISettings.file(home: home).path)
        let helper = explicitlySelected ? InstalledHooks.availableAI() : InstalledHooks.ai()
        let ai = agent == "off" ? nil : helper
        if enrich && agent == "off" { throw CaptureError.message("enrich requires an enabled AI. Choose a provider with capture-it provider") }
        if agent != "off", (enrich || values["--ai"] != nil || values["--ai-model"] != nil), ai == nil {
            throw CaptureError.message("AI processing needs the capture-it-ai helper. Run make install.")
        }
        if let ai, !executables.contains(ai) {
            let position = fluid.flatMap { target in executables.firstIndex { $0.resolvingSymlinksInPath() == target.resolvingSymlinksInPath() } }.map { $0 + 1 } ?? 0
            executables.insert(ai, at: position)
        }
        let silenceOnly = flags.contains("--split-on-silence")
        if silenceOnly && (flags.contains("--no-split") || values["--run"] != nil) {
            throw CaptureError.message("--split-on-silence conflicts with --no-split and --run")
        }
        if silenceOnly && InstalledHooks.splitter() == nil { throw CaptureError.message("Missing capture-it-split helper. Run make install.") }
        if let splitter = InstalledHooks.splitter(), !flags.contains("--no-split"), values["--run"] == nil,
           silenceOnly || (agent != "off" && (explicitlySelected || InstalledHooks.ai() != nil)),
           !executables.contains(where: { $0.resolvingSymlinksInPath() == splitter.resolvingSymlinksInPath() }) {
            executables.insert(splitter, at: 0)
        }
        if required || values["--hook-timeout"] != nil {
            guard !executables.isEmpty else { throw CaptureError.message("Install FluidAudio with make setup, or supply --hook EXECUTABLE") }
        }
        let raw = values["--hook-timeout"] ?? (fluid == nil ? "300" : "900")
        guard let timeout = Double(raw) else { throw CaptureError.message("--hook-timeout must be a positive finite number") }
        var options = HookOptions(executables: executables, timeout: timeout)
        options.reuseSpeakerAnalysis = enrich
        options.silenceOnly = silenceOnly
        options.usePublishedParts = !flags.contains("--no-split")
        options.home = home
        options.agent = agent
        options.aiModel = settings.model
        options.baseURL = settings.baseURL
        options.promptForSpeakers = !flags.contains("--no-review")
        try options.validate()
        return options
    }
}
