import Foundation

/// A prefix of complete transcript lines, pinned to one meeting when the user submits.
struct LiveTranscript: Sendable {
    let file: URL
    let bytes: Int

    func answer(question: String, hook: URL, options: HookOptions,
                preview: @Sendable (String) -> Void) async throws -> String {
        let source = try FileHandle(forReadingFrom: file)
        defer { try? source.close() }
        guard let data = try source.read(upToCount: bytes), data.count == bytes,
              let transcript = String(data: data, encoding: .utf8) else {
            throw CaptureError.message("Could not read the current meeting transcript")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("capture-it-query-\(UUID())")
        try privateDirectory(directory)
        defer {
            do { try FileManager.default.removeItem(at: directory) }
            catch { diagnostic("Could not remove temporary question files: \(error)") }
        }
        struct Event: Encodable {
            let version = 1, event = "meeting-question"
            let question: String
            let transcript: String
        }
        let input = directory.appendingPathComponent("input.json")
        try atomicJSON(Event(question: question, transcript: transcript), at: input)
        let output = directory.appendingPathComponent("answer.txt")
        let errors = directory.appendingPathComponent("errors.txt")
        let stdout = try createPrivateFile(output)
        let stderr = try createPrivateFile(errors)
        defer { try? stdout.close(); try? stderr.close() }
        try Task.checkCancellation()
        var environment = ProcessInfo.processInfo.environment
        if let agent = options.agent { environment["CAPTURE_IT_AI"] = agent }
        if let model = options.aiModel { environment["CAPTURE_IT_AI_MODEL"] = model }
        if let url = options.baseURL { environment["CAPTURE_IT_BASE_URL"] = url }
        let reader = try FileHandle(forReadingFrom: output)
        defer { try? reader.close() }
        var received = Data()
        func readOutput() throws {
            guard let next = try reader.read(upToCount: 16_385), !next.isEmpty else { return }
            received.append(next)
            guard received.count <= 16_384 else { throw CaptureError.message("Question hook answer exceeded 16 KB") }
            // A UTF-8 scalar may straddle two writes.
            if let text = String(data: received, encoding: .utf8) { preview(Self.clean(text)) }
        }
        let pid = try HookRunner.spawn(executable: hook.path, arguments: [input.path],
                                       environment: environment,
                                       stdout: stdout.fileDescriptor, stderr: stderr.fileDescriptor)
        let result = try await HookRunner.wait(for: pid, executable: hook, output: directory, timeout: 30,
                                               observe: readOutput, cancelled: { Task.isCancelled })
        try Task.checkCancellation()
        guard result.status == "complete" else {
            let reason = result.message ?? "exit \(result.exitCode.map(String.init) ?? result.status)"
            let detail = try Self.displayText(from: errors, limit: 512)
            throw CaptureError.message("Question hook failed (\(reason)). \(detail)")
        }
        try readOutput()
        let answer = Self.clean(String(decoding: received, as: UTF8.self))
        guard !answer.isEmpty else { throw CaptureError.message("Question hook returned an empty answer") }
        return answer
    }

    private static func displayText(from file: URL, limit: Int) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let bytes = try handle.read(upToCount: limit) ?? Data()
        return clean(String(decoding: bytes, as: UTF8.self))
    }

    private static func clean(_ text: String) -> String {
        text.components(separatedBy: .controlCharacters.subtracting(CharacterSet(charactersIn: "\n")))
            .joined().trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
