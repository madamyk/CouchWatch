import CryptoKit
import Foundation

/// The paired dashboard and the development preview serve the same allowlist.
/// A request path is only a dictionary key, never a path on the Mac.
@MainActor final class DashboardAssets {
    static let scripts = ["activity.js", "alerts.js", "talk.js", "player.js", "app.js"]
    private static let versioned = (scripts + ["style.css"]).map { "/" + $0 }
    private let resources: URL
    private var icon = HomeScreenIcon()
    private var files: [String: Response] = [:]
    let version: String

    init(resources: URL) throws {
        self.resources = resources
        let assets = [("index.html", "text/html"), ("style.css", "text/css"),
                      ("push.js", "text/javascript"), ("manifest.webmanifest", "application/manifest+json"),
                      ("apple-touch-icon.png", "image/png"), ("walking-dog.svg", "image/svg+xml")]
            + Self.scripts.map { ($0, "text/javascript") }
        var revision = SHA256()
        for (file, type) in assets {
            let bytes = try Data(contentsOf: resources.appendingPathComponent("Web/" + file))
            revision.update(data: bytes)
            let path = file == "index.html" ? "/" : "/" + file
            files[path] = Response(200, bytes, type.hasPrefix("text/") ? type + "; charset=utf-8" : type)
        }

        let artwork = try Data(contentsOf: resources.appendingPathComponent("RestingDog.svg"))
        revision.update(data: artwork)
        files["/RestingDog.svg"] = Response(200, artwork, "image/svg+xml")

        // Version the complete dashboard together without changing the paired bookmark.
        version = revision.finalize().prefix(12).map { String(format: "%02x", $0) }.joined()
        if var page = files["/"] {
            var html = String(decoding: page.data, as: UTF8.self)
            for path in Self.versioned {
                html = html.replacingOccurrences(of: path + "\"", with: path + "?v=" + version + "\"")
            }
            page.data = Data(html.utf8)
            files["/"] = page
        }
    }

    func response(for path: String, accent: Int) -> Response? {
        if path == "/", var page = files[path] {
            page.data = HomeScreenIcon.page(page.data, rgb: accent)
            return page
        }
        // Only the saved accent controls rendering, regardless of the cache key.
        if path == HomeScreenIcon.path || path.hasPrefix(HomeScreenIcon.path + "?v="),
           var image = files[HomeScreenIcon.path] {
            image.data = icon.png(resources: resources, rgb: accent) ?? image.data
            return image
        }
        if let file = Self.versioned.first(where: { path.hasPrefix($0 + "?v=") }) {
            return files[file]
        }
        return files[path]
    }
}
