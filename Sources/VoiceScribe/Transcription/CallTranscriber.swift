import FluidAudio
import Foundation

/// A recorded call on disk: ~/.voice-scribe/calls/<yyyy-MM-dd HHmm>/
/// Everything in the folder is encrypted (see Vault).
struct CallRecord: Identifiable, Hashable {
    let folder: URL
    var id: URL { folder }
    var name: String { folder.lastPathComponent }
    var micURL: URL { folder.appendingPathComponent("mic.vsa") }
    var systemURL: URL { folder.appendingPathComponent("system.vsa") }
    var transcriptURL: URL { folder.appendingPathComponent("transcript.vse") }
    var speakersURL: URL { folder.appendingPathComponent("speakers.vse") }
    var hasTranscript: Bool { FileManager.default.fileExists(atPath: transcriptURL.path) }

    // Unencrypted files from before encryption at rest (converted on launch by StorageMigration)
    var legacyMicURL: URL { folder.appendingPathComponent("mic.caf") }
    var legacySystemURL: URL { folder.appendingPathComponent("system.caf") }
    var legacyTranscriptURL: URL { folder.appendingPathComponent("transcript.md") }

    /// When the call started, from the folder name ("yyyy-MM-dd HHmm …")
    var date: Date? {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HHmm"
        return formatter.date(from: String(name.prefix(15)))
    }

    func readTranscript() -> String? {
        (try? Vault.read(transcriptURL)).flatMap { String(data: $0, encoding: .utf8) }
    }

    func writeTranscript(_ text: String) throws {
        try Vault.write(Data(text.utf8), to: transcriptURL)
    }

    func readSpeakers() -> [CallSpeaker] {
        (try? Vault.read(speakersURL)).flatMap { try? JSONDecoder().decode([CallSpeaker].self, from: $0) } ?? []
    }

    func writeSpeakers(_ speakers: [CallSpeaker]) throws {
        try Vault.write(JSONEncoder().encode(speakers), to: speakersURL)
    }
}

/// One voice on the other side of a call, with its voiceprint
struct CallSpeaker: Codable, Hashable {
    let label: String           // "Speaker 1"
    var name: String?           // set by the user, or matched from the voice library
    var autoMatched: Bool       // name came from the library and hasn't been confirmed
    let embedding: [Float]      // mean WeSpeaker embedding for this speaker in the call
    let seconds: Double         // how long they spoke
    var displayName: String { name ?? label }
}

/// Turns the two call tracks into a speaker-labelled transcript.
/// - Mic track → "Me" (split into utterances with VAD)
/// - System track → "Speaker 1/2/…" (split with offline speaker diarisation)
final class CallTranscriber {
    private let engine: TranscriptionEngine
    private var vad: VadManager?
    private var diarizer: OfflineDiarizerManager?
    private let voices: VoiceLibrary

    init(engine: TranscriptionEngine, voices: VoiceLibrary) {
        self.engine = engine
        self.voices = voices
    }

    /// Reads a call track: encrypted 16 kHz samples, or a legacy unencrypted .caf
    private func loadTrack(_ url: URL, legacy: URL) throws -> [Float]? {
        if FileManager.default.fileExists(atPath: url.path) { return try CallTrackWriter.readSamples(url) }
        if FileManager.default.fileExists(atPath: legacy.path) { return try AudioConverter().resampleAudioFile(legacy) }
        return nil
    }

    private struct Line {
        let speaker: String
        let start: TimeInterval
        var end: TimeInterval
        var text: String
    }

    /// The user's corrections, applied to every line (snapshot taken per call)
    private var corrections: [Correction] = []

    func transcribe(_ call: CallRecord, summarise: Bool, corrections: [Correction],
                    onStatus: @escaping (String) -> Void) async throws {
        self.corrections = corrections
        let sr = Double(TranscriptionEngine.sampleRate)
        var lines: [Line] = []

        if let mic = try loadTrack(call.micURL, legacy: call.legacyMicURL) {
            onStatus("Transcribing your side…")
            let vad = try await loadVad()
            for seg in try await vad.segmentSpeech(mic) {
                if let line = try await transcribeSlice(mic, seg.startTime, seg.endTime, sr, speaker: "Me") {
                    lines.append(line)
                }
            }
        }

        if let system = try loadTrack(call.systemURL, legacy: call.legacySystemURL) {
            onStatus("Identifying speakers…")
            var spans: [(speaker: String, start: Double, end: Double)] = []
            do {
                let diarizer = try await loadDiarizer()
                let result = try await diarizer.process(audio: system)
                let segments = result.segments.sorted { $0.startTimeSeconds < $1.startTimeSeconds }

                // Label speakers in order of first appearance, then name the ones we recognise
                var labels: [String: String] = [:]
                var speakers: [CallSpeaker] = []
                for seg in segments where labels[seg.speakerId] == nil {
                    let label = "Speaker \(labels.count + 1)"
                    labels[seg.speakerId] = label
                    let own = segments.filter { $0.speakerId == seg.speakerId }
                    speakers.append(CallSpeaker(
                        label: label, name: nil, autoMatched: false,
                        embedding: result.speakerDatabase?[seg.speakerId] ?? Self.mean(own.map(\.embedding)),
                        seconds: own.reduce(0) { $0 + Double($1.durationSeconds) }
                    ))
                }
                let matches = voices.match(speakers)
                for i in speakers.indices {
                    if let name = matches[speakers[i].label] {
                        speakers[i].name = name
                        speakers[i].autoMatched = true
                    }
                }
                try call.writeSpeakers(speakers)
                let display = Dictionary(uniqueKeysWithValues: speakers.map { ($0.label, $0.displayName) })

                for seg in segments {
                    let name = display[labels[seg.speakerId]!]!
                    // Merge consecutive segments from the same speaker separated by short gaps
                    if let last = spans.last, last.speaker == name, Double(seg.startTimeSeconds) - last.end < 1.0 {
                        spans[spans.count - 1].end = Double(seg.endTimeSeconds)
                    } else {
                        spans.append((name, Double(seg.startTimeSeconds), Double(seg.endTimeSeconds)))
                    }
                }
            } catch {
                print("[VoiceScribe] Diarisation failed, falling back to VAD: \(error)")
                let vad = try await loadVad()
                spans = try await vad.segmentSpeech(system).map { ("Them", $0.startTime, $0.endTime) }
            }

            onStatus("Transcribing other side…")
            for span in spans {
                if let line = try await transcribeSlice(system, span.start, span.end, sr, speaker: span.speaker) {
                    lines.append(line)
                }
            }
        }

        lines.sort { $0.start < $1.start }
        let body = render(lines)

        var markdown = "# Call \(call.name)\n\n"
        if summarise, TextPolisher.canSummarise, !lines.isEmpty {
            onStatus("Summarising…")
            if let summary = await TextPolisher.summariseCall(body) {
                markdown += "## Summary\n\n\(summary)\n\n"
            }
        }
        markdown += "## Transcript\n\n" + body
        try call.writeTranscript(markdown)
        onStatus("Done")
    }

    /// Renames a speaker throughout a transcript: their line headers, and mentions in the summary
    static func renameSpeaker(in markdown: String, from old: String, to new: String) -> String {
        guard old != new else { return markdown }
        let parts = markdown.components(separatedBy: "## Transcript")
        let pattern = "(?<![\\w])" + NSRegularExpression.escapedPattern(for: old) + "(?![\\w])"
        let summary = parts[0].replacingOccurrences(of: pattern, with: NSRegularExpression.escapedTemplate(for: new),
                                                    options: .regularExpression)
        let body = parts.dropFirst().joined(separator: "## Transcript")
            .replacingOccurrences(of: "] \(old):**", with: "] \(new):**")
        return parts.count > 1 ? summary + "## Transcript" + body : summary
    }

    private static func mean(_ vectors: [[Float]]) -> [Float] {
        guard let first = vectors.first else { return [] }
        var sum = [Float](repeating: 0, count: first.count)
        for v in vectors where v.count == sum.count { for i in sum.indices { sum[i] += v[i] } }
        return sum.map { $0 / Float(vectors.count) }
    }

    private func transcribeSlice(_ samples: [Float], _ start: Double, _ end: Double, _ sr: Double, speaker: String) async throws -> Line? {
        let from = max(0, Int(start * sr))
        let to = min(samples.count, Int(end * sr))
        guard to - from > Int(0.3 * sr) else { return nil }
        let text = CorrectionsManager.apply(try await engine.transcribe(samples: Array(samples[from..<to])),
                                            corrections: corrections)
        guard !text.isEmpty else { return nil }
        return Line(speaker: speaker, start: start, end: end, text: text)
    }

    /// Collapse consecutive lines from the same speaker into one paragraph
    private func render(_ lines: [Line]) -> String {
        var merged: [Line] = []
        for line in lines {
            if var last = merged.last, last.speaker == line.speaker, line.start - last.end < 3 {
                last.text += " " + line.text
                last.end = line.end
                merged[merged.count - 1] = last
            } else {
                merged.append(line)
            }
        }
        return merged.map { "**[\(timestamp($0.start))] \($0.speaker):** \($0.text)\n" }.joined(separator: "\n")
    }

    private func timestamp(_ t: TimeInterval) -> String {
        let s = Int(t)
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
            : String(format: "%02d:%02d", s / 60, s % 60)
    }

    private func loadVad() async throws -> VadManager {
        if let vad { return vad }
        let v = try await VadManager()
        vad = v
        return v
    }

    private func loadDiarizer() async throws -> OfflineDiarizerManager {
        if let diarizer { return diarizer }
        let d = OfflineDiarizerManager(config: .default)
        try await d.prepareModels()
        diarizer = d
        return d
    }
}
