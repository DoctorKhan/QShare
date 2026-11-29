import Foundation

/// Where received files go, under the App Sandbox.
///
/// Downloads is reachable through its entitlement. Any other folder is only reachable
/// because the user picked it, so it is remembered as a security-scoped bookmark and
/// access is reopened on every launch.
enum SaveFolder {
    /// The user's real home folder. Inside the sandbox `NSHomeDirectory()` is the app's container.
    static let home: URL = {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
        }
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    }()

    static let downloads = home.appendingPathComponent("Downloads", isDirectory: true)

    static func isInsideDownloads(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        return path == downloads.path || path.hasPrefix(downloads.path + "/")
    }

    /// Bookmark for a folder the user just picked in an open panel.
    static func bookmark(for url: URL) -> Data? {
        try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    /// Resolves a saved bookmark and opens access to it. `refreshed` is set when the
    /// stored bookmark is stale and should be replaced.
    static func open(bookmark: Data) -> (url: URL, refreshed: Data?)? {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: .withSecurityScope,
                                 relativeTo: nil, bookmarkDataIsStale: &stale),
              url.startAccessingSecurityScopedResource()
        else { return nil }
        return (url, stale ? self.bookmark(for: url) : nil)
    }

    /// "~/Downloads" style path for display.
    static func displayPath(_ url: URL) -> String {
        let path = url.path
        return path.hasPrefix(home.path) ? "~" + path.dropFirst(home.path.count) : path
    }
}
