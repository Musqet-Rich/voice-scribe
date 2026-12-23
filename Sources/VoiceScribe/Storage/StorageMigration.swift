import FluidAudio
import Foundation

/// Encrypts data written before encryption at rest: call audio (.caf → encrypted 16 kHz stream),
/// transcripts (.md) and dictation history. Plaintext is deleted once its encrypted copy is written.
enum StorageMigration {
    /// Small and fast: run before loading history
    static func migrateHistory(baseDir: URL, historyFile: URL, legacyHistoryFile: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: baseDir.path)
        if FileManager.default.fileExists(atPath: legacyHistoryFile.path),
           let data = try? Data(contentsOf: legacyHistoryFile) {
            do {
                try Vault.write(data, to: historyFile)
                try FileManager.default.removeItem(at: legacyHistoryFile)
            } catch {
                print("[VoiceScribe] Encrypting history failed: \(error)")
            }
        }
    }

    /// Whether any call folder still has unencrypted files
    static func needsCallMigration(callsDir: URL) -> Bool {
        let folders = (try? FileManager.default.contentsOfDirectory(at: callsDir, includingPropertiesForKeys: nil)) ?? []
        return folders.contains { folder in
            let call = CallRecord(folder: folder)
            return [call.legacyMicURL, call.legacySystemURL, call.legacyTranscriptURL]
                .contains { FileManager.default.fileExists(atPath: $0.path) }
        }
    }

    /// Slow (re-encodes call audio): run in the background
    static func migrateCalls(callsDir: URL) {
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: callsDir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        )) ?? []
        for folder in folders {
            let call = CallRecord(folder: folder)
            if FileManager.default.fileExists(atPath: call.legacyTranscriptURL.path) {
                do {
                    try call.writeTranscript(String(contentsOf: call.legacyTranscriptURL, encoding: .utf8))
                    try FileManager.default.removeItem(at: call.legacyTranscriptURL)
                } catch {
                    print("[VoiceScribe] Encrypting transcript in \(call.name) failed: \(error)")
                }
            }
            encryptAudio(call.legacyMicURL, to: call.micURL)
            encryptAudio(call.legacySystemURL, to: call.systemURL)
        }
    }

    private static func encryptAudio(_ legacy: URL, to url: URL) {
        guard FileManager.default.fileExists(atPath: legacy.path) else { return }
        do {
            let samples = try AudioConverter().resampleAudioFile(legacy)
            let writer = try EncryptedStreamWriter(url: url)
            try samples.withUnsafeBufferPointer { try writer.append(Data(buffer: $0)) }
            try writer.close()
            try FileManager.default.removeItem(at: legacy)
        } catch {
            try? FileManager.default.removeItem(at: url)
            print("[VoiceScribe] Encrypting \(legacy.path) failed: \(error)")
        }
    }
}
