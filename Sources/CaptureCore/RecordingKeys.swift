import Darwin
import Foundation

/// A scroll region keeps the last row available for controls while transcript lines continue above it.
private final class RecordingFooter: @unchecked Sendable {
    private var rows = 0
    private var columns = 0
    private let enabled = isatty(STDERR_FILENO) == 1 && ProcessInfo.processInfo.environment["TERM"] != "dumb"
    let controls: String
    private var lastLabel = ""
    private var lastPreview = ""
    private var answerRows = 0

    init(canAsk: Bool) {
        controls = "[q] Quit   [n] New meeting" + (canAsk ? "   [?] Ask" : "")
    }

    func refresh(question: [UInt8]?, preview: String) {
        guard enabled else { return }
        var window = winsize()
        guard ioctl(STDERR_FILENO, TIOCGWINSZ, &window) == 0 else { return }
        let height = Int(window.ws_row), width = Int(window.ws_col)
        guard height > 2, width > 2 else { stop(); return }
        let label = question.map { "Ask> " + String(String(decoding: $0, as: UTF8.self).suffix(max(1, width - 7))) } ?? controls
        if height == rows && width == columns && label == lastLabel && preview == lastPreview { return }
        let available = min(6, height / 3)
        var lines: [String] = []
        for line in preview.split(separator: "\n") {
            var remaining = line
            while !remaining.isEmpty {
                let part = remaining.prefix(width - 1)
                lines.append(String(part))
                remaining = remaining.dropFirst(part.count)
            }
        }
        let visible = lines.suffix(available)
        let panel = (Array(visible) + [String(label.prefix(width - 1))]).joined(separator: "\r\n")
        let top = height - visible.count
        if height == rows && width == columns && answerRows == visible.count {
            write("\u{1B}7\u{1B}[\(top);1H\u{1B}[J\(panel)\u{1B}8")
        } else {
            write("\u{1B}[1;\(top - 1)r\u{1B}[\(top);1H\u{1B}[J\(panel)\u{1B}[\(top - 1);1H\n")
        }
        rows = height; columns = width; answerRows = visible.count; lastLabel = label; lastPreview = preview
    }

    func stop() {
        if rows > 0 { write("\u{1B}[r\u{1B}[\(rows - answerRows);1H\u{1B}[J"); rows = 0 }
    }

    private func write(_ text: String) {
        Data(text.utf8).withUnsafeBytes { _ = Darwin.write(STDERR_FILENO, $0.baseAddress!, $0.count) }
    }
}

/// Keyboard control runs independently of capture and processing.
final class RecordingKeys: @unchecked Sendable {
    private let queue = DispatchQueue(label: "capture-it.recording-keys", qos: .userInitiated)
    private let timer: DispatchSourceTimer
    private let descriptor: Int32
    private var original: termios
    private var active = true

    private let footer: RecordingFooter
    var controls: String { footer.controls }
    private let hook: URL?
    private let options: HookOptions
    private let shutdown: ShutdownState
    private let nextMeeting: @Sendable () -> Void
    // Only the keyboard queue mutates the editor, current transcript and running task.
    private var transcript: TranscriptTee?
    private enum Escape { case none, pending, sequence }
    private var escape = Escape.none
    private var question: [UInt8]?
    private var query: Task<Void, Never>?
    private var generation = 0
    private var draftGeneration = 0
    private var preview = ""

    init?(shutdown: ShutdownState, hook: URL?, options: HookOptions, transcript: TranscriptTee?, nextMeeting: @escaping @Sendable () -> Void) {
        guard isatty(STDIN_FILENO) == 1, tcgetpgrp(STDIN_FILENO) == getpgrp() else { return nil }
        // A separate open keeps stdin's file flags and buffered picker input intact.
        let fd = open("/dev/tty", O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { diagnostic("Keyboard stop unavailable; use Ctrl-C"); return nil }
        var saved = termios()
        guard tcgetattr(fd, &saved) == 0 else {
            close(fd); diagnostic("Cannot read terminal settings; use Ctrl-C"); return nil
        }
        var mode = saved
        mode.c_lflag &= ~tcflag_t(ICANON | ECHO) // Preserve ISIG and Ctrl-C delivery.
        withUnsafeMutableBytes(of: &mode.c_cc) { bytes in
            bytes[Int(VMIN)] = 1; bytes[Int(VTIME)] = 0
        }
        guard tcsetattr(fd, TCSANOW, &mode) == 0 else {
            close(fd); diagnostic("Cannot enable keyboard stop; use Ctrl-C"); return nil
        }
        self.shutdown = shutdown; self.nextMeeting = nextMeeting
        self.options = options; self.hook = hook; self.transcript = transcript
        footer = RecordingFooter(canAsk: hook != nil)
        descriptor = fd; original = saved
        let source = DispatchSource.makeTimerSource(queue: queue)
        timer = source
        timer.schedule(deadline: .now(), repeating: .milliseconds(50))
        timer.setEventHandler { [weak self] in self?.readKeys() }
        timer.resume()
    }

    private func readKeys() {
        var bytes = [UInt8](repeating: 0, count: 256)
        let count = bytes.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress!, $0.count) }
        if count > 0 {
            for byte in bytes.prefix(count) where !shutdown.requested { handle(byte) }
        } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
            diagnostic("Keyboard input unavailable; use Ctrl-C to stop recording")
            timer.setEventHandler {}; timer.cancel()
        }
        if count <= 0 && escape == .pending { question = nil; escape = .none }
        footer.refresh(question: question, preview: preview)
    }

    private func handle(_ byte: UInt8) {
        // Arrow/function keys begin with Esc. Keep subsequent question text in the editor.
        switch escape {
        case .sequence:
            if (64...126).contains(byte) { escape = .none }
            return
        case .pending:
            if byte == 91 || byte == 79 { escape = .sequence; return }
            question = nil
            escape = .none
        case .none: break
        }
        guard let draft = question else {
            switch byte {
            case 113: shutdown.beginDraining()
            case 110: nextMeeting()
            case 63:
                question = []
                draftGeneration = generation
                diagnostic("Ask the current meeting. Enter submits, Esc cancels.")
            default: break
            }
            return
        }
        switch byte {
        case 27: escape = .pending
        case 8, 127:
            var text = String(decoding: draft, as: UTF8.self)
            if !text.isEmpty { text.removeLast() }
            question = Array(text.utf8)
        case 10, 13:
            let text = String(decoding: draft, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            question = nil
            if draftGeneration != generation { diagnostic("Meeting changed. Press ? to ask about the new meeting.") }
            else if !text.isEmpty { submit(text) }
        case 32...126, 128...255:
            if draft.count < 4096 { question?.append(byte) }
        default: break
        }
    }

    private func submit(_ text: String) {
        guard let hook else { diagnostic("Meeting questions need an enabled AI provider or --query-hook EXECUTABLE"); return }
        guard query == nil else { diagnostic("A meeting question is already running"); return }
        guard let snapshot = transcript?.querySnapshot, snapshot.bytes > 0 else {
            diagnostic("No finalized speech yet in this meeting. Ask again after a transcript line appears.")
            return
        }
        let submitted = generation
        preview = ""
        diagnostic("Asking about this meeting…")
        query = Task.detached(priority: .userInitiated) { [self] in
            let message: String
            let succeeded: Bool
            do {
                message = try await snapshot.answer(question: text, hook: hook, options: options) { partial in
                    self.queue.async {
                        guard self.generation == submitted && !self.shutdown.requested else { return }
                        if isatty(STDERR_FILENO) != 1 || ProcessInfo.processInfo.environment["TERM"] == "dumb" {
                            let suffix = partial.dropFirst(self.preview.count)
                            if !suffix.isEmpty { FileHandle.standardError.write(Data(suffix.utf8)) }
                        }
                        self.preview = partial
                        self.footer.refresh(question: self.question, preview: partial)
                    }
                }
                succeeded = true
            } catch { message = String(describing: error); succeeded = false }
            queue.async { [self] in
                if submitted == generation && !shutdown.requested {
                    if isatty(STDERR_FILENO) == 1 || message != preview { diagnostic(message) }
                    else { FileHandle.standardError.write(Data("\n".utf8)) }
                    if succeeded { diagnostic("Question complete.") }
                    else { preview = ""; footer.refresh(question: question, preview: preview) }
                }
                query = nil
            }
        }
    }

    func changeMeeting(to transcript: TranscriptTee?) {
        queue.sync {
            generation += 1
            self.transcript = transcript
            preview = ""
            query?.cancel()
        }
    }

    func finishQueries() async {
        let pending = queue.sync { query }
        await pending?.value
    }

    func stop() {
        // The read is nonblocking. Serialize restoration before CLI.run returns
        // and main calls exit; an asynchronous cancel handler alone is too late.
        queue.sync {
            guard active else { return }
            active = false
            timer.setEventHandler {}
            timer.cancel()
            if tcgetpgrp(descriptor) == getpgrp(), tcsetattr(descriptor, TCSANOW, &original) != 0 {
                diagnostic("Cannot restore terminal settings: \(String(cString: strerror(errno)))")
            }
            footer.stop()
            close(descriptor)
        }
    }

    deinit { stop() }
}
