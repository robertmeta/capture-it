import AVFoundation
import XCTest
@testable import CaptureCore

final class MeetingSplitterTests: XCTestCase {
    func testRecoveredSessionsPreservePCMAndRebaseTranscript() throws {
        for m4a in [false, true] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-split-\(UUID())")
            try privateDirectory(directory)
            defer { try? FileManager.default.removeItem(at: directory) }
            let split = 9371
            let count = 25719
            let rate = 48000.0
            let format = RecordingFormat.pcmFormat(rate: rate, channels: 3)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
            buffer.frameLength = AVAudioFrameCount(count)
            for channel in 0..<3 {
                for frame in 0..<count {
                    buffer.floatChannelData![channel][frame] = Float((frame % 117) * (channel + 1) - 187) / 256
                }
            }
            let writer = WAVWriter(directory: directory)
            try writer.append(AudioPacket(buffer: buffer, time: 0))
            try writer.finish()
            let chunk = m4a ? try SavedAudio.finalize(writer.chunks[0], in: directory) : writer.chunks[0]
            var manifest = Manifest(app: "fixture", microphone: "mic", locale: "en-US")
            manifest.recording = "complete"
            manifest.transcription = "complete"
            manifest.chunks = [chunk]
            try atomicJSON(manifest, at: directory.appendingPathComponent("session.json"))
            let rows = [Segment(source: .recording, start: 0, duration: 0.1, text: "Thank you for coming."),
                        Segment(source: .recording, start: Double(split) / rate, duration: 0.2, text: "Welcome to our second meeting.")]
            let transcripts = directory.appendingPathComponent("replacement")
            try privateDirectory(transcripts)
            let jsonl = try rows.reduce(into: Data()) { data, row in
                data.append(try JSONEncoder().encode(row)); data.append(10)
            }
            try jsonl.write(to: transcripts.appendingPathComponent("transcript.jsonl"))
            try rows.map(\.line).joined().write(to: transcripts.appendingPathComponent("transcript.txt"), atomically: true, encoding: .utf8)
            try atomicJSON(["complete": true], at: transcripts.appendingPathComponent("transcript.json"))

            let report = directory.appendingPathComponent("report.json")
            let output = directory.appendingPathComponent("meetings")
            func propose(_ quote: String?) throws {
                let boundaries: [[String: Any]] = quote.map { [["start": rows[1].start, "quote": $0]] } ?? []
                let data = try JSONSerialization.data(withJSONObject: ["version": 1, "boundaries": boundaries])
                try data.write(to: report)
            }
            func apply() throws { try MeetingSplitter.apply(session: directory, transcriptDirectory: transcripts, report: report) }

            try propose(nil)
            try apply()
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
            try propose("Fabricated evidence")
            XCTAssertThrowsError(try apply())
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
            try propose("our second meeting")
            try apply()
            let beforeRetry = try Data(contentsOf: output.appendingPathComponent("split.json"))
            try apply()
            XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("split.json")), beforeRetry)

            let source = try AVAudioFile(forReading: directory.appendingPathComponent(chunk.file), commonFormat: .pcmFormatFloat32, interleaved: false)
            let expected = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: AVAudioFrameCount(count)))
            try source.read(into: expected)
            for (index, range) in [0..<split, split..<count].enumerated() {
                let part = output.appendingPathComponent(String(format: "%02d", index + 1))
                let event = try HookEvent.load(session: part, transcriptDirectory: nil)
                XCTAssertEqual(event.transcriptComplete, true)
                let saved = try AVAudioFile(forReading: URL(fileURLWithPath: event.wav), commonFormat: .pcmFormatFloat32, interleaved: false)
                XCTAssertEqual(saved.length, Int64(range.count))
                let samples = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: saved.processingFormat, frameCapacity: AVAudioFrameCount(range.count)))
                try saved.read(into: samples)
                for channel in 0..<3 {
                    XCTAssertEqual(Array(UnsafeBufferPointer(start: samples.floatChannelData![channel], count: range.count)),
                                   Array(UnsafeBufferPointer(start: expected.floatChannelData![channel] + range.lowerBound, count: range.count)))
                }
                let segment = try JSONDecoder().decode(Segment.self, from: Data(contentsOf: part.appendingPathComponent("transcript.jsonl")))
                XCTAssertEqual(segment.start, 0, accuracy: 0.000001)
                XCTAssertEqual(segment.text, rows[index].text)
                let origin = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: part.appendingPathComponent("split-source.json"))) as? [String: Any])
                XCTAssertEqual(origin["startFrame"] as? Int, range.lowerBound)
                XCTAssertEqual(origin["endFrame"] as? Int, range.upperBound)
                try MeetingSplitter.apply(session: part, transcriptDirectory: nil, report: report)
                XCTAssertFalse(FileManager.default.fileExists(atPath: part.appendingPathComponent("meetings").path))
            }
            XCTAssertEqual(try Data(contentsOf: transcripts.appendingPathComponent("transcript.jsonl")), jsonl)
            try "edited".write(to: output.appendingPathComponent("split.json"), atomically: true, encoding: .utf8)
            XCTAssertThrowsError(try apply())
            XCTAssertEqual(try String(contentsOf: output.appendingPathComponent("split.json"), encoding: .utf8), "edited")
        }
    }
}
