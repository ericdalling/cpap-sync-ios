import Foundation

enum SelectedFolderStorage {
    private static func type(of url: URL) throws -> FileAttributeType? {
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let type = attrs[.type] as? FileAttributeType else { throw CardError.unsafePath }
            return type
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    static func validate(_ directory: URL) throws {
        guard directory.isFileURL, try type(of: directory) == .typeDirectory else { throw CardError.unsafePath }
    }

    static func ensureDirectory(_ directory: URL) throws {
        try coordinatedWrite(directory) { destination in
            try Task.checkCancellation()
            if let type = try type(of: destination) {
                guard type == .typeDirectory else { throw CardError.unsafePath }
            } else {
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            }
        }
    }

    /// A matching name alone never authorizes a skip or an overwrite of a nonfile.
    /// Read errors leave the prior copy alone; a successful write replaces atomically.
    static func update(_ file: URL, with data: Data) throws -> Bool {
        try updateVerified(file, with: data).changed
    }

    static func updateVerified(_ file: URL, with data: Data, sourceModified: Date? = nil) throws -> (changed: Bool, fingerprint: LocalFileFingerprint?) {
        try coordinatedWrite(file) { destination in
            if let type = try type(of: destination) {
                guard type == .typeRegular else { throw CardError.unsafePath }
                if try Data(contentsOf: destination) == data {
                    return (false, LocalFileFingerprint.read(destination))
                }
            }
            try Task.checkCancellation()
            try data.write(to: destination, options: .atomic)
            if let sourceModified {
                // If a provider cannot preserve timestamps, verified bytes still stand.
                try? FileManager.default.setAttributes([.modificationDate: sourceModified], ofItemAtPath: destination.path)
            }
            return (true, LocalFileFingerprint.read(destination))
        }
    }

    private static func coordinatedWrite<T>(_ url: URL, _ body: (URL) throws -> T) throws -> T {
        #if os(iOS)
        var coordinationError: NSError?
        var outcome: Result<T, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &coordinationError) {
            coordinatedURL in outcome = Result { try body(coordinatedURL) }
        }
        if let coordinationError { throw coordinationError }
        guard let outcome else { throw CocoaError(.fileWriteUnknown) }
        return try outcome.get()
        #else
        return try body(url)
        #endif
    }
}
