import Foundation

enum FilesSyncDestination {
    enum AccessError: Error { case unavailable }

    // The caller must already hold the security scope while creating the bookmark.
    static func bookmark(for directory: URL) throws -> Data {
        guard try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw AccessError.unavailable
        }
        return try directory.bookmarkData(options: .minimalBookmark,
                                          includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    static func resolve(_ bookmark: Data) throws -> URL {
        var stale = false
        let directory = try URL(resolvingBookmarkData: bookmark, options: .withoutUI,
                                relativeTo: nil, bookmarkDataIsStale: &stale)
        guard !stale else { throw AccessError.unavailable }
        return directory
    }
}
