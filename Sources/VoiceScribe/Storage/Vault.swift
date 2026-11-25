import CryptoKit
import Foundation
import Security

/// Encryption at rest for call audio, transcripts, voiceprints and dictation history.
///
/// One AES-256 key, kept in the login Keychain. The Keychain item's access list trusts only this
/// app's code signature, so another app asking for it gets a macOS prompt, and backups of
/// ~/.voice-scribe only ever hold ciphertext.
///
/// Two formats:
/// - Blob ("VSE1"): one AES-GCM sealed box. For small files (transcripts, JSON).
/// - Stream ("VSS1"): length-prefixed AES-GCM chunks, the chunk index bound as associated data so
///   chunks can't be reordered. For audio written while recording; a crash loses only the open chunk.
enum Vault {
    private static let blobMagic = Data("VSE1".utf8)
    private static let streamMagic = Data("VSS1".utf8)
    private static let service = "com.monomi.voice-scribe.vault"
    private static let account = "data-key"

    private static let keyLock = NSLock()
    nonisolated(unsafe) private static var cachedKey: SymmetricKey?

    enum VaultError: LocalizedError {
        case keychain(OSStatus)
        case notEncrypted
        var errorDescription: String? {
            switch self {
            case .keychain(let status): return "Could not access the Voice Scribe key in the Keychain (\(status))."
            case .notEncrypted: return "File is not a Voice Scribe encrypted file."
            }
        }
    }

    static func key() throws -> SymmetricKey {
        try keyLock.withLock {
            if let cachedKey { return cachedKey }
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecReturnData as String: true,
            ]
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            let key: SymmetricKey
            if status == errSecSuccess, let data = item as? Data {
                key = SymmetricKey(data: data)
            } else if status == errSecItemNotFound {
                key = SymmetricKey(size: .bits256)
                let data = key.withUnsafeBytes { Data($0) }
                let add: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: service,
                    kSecAttrAccount as String: account,
                    kSecAttrLabel as String: "Voice Scribe data key",
                    kSecValueData as String: data,
                ]
                let addStatus = SecItemAdd(add as CFDictionary, nil)
                guard addStatus == errSecSuccess else { throw VaultError.keychain(addStatus) }
            } else {
                throw VaultError.keychain(status)
            }
            cachedKey = key
            return key
        }
    }

    // MARK: - Blobs

    static func seal(_ data: Data) throws -> Data {
        blobMagic + (try AES.GCM.seal(data, using: key()).combined!)
    }

    static func open(_ data: Data) throws -> Data {
        guard data.starts(with: blobMagic) else { throw VaultError.notEncrypted }
        return try AES.GCM.open(AES.GCM.SealedBox(combined: data.dropFirst(blobMagic.count)), using: key())
    }

    static func write(_ data: Data, to url: URL) throws {
        try seal(data).write(to: url, options: .atomic)
    }

    static func read(_ url: URL) throws -> Data {
        try open(Data(contentsOf: url))
    }

    // MARK: - Streams

    /// Decrypts a whole stream file. A missing tail chunk (crash mid-recording) is tolerated.
    static func readStream(_ url: URL) throws -> Data {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.starts(with: streamMagic) else { throw VaultError.notEncrypted }
        let key = try key()
        var out = Data()
        var offset = data.startIndex + streamMagic.count
        var index: UInt64 = 0
        while offset + 4 <= data.endIndex {
            let length = Int(data[offset..<offset + 4].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian)
            offset += 4
            guard length > 0, offset + length <= data.endIndex else { break }
            let box = try AES.GCM.SealedBox(combined: data[offset..<offset + length])
            out += try AES.GCM.open(box, using: key, authenticating: chunkAAD(index))
            offset += length
            index += 1
        }
        return out
    }

    static func isStream(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 4)) == streamMagic
    }

    fileprivate static func chunkAAD(_ index: UInt64) -> Data {
        withUnsafeBytes(of: index.littleEndian) { Data($0) }
    }
    fileprivate static var streamHeader: Data { streamMagic }
}

/// Appends data to an encrypted stream file, sealing it in ~1 MB chunks. Not thread-safe.
final class EncryptedStreamWriter {
    private let handle: FileHandle
    private let key: SymmetricKey
    private var pending = Data()
    private var index: UInt64 = 0
    private let chunkSize = 1 << 20

    init(url: URL) throws {
        key = try Vault.key()
        FileManager.default.createFile(atPath: url.path, contents: Vault.streamHeader,
                                       attributes: [.posixPermissions: 0o600])
        handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
    }

    func append(_ data: Data) throws {
        var offset = data.startIndex
        if !pending.isEmpty {
            let take = min(chunkSize - pending.count, data.count)
            pending += data[offset..<offset + take]
            offset += take
            if pending.count == chunkSize {
                try sealChunk(pending)
                pending.removeAll(keepingCapacity: true)
            }
        }
        while data.endIndex - offset >= chunkSize {
            try sealChunk(data[offset..<offset + chunkSize])
            offset += chunkSize
        }
        pending += data[offset...]
    }

    func close() throws {
        if !pending.isEmpty { try sealChunk(pending) }
        pending = Data()
        try handle.close()
    }

    private func sealChunk(_ chunk: Data) throws {
        let sealed = try AES.GCM.seal(chunk, using: key, authenticating: Vault.chunkAAD(index)).combined!
        var length = UInt32(sealed.count).littleEndian
        try handle.write(contentsOf: Data(bytes: &length, count: 4) + sealed)
        index += 1
    }
}
