import Accelerate
import AVFoundation
import CryptoKit
import Darwin
import Foundation

/// Publishes complete, independently playable sessions at transcript-backed recording boundaries.
enum MeetingSplitter {
    private struct Boundary: Decodable { let start: Double; let quote: String }
    private struct Report: Decodable { let version: Int; let boundaries: [Boundary] }
    private struct Plan: Codable, Equatable {
        let version: Int
        let file: String
        let audioModified: Date
        let transcriptSHA256: String
        let frames: [Int64]
    }
    private struct Origin: Encodable {
        let sourceSession = "../.."
        let sourceFile: String
        let startFrame: Int64
        let endFrame: Int64
    }
    private struct Summary: Codable {
        let complete: Bool
        let segmentCount: Int
        let segmentsFile: String
    }

    /// Seconds of locally verified quiet before a transcript phrase. Keys are zero-based phrase indices.
    static func quietGaps(in event: HookEvent, cancelled: () -> Bool) throws -> [Int: Double] {
        guard event.recordingStatus == "complete", event.transcriptComplete == true,
              let segments = event.segments else { return [:] }
        let decoder = JSONDecoder()
        let lines = try Data(contentsOf: URL(fileURLWithPath: segments)).split(separator: 10)
        let minimum: Double = 300
        var previousEnd: Double?
        var candidates: [(index: Int, start: Double, end: Double)] = []
        for (index, line) in lines.enumerated() {
            let phrase = try decoder.decode(Segment.self, from: line)
            if let previousEnd, phrase.start - previousEnd >= minimum {
                candidates.append((index, previousEnd, phrase.start))
            }
            previousEnd = max(previousEnd ?? 0, phrase.start + phrase.duration)
        }
        guard !candidates.isEmpty else { return [:] }
        let manifest = try decoder.decode(Manifest.self, from: Data(contentsOf: URL(fileURLWithPath: event.sessionManifest)))
        guard let chunk = manifest.chunks.first else { throw CaptureError.message("Missing audio chunk for silence detection") }
        let audio = try AVAudioFile(forReading: URL(fileURLWithPath: event.wav), commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = audio.processingFormat
        let rate = format.sampleRate
        guard let capacity = AVAudioFrameCount(exactly: rate.rounded()), capacity > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity),
              let channels = buffer.floatChannelData else { throw CaptureError.message("Cannot allocate silence detection buffer") }
        var gaps: [Int: Double] = [:]
        for gap in candidates {
            guard let start = Int64(exactly: ((gap.start - chunk.start) * rate).rounded()),
                  let end = Int64(exactly: ((gap.end - chunk.start) * rate).rounded()),
                  start >= 0, end > start, end <= audio.length else { continue }
            audio.framePosition = start
            var quietFrames: Int64 = 0
            while audio.framePosition < end {
                if cancelled() { throw CaptureError.message("Silence detection cancelled") }
                try audio.read(into: buffer, frameCount: AVAudioFrameCount(min(Int64(capacity), end - audio.framePosition)))
                guard buffer.frameLength > 0 else { throw CaptureError.message("Unexpected end of audio during silence detection") }
                // Require quiet on every channel, including the microphone. RMS 0.005 is about -46 dBFS.
                let quiet = (0..<Int(format.channelCount)).allSatisfy { channel in
                    var rms: Float = 0
                    vDSP_rmsqv(channels[channel], 1, &rms, vDSP_Length(buffer.frameLength))
                    return rms <= 0.005
                }
                if quiet { quietFrames += Int64(buffer.frameLength) }
            }
            if Double(quietFrames) >= 0.95 * Double(end - start) {
                gaps[gap.index] = Double(end - start) / rate
            }
        }
        return gaps
    }

    /// Reuse only a published split of the same audio and transcript, including sets from older versions.
    static func publishedParts(session: URL, input: HookEvent) throws -> [URL] {
        let destination = session.appendingPathComponent("meetings")
        let marker = destination.appendingPathComponent("split.json")
        guard FileManager.default.fileExists(atPath: marker.path) else { return [] }
        let plan = try JSONDecoder().decode(Plan.self, from: Data(contentsOf: marker))
        let file = URL(fileURLWithPath: input.wav)
        guard plan.version == 1, input.recordingStatus == "complete", input.transcriptComplete == true,
              let segments = input.segments, plan.file == file.lastPathComponent,
              plan.audioModified == (try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate),
              plan.transcriptSHA256 == (try transcriptHash(Data(contentsOf: URL(fileURLWithPath: segments)))),
              plan.frames.count >= 3, plan.frames.first == 0,
              plan.frames.last == (try AVAudioFile(forReading: file)).length,
              zip(plan.frames, plan.frames.dropFirst()).allSatisfy(<) else {
            throw CaptureError.message("Existing split does not match the current recording and transcript at \(destination.path)")
        }
        return try checkedParts(plan, at: destination)
    }

    private static func transcriptHash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func checkedParts(_ plan: Plan, at destination: URL) throws -> [URL] {
        try (1..<plan.frames.count).map { index in
            let part = destination.appendingPathComponent(String(format: "%02d", index))
            let saved = try HookEvent.load(session: part, transcriptDirectory: nil)
            guard saved.transcriptComplete == true, saved.transcript != nil, saved.segments != nil,
                  FileManager.default.fileExists(atPath: part.appendingPathComponent("split-source.json").path) else {
                throw CaptureError.message("Existing split is incomplete at \(part.path)")
            }
            return part
        }
    }

    @discardableResult static func apply(session: URL, transcriptDirectory: URL?, report: URL,
                                         cancelled: () -> Bool = { false }) throws -> [URL] {
        let fm = FileManager.default
        if fm.fileExists(atPath: session.appendingPathComponent("split-source.json").path) { return [] }
        let decoder = JSONDecoder()
        let proposal = try decoder.decode(Report.self, from: Data(contentsOf: report))
        guard proposal.version == 1 else { throw CaptureError.message("Unsupported meeting boundaries version") }
        guard !proposal.boundaries.isEmpty else { return [] }
        let event = try HookEvent.load(session: session, transcriptDirectory: transcriptDirectory)
        guard event.recordingStatus == "complete", event.transcriptComplete == true, let segments = event.segments else {
            throw CaptureError.message("Meeting splits require complete audio and a finalized timestamped transcript")
        }
        let source = URL(fileURLWithPath: event.wav)
        let original = try decoder.decode(Manifest.self, from: Data(contentsOf: URL(fileURLWithPath: event.sessionManifest)))
        let chunk = original.chunks[0] // Validated by HookEvent.load.
        let audio = try AVAudioFile(forReading: source, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard audio.processingFormat.sampleRate == chunk.sampleRate, Int(audio.processingFormat.channelCount) == chunk.channels,
              chunk.source == .recording, chunk.start.isFinite else {
            throw CaptureError.message("Source audio differs from the meeting manifest")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: segments))
        let phrases = try data.split(separator: 10).map { try decoder.decode(Segment.self, from: $0) }
        guard phrases.allSatisfy({ $0.start.isFinite && $0.duration.isFinite && $0.duration >= 0 }),
              zip(phrases, phrases.dropFirst()).allSatisfy({ $0.start <= $1.start }) else {
            throw CaptureError.message("Meeting splits require chronological transcript phrases")
        }
        var frameCuts: [Int64] = [0], phraseCuts: [Int] = [0]
        for boundary in proposal.boundaries {
            guard !boundary.quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let index = phrases.firstIndex(where: { $0.start == boundary.start && $0.text.contains(boundary.quote) }),
                  index > phraseCuts.last!,
                  let frame = Int64(exactly: ((boundary.start - chunk.start) * chunk.sampleRate).rounded()),
                  frame > frameCuts.last!, frame < chunk.frames else {
                throw CaptureError.message("Meeting boundary must cite a later transcript phrase inside the recording")
            }
            phraseCuts.append(index)
            frameCuts.append(frame)
        }
        frameCuts.append(chunk.frames)
        phraseCuts.append(phrases.count)
        guard let modified = try source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else {
            throw CaptureError.message("Cannot identify source audio for meeting split")
        }
        let hash = transcriptHash(data)
        let plan = Plan(version: 1, file: chunk.file, audioModified: modified, transcriptSHA256: hash, frames: frameCuts)
        let destination = session.appendingPathComponent("meetings")
        func existing() throws -> [URL] {
            let stored = try decoder.decode(Plan.self, from: Data(contentsOf: destination.appendingPathComponent("split.json")))
            guard stored == plan else { throw CaptureError.message("A different split already exists at \(destination.path)") }
            return try checkedParts(plan, at: destination)
        }
        if fm.fileExists(atPath: destination.path) { return try existing() }
        let staging = session.appendingPathComponent(".splitting-\(UUID())")
        try privateDirectory(staging)
        defer {
            if fm.fileExists(atPath: staging.path) {
                do { try fm.removeItem(at: staging) }
                catch { diagnostic("Could not remove temporary meeting split: \(error)") }
            }
        }
        let date = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let started = date.date(from: original.startedAt) ?? fractional.date(from: original.startedAt)
        for index in 1..<frameCuts.count {
            let directory = staging.appendingPathComponent(String(format: "%02d", index))
            try privateDirectory(directory)
            let start = frameCuts[index - 1], end = frameCuts[index]
            let saved = try copyAudio(audio, frames: end - start, directory: directory,
                                      wav: source.pathExtension.lowercased() == "wav", cancelled: cancelled)
            let offset = chunk.start + Double(start) / chunk.sampleRate
            let duration = Double(end - start) / chunk.sampleRate
            var manifest = Manifest(app: original.app, microphone: original.microphone, locale: original.locale)
            manifest.apps = original.apps
            manifest.channelLayout = original.channelLayout
            manifest.startedAt = started.map { fractional.string(from: $0.addingTimeInterval(offset)) } ?? original.startedAt
            manifest.recording = "complete"
            manifest.transcription = "complete"
            manifest.chunks = [saved]
            let rows = phrases[phraseCuts[index - 1]..<phraseCuts[index]]
            try writeTranscript(rows, offset: offset, duration: duration, directory: directory)
            try atomicJSON(Origin(sourceFile: chunk.file, startFrame: start, endFrame: end),
                           at: directory.appendingPathComponent("split-source.json"))
            try atomicJSON(manifest, at: directory.appendingPathComponent("session.json"))
        }
        if cancelled() { throw CaptureError.message("Meeting split cancelled") }
        try atomicJSON(plan, at: staging.appendingPathComponent("split.json"))
        // Atomically publish the whole set; a simultaneous retry may already have won.
        guard renamex_np(staging.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { return try existing() }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        diagnostic("Recovered \(frameCuts.count - 1) meetings in \(destination.path)")
        return try checkedParts(plan, at: destination)
    }

    private static func copyAudio(_ audio: AVAudioFile, frames: Int64, directory: URL, wav: Bool, cancelled: () -> Bool) throws -> Chunk {
        let format = audio.processingFormat
        let bits = Int(audio.fileFormat.streamDescription.pointee.mBitsPerChannel)
        let file = directory.appendingPathComponent(wav ? "recording.wav" : "recording.m4a")
        var settings: [String: Any] = [AVSampleRateKey: format.sampleRate, AVNumberOfChannelsKey: format.channelCount]
        if wav {
            settings[AVFormatIDKey] = kAudioFormatLinearPCM
            settings[AVLinearPCMBitDepthKey] = max(16, bits)
            settings[AVLinearPCMIsFloatKey] = audio.fileFormat.streamDescription.pointee.mFormatFlags & kAudioFormatFlagIsFloat != 0
        } else {
            settings[AVFormatIDKey] = kAudioFormatAppleLossless
            // AVAudioFile reports zero PCM bits on compressed sources.
            settings[AVEncoderBitDepthHintKey] = 24
        }
        try createPrivateFile(file).close()
        do {
            let output = try AVAudioFile(forWriting: file, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else {
                throw CaptureError.message("Cannot allocate meeting audio buffer")
            }
            var remaining = frames
            while remaining > 0 {
                if cancelled() { throw CaptureError.message("Meeting split cancelled") }
                try audio.read(into: buffer, frameCount: AVAudioFrameCount(min(remaining, Int64(buffer.frameCapacity))))
                guard buffer.frameLength > 0 else { throw CaptureError.message("Unexpected end of meeting audio") }
                try output.write(from: buffer)
                remaining -= Int64(buffer.frameLength)
            }
        }
        let saved = try AVAudioFile(forReading: file)
        guard saved.length == frames, saved.processingFormat.sampleRate == format.sampleRate,
              saved.processingFormat.channelCount == format.channelCount else {
            throw CaptureError.message("Split meeting audio failed validation")
        }
        return Chunk(file: file.lastPathComponent, source: .recording, start: 0, sampleRate: format.sampleRate,
                     channels: Int(format.channelCount), frames: frames, closed: true)
    }

    private static func writeTranscript(_ phrases: ArraySlice<Segment>, offset: Double, duration: Double, directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let text = try createPrivateFile(directory.appendingPathComponent("transcript.txt"))
        let jsonl = try createPrivateFile(directory.appendingPathComponent("transcript.jsonl"))
        for phrase in phrases {
            let start = min(duration, max(0, phrase.start - offset))
            let local = Segment(source: phrase.source, start: start, duration: min(phrase.duration, duration - start), text: phrase.text)
            try text.write(contentsOf: Data(local.line.utf8))
            var row = try encoder.encode(local)
            row.append(10)
            try jsonl.write(contentsOf: row)
        }
        try text.close()
        try jsonl.close()
        try atomicJSON(Summary(complete: true, segmentCount: phrases.count, segmentsFile: "transcript.jsonl"),
                       at: directory.appendingPathComponent("transcript.json"))
    }
}
