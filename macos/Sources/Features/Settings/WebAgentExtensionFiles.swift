import CryptoKit
import Darwin
import Foundation

/// Read-only evidence from Chrome's on-disk registration and the two file trees.
enum WebAgentExtensionFiles {
    static let extensionID = "kfncngcfohmfhebnnpfickijiefheieb"

    enum Comparison: Equatable, Sendable {
        case insufficient, unregistered, differentVersion, differentContents, identical
    }

    struct Evidence: Equatable, Sendable {
        var comparison: Comparison = .insufficient
        var bundledVersion: String?
        var installedVersion: String?
        var installedPath: String?
        var profile: String?
        var bundledSHA256: String?
        var installedSHA256: String?
    }

    private enum Invalid: Error { case evidence }

    private struct Registration: Equatable {
        let profile: String
        let path: String
    }

    private static let metadataLimit = 8 * 1024 * 1024
    private static let manifestLimit = 256 * 1024
    private static let treeLimit = 32 * 1024 * 1024
    private static let entryLimit = 2048
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    static func inspect(bundled: URL?, chrome: URL) -> Evidence {
        var evidence = Evidence()
        let bundledTree = bundled.flatMap { try? snapshot($0.path) }
        evidence.bundledVersion = bundledTree?.version
        evidence.bundledSHA256 = bundledTree?.digest
        do {
            guard let chromeRegistration = try registration(in: chrome.path) else {
                evidence.comparison = .unregistered
                return evidence
            }
            let installedTree = try snapshot(chromeRegistration.path)
            guard try registration(in: chrome.path) == chromeRegistration else { return evidence }
            evidence.installedPath = chromeRegistration.path
            evidence.profile = chromeRegistration.profile
            evidence.installedVersion = installedTree.version
            evidence.installedSHA256 = installedTree.digest
            guard let bundledTree else { return evidence }
            if bundledTree.version != installedTree.version {
                evidence.comparison = .differentVersion
            } else {
                evidence.comparison = bundledTree.digest == installedTree.digest ? .identical : .differentContents
            }
        } catch {
            // Missing, unreadable, ambiguous or changing evidence stays unknown.
        }
        return evidence
    }

    private static func registration(in root: String) throws -> Registration? {
        try withDirectory(root) { fd in
            let entries = try names(in: fd, limit: entryLimit)
            var metadataBytes = treeLimit
            var profiles = Set(entries.filter { $0 == "Default" || $0.hasPrefix("Profile ") })
            if let state = try json(in: fd, name: "Local State", remaining: &metadataBytes),
               let profile = try dictionary(state, "profile"),
               let cache = try dictionary(profile, "info_cache") {
                profiles.formUnion(cache.keys)
            }
            guard (1...64).contains(profiles.count) else { throw Invalid.evidence }

            var candidates: [Registration] = []
            for profile in profiles.sorted() {
                guard safeComponent(profile) else { throw Invalid.evidence }
                let profileFD = openat(fd, profile, directoryFlags)
                guard profileFD >= 0 else { throw Invalid.evidence }
                defer { close(profileFD) }
                var paths = Set<String>()
                var foundPreferences = false
                for name in ["Preferences", "Secure Preferences"] {
                    guard let prefs = try json(in: profileFD, name: name, remaining: &metadataBytes) else { continue }
                    foundPreferences = true
                    guard let raw = (try dictionary(prefs, "extensions")
                              .flatMap { try dictionary($0, "settings") })?[extensionID] else { continue }
                    guard let registration = raw as? [String: Any],
                          let path = registration["path"] as? String else { throw Invalid.evidence }
                    if path.hasPrefix("/") {
                        _ = try absoluteComponents(path)
                        paths.insert(path)
                    } else {
                        // Chrome stores packed extensions relative to its Extensions directory.
                        let parts = path.components(separatedBy: "/")
                        guard parts.count == 2, parts[0] == extensionID, safeComponent(parts[1]) else {
                            throw Invalid.evidence
                        }
                        paths.insert(root + "/" + profile + "/Extensions/" + path)
                    }
                }
                guard foundPreferences, paths.count <= 1 else { throw Invalid.evidence }
                if let path = paths.first {
                    candidates.append(Registration(profile: profile, path: path))
                }
            }
            guard candidates.count <= 1 else { throw Invalid.evidence }
            return candidates.first
        }
    }

    private static func dictionary(_ parent: [String: Any], _ name: String) throws -> [String: Any]? {
        guard let value = parent[name] else { return nil }
        guard let object = value as? [String: Any] else { throw Invalid.evidence }
        return object
    }

    private static func json(in directory: Int32, name: String, remaining: inout Int) throws -> [String: Any]? {
        let limit = min(remaining, metadataLimit)
        guard let data = try readFile(in: directory, name: name, limit: limit, optional: true) else { return nil }
        remaining -= data.count
        return try parseJSON(data)
    }

    private static func parseJSON(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Invalid.evidence
        }
        return object
    }

    private struct Snapshot {
        let version: String
        let digest: String
    }

    private static func snapshot(_ path: String) throws -> Snapshot {
        try withDirectory(path) { directory in
            // Check the fixed extension identity before reading the rest of a registered tree.
            guard let data = try readFile(in: directory, name: "manifest.json", limit: manifestLimit) else {
                throw Invalid.evidence
            }
            let manifest = try parseJSON(data)
            guard let version = manifest["version"] as? String, validVersion(version),
                  let encoded = manifest["key"] as? String, let key = Data(base64Encoded: encoded),
                  SHA256.hash(data: key).prefix(16).flatMap({ [$0 >> 4, $0 & 15] })
                    .elementsEqual(extensionID.utf8.map({ $0 - 97 })) else {
                throw Invalid.evidence
            }
            var files: [Data: SHA256.Digest] = [:]
            var remainingBytes = treeLimit
            var remainingEntries = entryLimit
            try collect(directory, depth: 0, prefix: "", files: &files,
                        remainingBytes: &remainingBytes, remainingEntries: &remainingEntries)
            guard files[Data("manifest.json".utf8)] == SHA256.hash(data: data) else { throw Invalid.evidence }
            return Snapshot(version: version, digest: treeDigest(files))
        }
    }

    /// Each record is a big-endian UInt64 byte count, the UTF-8 relative path,
    /// then the 32 raw digest bytes. Sort by path bytes, independent of locale.
    private static func treeDigest(_ files: [Data: SHA256.Digest]) -> String {
        var hash = SHA256()
        for (path, digest) in files.sorted(by: { $0.key.lexicographicallyPrecedes($1.key) }) {
            var length = UInt64(path.count).bigEndian
            withUnsafeBytes(of: &length) { hash.update(bufferPointer: $0) }
            hash.update(data: path)
            digest.withUnsafeBytes { hash.update(bufferPointer: $0) }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func validVersion(_ version: String) -> Bool {
        let components = version.split(separator: ".", omittingEmptySubsequences: false)
        return (1...4).contains(components.count) && components.allSatisfy { part in
            (1...5).contains(part.count)
            && part.utf8.allSatisfy { (48...57).contains($0) }
            && (part.count == 1 || part.first != "0")
            && UInt16(part) != nil
        }
    }

    private static func collect(
        _ directory: Int32, depth: Int, prefix: String, files: inout [Data: SHA256.Digest],
        remainingBytes: inout Int, remainingEntries: inout Int
    ) throws {
        guard depth <= 16 else { throw Invalid.evidence }
        let before = try status(directory)
        let entries = try names(in: directory, limit: remainingEntries)
        remainingEntries -= entries.count
        for name in entries {
            let relativePath = prefix + name
            let child = openat(directory, name, directoryFlags)
            if child >= 0 {
                defer { close(child) }
                try collect(child, depth: depth + 1, prefix: relativePath + "/", files: &files,
                            remainingBytes: &remainingBytes, remainingEntries: &remainingEntries)
            } else {
                guard let data = try readFile(in: directory, name: name, limit: remainingBytes) else {
                    throw Invalid.evidence
                }
                remainingBytes -= data.count
                files[Data(relativePath.utf8)] = SHA256.hash(data: data)
            }
        }
        guard unchanged(before, try status(directory)) else { throw Invalid.evidence }
    }

    private static func safeComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.utf8.contains(0)
    }

    private static func absoluteComponents(_ path: String) throws -> [String] {
        let parts = Array(path.components(separatedBy: "/").dropFirst())
        guard path.hasPrefix("/"), path.utf8.count < Int(PATH_MAX),
              (1...96).contains(parts.count), parts.allSatisfy(safeComponent) else { throw Invalid.evidence }
        return parts
    }

    private static func withDirectory<T>(_ path: String, _ body: (Int32) throws -> T) throws -> T {
        let parts = try absoluteComponents(path)
        var fd = open("/", directoryFlags)
        guard fd >= 0 else { throw Invalid.evidence }
        defer { close(fd) }
        for part in parts {
            let next = openat(fd, part, directoryFlags)
            guard next >= 0 else { throw Invalid.evidence }
            close(fd)
            fd = next
        }
        return try body(fd)
    }

    private static func names(in directory: Int32, limit: Int) throws -> [String] {
        let copy = openat(directory, ".", directoryFlags)
        guard copy >= 0 else { throw Invalid.evidence }
        guard let stream = fdopendir(copy) else {
            close(copy)
            throw Invalid.evidence
        }
        defer { closedir(stream) }
        var result: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw Invalid.evidence }
                return result
            }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(bytes: $0.prefix(length), encoding: .utf8)
            }
            if name == "." || name == ".." { continue }
            guard let name, safeComponent(name), result.count < limit else { throw Invalid.evidence }
            result.append(name)
        }
    }

    private static func readFile(
        in directory: Int32, name: String, limit: Int, optional: Bool = false
    ) throws -> Data? {
        var entry = stat()
        if fstatat(directory, name, &entry, AT_SYMLINK_NOFOLLOW) != 0 {
            if optional && errno == ENOENT { return nil }
            throw Invalid.evidence
        }
        guard entry.st_mode & S_IFMT == S_IFREG else { throw Invalid.evidence }
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Invalid.evidence }
        defer { close(fd) }
        let before = try status(fd)
        guard before.st_mode & S_IFMT == S_IFREG, unchanged(entry, before),
              before.st_size >= 0, before.st_size <= limit else { throw Invalid.evidence }
        var data = Data(count: Int(before.st_size))
        try data.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let count = read(fd, base.advanced(by: offset), buffer.count - offset)
                guard count > 0 else { throw Invalid.evidence }
                offset += count
            }
        }
        guard unchanged(before, try status(fd)) else { throw Invalid.evidence }
        return data
    }

    private static func status(_ fd: Int32) throws -> stat {
        var value = stat()
        guard fstat(fd, &value) == 0 else { throw Invalid.evidence }
        return value
    }

    private static func unchanged(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino && lhs.st_size == rhs.st_size
        && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec
        && lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
    }
}
