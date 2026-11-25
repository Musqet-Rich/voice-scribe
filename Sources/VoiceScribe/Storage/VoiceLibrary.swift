import Foundation

/// A person whose voice Voice Scribe has learnt, with up to `maxPrints` voiceprints from past calls
struct KnownVoice: Codable, Identifiable, Hashable {
    let id: UUID
    var name: String
    var prints: [[Float]]
}

/// Voiceprints the user has named, used to put names to speakers on new calls.
/// Stored encrypted in ~/.voice-scribe/voices.vse.
///
/// Calibrated on a real 79-minute Teams call split in half: the same person scored 0.94–0.97
/// cosine similarity across halves, different people 0.32 at most. Short speakers give noisy
/// prints, so only speakers with enough speech are auto-matched.
final class VoiceLibrary {
    static let matchThreshold: Float = 0.7
    static let minSecondsToMatch: Double = 15
    static let maxPrints = 20

    private let url: URL
    private let lock = NSLock()
    private var voices: [KnownVoice] = []

    init(url: URL) {
        self.url = url
        if let data = try? Vault.read(url) {
            voices = (try? JSONDecoder().decode([KnownVoice].self, from: data)) ?? []
        }
    }

    var all: [KnownVoice] {
        lock.withLock { voices.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending } }
    }

    /// Speaker label → name, for speakers that clearly match a known voice. Each voice is used at most once.
    func match(_ speakers: [CallSpeaker]) -> [String: String] {
        lock.withLock {
            var candidates: [(similarity: Float, label: String, voice: KnownVoice)] = []
            for speaker in speakers where speaker.seconds >= Self.minSecondsToMatch && !speaker.embedding.isEmpty {
                for voice in voices {
                    let best = voice.prints.map { Self.cosine($0, speaker.embedding) }.max() ?? 0
                    if best >= Self.matchThreshold { candidates.append((best, speaker.label, voice)) }
                }
            }
            var result: [String: String] = [:]
            var usedVoices = Set<UUID>()
            for c in candidates.sorted(by: { $0.similarity > $1.similarity })
            where result[c.label] == nil && !usedVoices.contains(c.voice.id) {
                result[c.label] = c.voice.name
                usedVoices.insert(c.voice.id)
            }
            return result
        }
    }

    /// Teach the library that this voiceprint belongs to `name` (case-insensitive; creates the voice if new)
    func add(_ print: [Float], to name: String) {
        guard !print.isEmpty else { return }
        mutate {
            if let i = voices.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                voices[i].prints.append(print)
                if voices[i].prints.count > Self.maxPrints { voices[i].prints.removeFirst() }
            } else {
                voices.append(KnownVoice(id: UUID(), name: name, prints: [print]))
            }
        }
    }

    /// Forget a voiceprint wherever it was learnt (the user renamed or un-named that speaker)
    func remove(_ print: [Float]) {
        mutate {
            for i in voices.indices { voices[i].prints.removeAll { $0 == print } }
            voices.removeAll { $0.prints.isEmpty }
        }
    }

    /// Rename a voice. Renaming to an existing name merges the two.
    func rename(_ id: UUID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        mutate {
            guard let i = voices.firstIndex(where: { $0.id == id }) else { return }
            if let j = voices.firstIndex(where: { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                voices[j].prints = Array((voices[j].prints + voices[i].prints).suffix(Self.maxPrints))
                voices.remove(at: i)
            } else {
                voices[i].name = name
            }
        }
    }

    func delete(_ id: UUID) {
        mutate { voices.removeAll { $0.id == id } }
    }

    private func mutate(_ change: () -> Void) {
        lock.withLock {
            change()
            do { try Vault.write(JSONEncoder().encode(voices), to: url) } catch {
                print("[VoiceScribe] Saving voices failed: \(error)")
            }
        }
    }

    static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0, na: Float = 0, nb: Float = 0
        for i in a.indices {
            dot += a[i] * b[i]
            na += a[i] * a[i]
            nb += b[i] * b[i]
        }
        return dot / ((na * nb).squareRoot() + 1e-9)
    }
}
