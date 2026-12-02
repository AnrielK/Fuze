import Foundation

/// Rozbalí archiv tar (ustar): složky a běžné soubory.
/// Soubory se kopírují po blocích, takže ani váhy velkého modelu (stovky MB) neskončí celé v paměti.
enum TarReader {
    enum TarError: LocalizedError {
        case truncated
        var errorDescription: String? { "Archiv modelu je poškozený nebo neúplný." }
    }

    static let chunkSize = 1 << 20

    static func extract(_ archive: URL, to destination: URL) throws {
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        let manager = FileManager.default
        try manager.createDirectory(at: destination, withIntermediateDirectories: true)
        while true {
            guard let header = try handle.read(upToCount: 512), header.count == 512 else { break }
            if header.allSatisfy({ $0 == 0 }) { break }
            let base = header.startIndex
            func field(_ offset: Int, _ length: Int) -> String {
                let bytes = header[(base + offset)..<(base + offset + length)].prefix { $0 != 0 }
                return String(decoding: bytes, as: UTF8.self)
            }
            var name = field(0, 100)
            let prefix = field(345, 155)
            if !prefix.isEmpty { name = prefix + "/" + name }
            let size = Int(field(124, 12).trimmingCharacters(in: .whitespaces), radix: 8) ?? 0
            let type = header[base + 156]
            let padding = (512 - size % 512) % 512
            // Bezpečnost: žádné cesty mimo cílovou složku.
            let components = name.split(separator: "/")
            guard !name.hasPrefix("/"), !components.contains("..") else {
                try skip(handle, size + padding)
                continue
            }
            let url = destination.appending(path: name)
            switch type {
            case UInt8(ascii: "5"):
                try manager.createDirectory(at: url, withIntermediateDirectories: true)
                try skip(handle, size + padding)
            case 0, UInt8(ascii: "0"):
                try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                manager.createFile(atPath: url.path, contents: nil)
                let output = try FileHandle(forWritingTo: url)
                defer { try? output.close() }
                var remaining = size
                while remaining > 0 {
                    try autoreleasepool {
                        guard let chunk = try handle.read(upToCount: min(chunkSize, remaining)), !chunk.isEmpty else {
                            throw TarError.truncated
                        }
                        try output.write(contentsOf: chunk)
                        remaining -= chunk.count
                    }
                }
                try skip(handle, padding)
            default:
                try skip(handle, size + padding)
            }
        }
    }

    private static func skip(_ handle: FileHandle, _ count: Int) throws {
        guard count > 0 else { return }
        try handle.seek(toOffset: try handle.offset() + UInt64(count))
    }
}
