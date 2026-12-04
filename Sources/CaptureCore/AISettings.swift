import CapturePaths
import Foundation

/// User selection shared by recording, live questions, and saved-session processing.
struct AISettings: Codable, Sendable {
    var provider: String
    var model: String?
    var baseURL: String?

    static let models = ["codex": "gpt-6.2-sol", "claude": "haiku", "agy": "gemini-4-hydrogen-low"]

    static func file(home: URL?) -> URL {
        CaptureHome(override: home).root.appendingPathComponent("config.json")
    }

    static func load(home: URL?) throws -> Self? {
        let url = file(home: home)
        do { return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        catch { throw CaptureError.message("Cannot read AI settings at \(url.path): \(error.localizedDescription)") }
    }

    func validated() throws -> Self {
        guard Self.models[provider] != nil || ["openai", "off"].contains(provider) else {
            throw CaptureError.message("Choose codex, claude, agy, openai or off")
        }
        if let model, model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw CaptureError.message("--ai-model must not be empty")
        }
        if provider == "openai" {
            guard let baseURL, let url = URLComponents(string: baseURL),
                  ["https", "http"].contains(url.scheme?.lowercased()), let host = url.host, !host.isEmpty,
                  url.user == nil, url.password == nil, url.query == nil, url.fragment == nil, model != nil else {
                throw CaptureError.message("OpenAI-compatible endpoints need --base-url http(s)://HOST/v1 and --ai-model MODEL. Supply credentials via CAPTURE_IT_API_KEY.")
            }
        } else if baseURL != nil { throw CaptureError.message("--base-url applies to the openai provider") }
        return self
    }

    func save(home: URL?) throws {
        let url = Self.file(home: home)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try atomicJSON(try validated(), at: url)
    }

    static func choose(home: URL?) throws -> Self {
        diagnostic("Choose a provider for live questions and saved transcript enrichment. Selected providers receive transcript text. Enter codex, claude, agy, openai (compatible endpoint), or off:")
        guard let line = readLine() else { throw CaptureError.message("Provider selection cancelled") }
        let provider = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var selection = AISettings(provider: provider)
        if provider == "openai" {
            diagnostic("OpenAI-compatible base URL (including /v1 if required):")
            selection.baseURL = readLine()
            diagnostic("Model identifier served by that endpoint:")
            selection.model = readLine()
        }
        try selection.save(home: home)
        return selection
    }

    static func resolve(home: URL?, provider: String?, model: String?, baseURL: String?, prompt: Bool) throws -> Self {
        let env = ProcessInfo.processInfo.environment
        let override = provider ?? env["CAPTURE_IT_AI"]
        if override == "off" { return AISettings(provider: "off") }
        var saved = try load(home: home)
        if saved == nil && override == nil && prompt && HookRunner.foregroundTerminal {
            saved = try choose(home: home)
        }
        let kind = override ?? saved?.provider ?? "codex"
        let matching = saved?.provider == kind ? saved : nil
        let chosenModel = model ?? env["CAPTURE_IT_AI_MODEL"] ?? matching?.model ?? models[kind]
        let endpoint = baseURL ?? (kind == "openai" ? env["CAPTURE_IT_BASE_URL"] ?? matching?.baseURL : nil)
        return try AISettings(provider: kind, model: chosenModel, baseURL: endpoint).validated()
    }
}
