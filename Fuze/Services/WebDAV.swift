import Foundation
import Observation

struct WebDAVServer: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var url: URL
    var username: String
    var password: String

    var headers: [String: String] {
        guard !username.isEmpty else { return [:] }
        return ["Authorization": "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()]
    }

    /// Přihlašovací údaje se smí poslat jen na stejný server.
    func owns(_ other: URL) -> Bool {
        other.scheme?.lowercased() == url.scheme?.lowercased()
            && other.host()?.lowercased() == url.host()?.lowercased()
            && other.port == url.port
    }
}

struct WebDAVFile: Identifiable, Hashable {
    static let type = "webdav"
    static let videoExtensions: Set<String> = ["mkv", "mp4", "m4v", "mov", "avi", "ts", "m2ts", "webm", "wmv", "flv", "mpg", "mpeg", "iso"]
    static let subtitleExtensions: Set<String> = ["srt", "ass", "ssa", "vtt"]

    let url: URL
    let name: String
    let isFolder: Bool
    let size: Int64?
    var id: URL { url }
    var isVideo: Bool { Self.videoExtensions.contains(url.pathExtension.lowercased()) }

    /// Soubory titulků se stejným základem názvu, např. `Film.cs.srt` k `Film.mkv`.
    func subtitles(in files: [WebDAVFile], server: WebDAVServer) -> [SubtitleItem] {
        let stem = (name as NSString).deletingPathExtension.lowercased()
        return files.filter { Self.subtitleExtensions.contains($0.url.pathExtension.lowercased()) }
            .compactMap { file in
                let other = (file.name as NSString).deletingPathExtension.lowercased()
                guard other == stem || other.hasPrefix(stem + ".") else { return nil }
                let language = other == stem ? "und" : String(other.dropFirst(stem.count + 1))
                return SubtitleItem(url: file.url.absoluteString, lang: language, headers: server.headers)
            }
    }
}

enum WebDAVClient {
    static func list(_ folder: URL, server: WebDAVServer) async throws -> [WebDAVFile] {
        guard server.owns(folder) else { throw AddonError.invalidURL }
        var request = URLRequest(url: folder, timeoutInterval: 30)
        request.httpMethod = "PROPFIND"
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        server.headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        request.httpBody = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/><d:getcontentlength/></d:prop></d:propfind>
        """.utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 207 else { throw WebDAVError(status: status) }

        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        let delegate = PropfindParser()
        parser.delegate = delegate
        guard parser.parse() else { throw WebDAVError(status: status) }

        let current = normalized(folder.path())
        return delegate.items.compactMap { item -> WebDAVFile? in
            guard let url = URL(string: item.href, relativeTo: response.url ?? folder)?.absoluteURL,
                  server.owns(url), normalized(url.path()) != current else { return nil }
            let name = url.lastPathComponent
            guard !name.hasPrefix(".") else { return nil }
            return WebDAVFile(url: url, name: name, isFolder: item.isFolder, size: item.size)
        }
        .sorted {
            if $0.isFolder != $1.isFolder { return $0.isFolder }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private static func normalized(_ path: String) -> String {
        let decoded = path.removingPercentEncoding ?? path
        return decoded.hasSuffix("/") ? String(decoded.dropLast()) : decoded
    }
}

struct WebDAVError: LocalizedError {
    let status: Int
    var errorDescription: String? {
        switch status {
        case 401, 403: "Server odmítl přihlášení (podporováno je jen Basic ověření)."
        case 404: "Složka na serveru neexistuje."
        default: "Server neodpověděl jako WebDAV (HTTP \(status))."
        }
    }
}

private final class PropfindParser: NSObject, XMLParserDelegate {
    struct Item {
        var href = ""
        var isFolder = false
        var size: Int64?
    }

    var items: [Item] = []
    private var current: Item?
    private var text = ""

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        text = ""
        if element == "response" { current = Item() }
        if element == "collection" { current?.isFolder = true }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch element {
        case "href": current?.href = value
        case "getcontentlength": current?.size = Int64(value)
        case "response":
            if let current, !current.href.isEmpty { items.append(current) }
            current = nil
        default: break
        }
        text = ""
    }
}

/// Servery včetně hesel se ukládají jen do Keychainu.
@MainActor
@Observable
final class WebDAVStore {
    private static let key = "webdavServers"
    private(set) var servers: [WebDAVServer] = Keychain.read(WebDAVStore.key)
        .flatMap { try? JSONDecoder().decode([WebDAVServer].self, from: $0) } ?? []

    @discardableResult
    func add(_ server: WebDAVServer) -> Bool {
        servers.append(server)
        return save()
    }

    func remove(at offsets: IndexSet) {
        for index in offsets.sorted(by: >) { servers.remove(at: index) }
        save()
    }

    func server(for url: URL) -> WebDAVServer? {
        servers.filter { $0.owns(url) }.max { common($0.url, url) < common($1.url, url) }
    }

    private func common(_ base: URL, _ url: URL) -> Int {
        url.path().hasPrefix(base.path()) ? base.path().count : -1
    }

    @discardableResult
    private func save() -> Bool {
        guard let data = try? JSONEncoder().encode(servers) else { return false }
        return Keychain.write(data, for: Self.key)
    }
}
