import Foundation
import CryptoKit

/// An optional acceleration cache, never a source of truth or part of the export.
/// All fingerprints, relative paths and metadata stay in app-private storage.
struct SelectedFolderIndex: Codable {
    struct Record: Codable, Equatable {
        let remoteSignature: String
        let local: LocalFileFingerprint
    }

    var sourceFingerprint: String?
    var metadataConflict = false
    var records: [String: Record] = [:]

    static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func isIdentityFile(_ name: String) -> Bool {
        ["identification.tgt", "identification.json"].contains(name.lowercased())
    }

    /// The CPAP identification files fingerprint the source device, not a unique
    /// physical SD card. Only opt-in historical skipping uses this heuristic.
    static func sourceFingerprint(_ parts: [String: String]) -> String? {
        guard !parts.isEmpty else { return nil }
        return digest(Data(parts.sorted(by: { $0.key < $1.key })
            .map { $0.key + ":" + $0.value }.joined(separator: "\n").utf8))
    }

    static func location(for root: URL, in privateDirectory: URL) throws -> URL {
        let destinationPath = root.standardizedFileURL.resolvingSymlinksInPath().path
        let cachePath = privateDirectory.standardizedFileURL.resolvingSymlinksInPath().path
        guard cachePath != destinationPath, !cachePath.hasPrefix(destinationPath + "/") else {
            throw CardError.unsafePath
        }
        try FileManager.default.createDirectory(at: privateDirectory, withIntermediateDirectories: true)
        var directory = privateDirectory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        // A different provider/folder gets an independently built index.
        let key = digest(Data(destinationPath.utf8))
        return privateDirectory.appendingPathComponent("v1-" + key + ".json")
    }

    enum LoadStatus: String {
        case loaded, missing, unreadable, invalid
    }

    static func load(at url: URL) -> (Self, LoadStatus) {
        let bytes: Data
        do {
            bytes = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return (Self(), .missing)
        } catch {
            return (Self(), .unreadable)
        }
        guard let index = try? JSONDecoder().decode(Self.self, from: bytes) else { return (Self(), .invalid) }
        return (index, .loaded)
    }

    func save(at url: URL) throws {
        #if os(iOS)
        try JSONEncoder().encode(self).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
        #endif
    }

    /// Use the recording day rather than the timestamp of a later file edit.
    static func recordingDay(_ path: String) -> Date? {
        let segments = path.split(separator: "/")
        guard segments.count >= 3, segments[0].uppercased() == "DATALOG" else { return nil }
        let day = String(segments[1])
        guard day.count == 8, day.utf8.allSatisfy({ (48...57).contains($0) }),
              let year = Int(day.prefix(4)), let month = Int(day.dropFirst(4).prefix(2)),
              let date = Int(day.suffix(2)), year >= 2000 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let components = DateComponents(year: year, month: month, day: date)
        guard let start = calendar.date(from: components),
              calendar.dateComponents([.year, .month, .day], from: start).year == year,
              calendar.component(.month, from: start) == month,
              calendar.component(.day, from: start) == date else { return nil }
        return start
    }

    /// A clock/date-folder margin protects the newest nights and timezone differences.
    static func historical(_ path: String, stamp: CardStamp, now: Date = Date()) -> Bool {
        let file = path.lowercased()
        guard file.hasSuffix(".edf") || file.hasSuffix(".crc"),
              let start = recordingDay(path) else { return false }
        let cutoff = now.addingTimeInterval(-48 * 60 * 60)
        // Require the entire dated folder AND the reported mtime to be old.
        return start.addingTimeInterval(24 * 60 * 60) <= cutoff && stamp.modifiedAt <= cutoff
    }

    /// A copy may wait for an audit, but is not counted or saved as verified.
    /// Missing files and known mismatches still enter the foreground work queue.
    func canDeferUnverified(_ path: String, stamp: CardStamp?, file: URL) -> Bool {
        guard sourceFingerprint != nil, !metadataConflict, records[path] == nil,
              let stamp, Self.historical(path, stamp: stamp),
              let local = LocalFileFingerprint.read(file), local.size > 0,
              local.modified >= stamp.modifiedAt,
              Self.exactSizeMatches(stamp, local.size) else { return false }
        return true
    }

    private static func exactSizeMatches(_ stamp: CardStamp, _ size: UInt64) -> Bool {
        // A listing ending in exact bytes can rule out a size mismatch. Rounded
        // KB/MB tokens are not proof of the byte count and are never treated as such.
        if let token = stamp.signature.split(separator: "|").last, token.hasSuffix("B"),
           let exact = UInt64(token.dropLast()) { return exact == size }
        return true
    }

    mutating func bind(to fingerprint: String?) -> Bool {
        guard sourceFingerprint != fingerprint else { return false }
        self = Self(sourceFingerprint: fingerprint)
        return true
    }

    enum Match: Equatable {
        case ineligible, noRecord, remoteChanged, localUnavailable, localChanged, ambiguousLocal, matched
    }

    func match(_ path: String, stamp: CardStamp?, file: URL) -> Match {
        guard sourceFingerprint != nil, !metadataConflict, let stamp,
              Self.historical(path, stamp: stamp) else { return .ineligible }
        guard let old = records[path] else { return .noRecord }
        guard old.remoteSignature == stamp.signature,
              Self.exactSizeMatches(stamp, old.local.size) else { return .remoteChanged }

        if let current = LocalFileFingerprint.read(file) {
            guard current != old.local else { return .matched }
            return current.size == old.local.size && current.modified >= stamp.modifiedAt
                ? .ambiguousLocal : .localChanged
        }
        // A provider may expose size and time but no stable inode. That is not
        // a match, but may qualify for deferred verification of a large backlog.
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.uint64Value,
              let modified = attributes[.modificationDate] as? Date else { return .localUnavailable }
        return size == old.local.size && modified >= stamp.modifiedAt ? .ambiguousLocal : .localChanged
    }

    /// Capture only a completed, coordinated byte comparison/write. If a provider
    /// cannot supply stable attributes or listing metadata is absent, drop the record.
    mutating func record(_ path: String, stamp: CardStamp?, local: LocalFileFingerprint?) -> Bool {
        guard sourceFingerprint != nil, let stamp, let local,
              Self.historical(path, stamp: stamp),
              Self.exactSizeMatches(stamp, local.size) else {
            return records.removeValue(forKey: path) != nil
        }
        let new = Record(remoteSignature: stamp.signature, local: local)
        guard records[path] != new else { return false }
        records[path] = new
        return true
    }
}

/// Optional metadata check: no reading/hydrating destination file contents during a skip.
/// Require filesystem identity in addition to size/mtime so atomic replacement is detected.
struct LocalFileFingerprint: Codable, Equatable {
    let size: UInt64
    let modified: Date
    let device: UInt64
    let inode: UInt64

    static func read(_ url: URL) -> Self? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.uint64Value,
              let modified = attrs[.modificationDate] as? Date,
              let device = (attrs[.systemNumber] as? NSNumber)?.uint64Value,
              let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value,
              inode != 0 else { return nil }
        return Self(size: size, modified: modified, device: device, inode: inode)
    }
}
