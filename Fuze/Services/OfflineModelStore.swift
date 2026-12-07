import CryptoKit
import Foundation
import Observation
import UIKit

/// Offline překladový model OPUS-MT (MarianMT, angličtina → čeština/slovenština) v Core ML.
/// Stahuje se z vydání v repozitáři a běží celý v zařízení.
@MainActor
@Observable
final class OfflineModelStore {
    static let shared = OfflineModelStore()

    enum Variant: String, CaseIterable, Identifiable {
        case standard, precise, big, bigCompact, bigPrecise, tagged, taggedCompact, tagged2, tagged2Compact, tagged3, tagged3Compact, tagged4, tagged4Compact, tagged5, tagged5Compact
        var id: String { rawValue }

        var name: String {
            switch self {
            case .standard: "Malý (asi 110 MB)"
            case .precise: "Malý přesnější (asi 210 MB)"
            case .big: "Velký, CZ i SK (asi 300 MB)"
            case .bigCompact: "Velký úsporný, CZ i SK (asi 230 MB)"
            case .bigPrecise: "Velký přesnější, CZ i SK (asi 590 MB)"
            case .tagged: "Velký se značkami v2, CZ i SK (asi 590 MB)"
            case .taggedCompact: "Velký se značkami v2, menší, CZ i SK (asi 300 MB)"
            case .tagged2: "Velký se značkami v3 (skupina, kontext), CZ i SK (asi 590 MB)"
            case .tagged2Compact: "Velký se značkami v3, menší, CZ i SK (asi 300 MB)"
            case .tagged3: "Velký se značkami v3.1 (doladěný), CZ i SK (asi 590 MB)"
            case .tagged3Compact: "Velký se značkami v3.1, menší, CZ i SK (asi 300 MB)"
            case .tagged4: "Velký se značkami v4 (od čistého modelu), CZ i SK (asi 590 MB)"
            case .tagged4Compact: "Velký se značkami v4, menší, CZ i SK (asi 300 MB)"
            case .tagged5: "Velký se značkami v4.1 (učitel), CZ i SK (asi 590 MB)"
            case .tagged5Compact: "Velký se značkami v4.1, menší, CZ i SK (asi 300 MB)"
            }
        }

        /// Krátký název pro zobrazení staženého modelu.
        var shortName: String {
            switch self {
            case .standard: "Malý"
            case .precise: "Malý přesnější"
            case .big: "Velký"
            case .bigCompact: "Velký úsporný"
            case .bigPrecise: "Velký přesnější"
            case .tagged: "Velký se značkami v2"
            case .taggedCompact: "Velký se značkami v2, menší"
            case .tagged2: "Velký se značkami v3"
            case .tagged2Compact: "Velký se značkami v3, menší"
            case .tagged3: "Velký se značkami v3.1"
            case .tagged3Compact: "Velký se značkami v3.1, menší"
            case .tagged4: "Velký se značkami v4"
            case .tagged4Compact: "Velký se značkami v4, menší"
            case .tagged5: "Velký se značkami v4.1"
            case .tagged5Compact: "Velký se značkami v4.1, menší"
            }
        }

        /// Přibližná velikost archivu (kontrola volného místa).
        var approximateBytes: Int64 {
            switch self {
            case .standard: 115_000_000
            case .precise: 215_000_000
            case .big, .taggedCompact, .tagged2Compact, .tagged3Compact, .tagged4Compact, .tagged5Compact: 305_000_000
            case .bigCompact: 235_000_000
            case .bigPrecise, .tagged, .tagged2, .tagged3, .tagged4, .tagged5: 595_000_000
            }
        }

        /// Velký model umí i slovenštinu.
        var languages: [String] { [.big, .bigCompact, .bigPrecise, .tagged, .taggedCompact, .tagged2, .tagged2Compact, .tagged3, .tagged3Compact, .tagged4, .tagged4Compact, .tagged5, .tagged5Compact].contains(self) ? ["cs", "sk"] : ["cs"] }

        private var family: String {
            switch self {
            case .tagged, .taggedCompact: "opus-mt-tc-big-en-ces-slk-tagged"
            case .tagged2, .tagged2Compact: "opus-mt-tc-big-en-ces-slk-tagged2"
            case .tagged3, .tagged3Compact: "opus-mt-tc-big-en-ces-slk-tagged3"
            case .tagged4, .tagged4Compact: "opus-mt-tc-big-en-ces-slk-tagged4"
            case .tagged5, .tagged5Compact: "opus-mt-tc-big-en-ces-slk-tagged5"
            case .big, .bigCompact, .bigPrecise: "opus-mt-tc-big-en-ces-slk"
            case .standard, .precise: "opus-mt-en-cs"
            }
        }

        private var suffix: String {
            switch self {
            case .standard, .big, .taggedCompact, .tagged2Compact, .tagged3Compact, .tagged4Compact, .tagged5Compact: ""
            case .precise, .bigPrecise, .tagged, .tagged2, .tagged3, .tagged4, .tagged5: "-fp16"
            case .bigCompact: "-p6"
            }
        }

        /// Adresa balíčku dané verze; starší verze má vlastní značky vydání.
        func url(version: Int) -> URL? {
            let tag: String
            switch version {
            case 3: tag = "\(family)-v3\(suffix)"
            default:
                // Verze 2: dekodér bez cache. Úsporná varianta ve starém formátu neexistuje.
                guard ![.bigCompact, .tagged, .taggedCompact, .tagged2, .tagged2Compact, .tagged3, .tagged3Compact, .tagged4, .tagged4Compact, .tagged5, .tagged5Compact].contains(self) else { return nil }
                tag = family == "opus-mt-en-cs" ? "opus-mt-en-cs-v2\(suffix)" : "opus-mt-tc-big-en-ces-slk-v1\(suffix)"
            }
            return URL(string: "https://github.com/AnrielK/Fuze/releases/download/\(tag)/model.tar")
        }
    }

    enum Phase: Equatable {
        case downloading, verifying, installing
        var title: String {
            switch self {
            case .downloading: "Stahuji model"
            case .verifying: "Ověřuji model"
            case .installing: "Instaluji model"
            }
        }
    }

    /// Verze balíčku; 3 = dekodér s KV cache a výběrem nejlepších tokenů v modelu.
    static let currentVersion = 3

    /// Stažené modely a verze jejich balíčku. Každý má vlastní složku, přepnutí nic nemaže.
    private(set) var installed: [Variant: Int] = [:]
    /// Model, kterým se překládá.
    private(set) var active: Variant? = nil
    private(set) var progress: Double? = nil
    private(set) var phase: Phase? = nil
    var error: String? = nil

    var installedVariant: Variant? { active }
    var installedVersion: Int { active.flatMap { installed[$0] } ?? 0 }
    var isInstalled: Bool { active != nil }
    /// Starší balíček funguje, ale je pomalejší.
    var isOutdated: Bool { isOutdated(active) }
    func isOutdated(_ variant: Variant?) -> Bool {
        guard let variant, let version = installed[variant] else { return false }
        return version < Self.currentVersion
    }
    /// Stažené modely v pořadí nabídky.
    var installedVariants: [Variant] { Variant.allCases.filter { installed[$0] != nil } }

    nonisolated static var modelsDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "Models", directoryHint: .isDirectory)
    }
    nonisolated static let activeKey = "offlineModelVariant"
    /// Složka se všemi staženými modely OPUS-MT (každý ve své podsložce).
    nonisolated static var rootDirectory: URL {
        modelsDirectory.appending(path: "opus-mt", directoryHint: .isDirectory)
    }
    nonisolated static func directory(for variant: Variant) -> URL {
        rootDirectory.appending(path: variant.rawValue, directoryHint: .isDirectory)
    }
    /// Složka modelu, kterým se právě překládá.
    nonisolated static var directory: URL {
        directory(for: Variant(rawValue: UserDefaults.standard.string(forKey: activeKey) ?? "") ?? .standard)
    }
    /// Dřívější umístění jediného staženého modelu.
    private nonisolated static var legacyDirectory: URL {
        modelsDirectory.appending(path: "opus-mt-en-cs", directoryHint: .isDirectory)
    }

    @ObservationIgnored private var memoryObserver: NSObjectProtocol? = nil

    private init() {
        Self.migrateLegacy()
        installed = Self.scanInstalled()
        let stored = UserDefaults.standard.string(forKey: Self.activeKey).flatMap(Variant.init(rawValue:))
        active = stored.flatMap { installed[$0] != nil ? $0 : nil } ?? installedVariants.last
        if let active { UserDefaults.standard.set(active.rawValue, forKey: Self.activeKey) }
        Self.excludeFromBackup()
        // Model je velký; při nedostatku paměti se uvolní a při dalším překladu načte znovu.
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { _ in
            Task { await OfflineTranslator.shared.unload() }
        }
        ModelDownloader.shared.onFinished = { [weak self] variant, version, file, error in
            Task { @MainActor in await self?.finish(variant: variant, version: version, file: file, error: error) }
        }
        ModelDownloader.shared.onProgress = { [weak self] value in
            Task { @MainActor in if self?.phase == .downloading { self?.progress = value } }
        }
        // Stahování z minulého spuštění (systém aplikaci mezitím ukončil) pokračuje a ukáže se.
        ModelDownloader.shared.session.getAllTasks { [weak self] tasks in
            guard tasks.contains(where: { $0.state == .running }) else { return }
            Task { @MainActor in
                guard let self, self.phase == nil else { return }
                self.phase = .downloading
                self.progress = 0
            }
        }
    }

    /// Varianta a verze balíčku ve složce modelu (soubor variant.txt).
    private nonisolated static func readVariant(in folder: URL) -> (Variant?, Int) {
        guard FileManager.default.fileExists(atPath: folder.appending(path: "tokenizer.json").path) else { return (nil, 0) }
        let raw = (try? String(contentsOf: folder.appending(path: "variant.txt"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let parts = raw.split(separator: "|")
        let variant = parts.first.flatMap { Variant(rawValue: String($0)) } ?? .standard
        let version = parts.count > 1 ? Int(parts[1]) ?? 1 : 1
        return (variant, version)
    }

    private nonisolated static func scanInstalled() -> [Variant: Int] {
        var result: [Variant: Int] = [:]
        for variant in Variant.allCases {
            let (found, version) = readVariant(in: directory(for: variant))
            if found != nil { result[variant] = version }
        }
        return result
    }

    /// Model ze starší verze aplikace (jediná složka) se přesune mezi ostatní a zůstane vybraný.
    private nonisolated static func migrateLegacy() {
        let manager = FileManager.default
        let (variant, _) = readVariant(in: legacyDirectory)
        guard let variant else { return }
        let target = directory(for: variant)
        try? manager.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        if manager.fileExists(atPath: target.path) {
            try? manager.removeItem(at: legacyDirectory)
        } else if (try? manager.moveItem(at: legacyDirectory, to: target)) == nil {
            return
        }
        if UserDefaults.standard.string(forKey: activeKey) == nil {
            UserDefaults.standard.set(variant.rawValue, forKey: activeKey)
        }
    }

    /// Přepne překlad na jiný stažený model; ostatní zůstanou stažené.
    func activate(_ variant: Variant) {
        guard installed[variant] != nil, active != variant else { return }
        UserDefaults.standard.set(variant.rawValue, forKey: Self.activeKey)
        active = variant
        Task {
            await OfflineTranslator.shared.unload()
            await OfflineTranslator.shared.clearCache()
        }
    }

    /// Model se nezálohuje do iCloudu (stáhne se znovu).
    private nonisolated static func excludeFromBackup() {
        var url = modelsDirectory
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    // MARK: Stažení

    /// Stáhne a nainstaluje model. Stahuje se na pozadí, takže pokračuje i po přepnutí do jiné aplikace;
    /// když systém aplikaci mezitím ukončí, model se nainstaluje po jejím dalším spuštění.
    func download(_ variant: Variant) async {
        guard phase == nil else { return }
        error = nil
        progress = 0
        phase = .downloading
        do {
            try checkFreeSpace(for: variant)
            // Nejnovější formát; když ještě není vydaný, použije se starší (pomalejší, ale funkční).
            for version in [Self.currentVersion, 2] {
                guard let url = variant.url(version: version) else { continue }
                if try await ModelDownloader.shared.exists(url) {
                    ModelDownloader.shared.start(url, variant: variant, version: version)
                    return
                }
            }
            throw NSError(domain: "Fuze", code: 3, userInfo: [NSLocalizedDescriptionKey:
                "Tento model zatím není ke stažení."])
        } catch {
            fail(error)
        }
    }

    func cancelDownload() {
        ModelDownloader.shared.cancel()
        phase = nil
        progress = nil
    }

    private func checkFreeSpace(for variant: Variant) throws {
        try FileManager.default.createDirectory(at: Self.modelsDirectory, withIntermediateDirectories: true)
        let values = try Self.modelsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        // Archiv a rozbalený model jsou chvíli na disku zároveň.
        let needed = variant.approximateBytes * 22 / 10
        if let available = values.volumeAvailableCapacityForImportantUsage, available < needed {
            throw NSError(domain: "Fuze", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "Na stažení modelu chybí místo. Potřeba je asi \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)), volné je \(ByteCountFormatter.string(fromByteCount: available, countStyle: .file))."])
        }
    }

    private func finish(variant: Variant?, version: Int, file: URL?, error: Error?) async {
        guard let variant, let file, error == nil else {
            if let error, (error as? URLError)?.code != .cancelled { fail(error) } else { phase = nil; progress = nil }
            return
        }
        do {
            phase = .verifying
            progress = nil
            let checksumURL = variant.url(version: version)?.appendingPathExtension("sha256")
            try await Self.verify(file, checksumURL: checksumURL)
            phase = .installing
            await OfflineTranslator.shared.unload()
            try await Task.detached(priority: .userInitiated) {
                try Self.install(file, variant: variant, version: version)
            }.value
            installed[variant] = version
            phase = nil
            if active == variant {
                await OfflineTranslator.shared.clearCache()
            } else {
                activate(variant)
            }
        } catch {
            fail(error)
        }
        try? FileManager.default.removeItem(at: file)
    }

    private func fail(_ error: Error) {
        self.error = error.localizedDescription
        phase = nil
        progress = nil
    }

    /// Kontrolní součet vedle archivu (`model.tar.sha256`); starší vydání ho nemají, pak se neověřuje.
    private static func verify(_ file: URL, checksumURL: URL?) async throws {
        guard let checksumURL else { return }
        let (data, response) = try await URLSession.shared.data(from: checksumURL)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let expected = String(data: data, encoding: .utf8)?.split(whereSeparator: \.isWhitespace).first?.lowercased(),
              expected.count == 64 else { return }
        let actual = try await Task.detached(priority: .userInitiated) { try sha256(of: file) }.value
        guard actual == expected else {
            throw NSError(domain: "Fuze", code: 2, userInfo: [NSLocalizedDescriptionKey:
                "Stažený model je poškozený (nesouhlasí kontrolní součet). Zkus ho stáhnout znovu."])
        }
    }

    nonisolated static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: TarReader.chunkSize), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Rozbalí model vedle a teprve pak vymění; když se něco nepovede, starý model zůstane.
    private nonisolated static func install(_ file: URL, variant: Variant, version: Int) throws {
        let manager = FileManager.default
        let directory = Self.directory(for: variant)
        let staging = rootDirectory.appending(path: "\(variant.rawValue).staging", directoryHint: .isDirectory)
        let old = rootDirectory.appending(path: "\(variant.rawValue).old", directoryHint: .isDirectory)
        try? manager.removeItem(at: staging)
        try? manager.removeItem(at: old)
        try manager.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        excludeFromBackup()
        do {
            try TarReader.extract(file, to: staging)
            guard manager.fileExists(atPath: staging.appending(path: "tokenizer.json").path) else {
                throw TarReader.TarError.truncated
            }
            try "\(variant.rawValue)|\(version)".write(to: staging.appending(path: "variant.txt"),
                                                       atomically: true, encoding: .utf8)
            if manager.fileExists(atPath: directory.path) { try manager.moveItem(at: directory, to: old) }
            try manager.moveItem(at: staging, to: directory)
            try? manager.removeItem(at: old)
        } catch {
            try? manager.removeItem(at: staging)
            if !manager.fileExists(atPath: directory.path), manager.fileExists(atPath: old.path) {
                try? manager.moveItem(at: old, to: directory)
            }
            throw error
        }
    }

    /// Smaže jeden stažený model. Když se jím překládalo, přepne se na jiný stažený.
    func remove(_ variant: Variant) async {
        if active == variant { await OfflineTranslator.shared.unload() }
        try? FileManager.default.removeItem(at: Self.directory(for: variant))
        installed[variant] = nil
        guard active == variant else { return }
        active = nil
        if let next = installedVariants.last {
            activate(next)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.activeKey)
        }
    }

    var sizeOnDisk: Int64 { active.map(sizeOnDisk) ?? 0 }

    func sizeOnDisk(_ variant: Variant) -> Int64 {
        let enumerator = FileManager.default.enumerator(at: Self.directory(for: variant), includingPropertiesForKeys: [.fileSizeKey])
        var total: Int64 = 0
        while let url = enumerator?.nextObject() as? URL {
            total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }
}

/// Stahování modelu přes URLSession na pozadí.
final class ModelDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = ModelDownloader()
    static let identifier = "fuze.offline-model"

    /// Varianta, verze, stažený soubor (už přesunutý mimo dočasné místo), chyba.
    var onFinished: ((OfflineModelStore.Variant?, Int, URL?, Error?) -> Void)?
    var onProgress: ((Double) -> Void)?
    /// Dokončovací blok od systému, když aplikaci kvůli stahování probudil.
    var backgroundCompletion: (() -> Void)?

    private let lock = NSLock()
    private var downloaded: [Int: URL] = [:]

    lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    /// Existuje vydání? (Rychlý dotaz HEAD, ať se nestahuje stránka chyby.)
    func exists(_ url: URL) async throws -> Bool {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "HEAD"
        let (_, response) = try await URLSession.shared.data(for: request)
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    func start(_ url: URL, variant: OfflineModelStore.Variant, version: Int) {
        let task = session.downloadTask(with: url)
        task.taskDescription = "\(variant.rawValue)|\(version)"
        task.countOfBytesClientExpectsToReceive = variant.approximateBytes
        task.resume()
    }

    func cancel() {
        session.getAllTasks { $0.forEach { $0.cancel() } }
    }

    private static func parse(_ description: String?) -> (OfflineModelStore.Variant?, Int) {
        let parts = (description ?? "").split(separator: "|")
        return (parts.first.flatMap { OfflineModelStore.Variant(rawValue: String($0)) },
                parts.count > 1 ? Int(parts[1]) ?? 2 : 2)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : downloadTask.countOfBytesClientExpectsToReceive
        guard total > 0 else { return }
        onProgress?(min(1, Double(totalBytesWritten) / Double(total)))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // Dočasný soubor zmizí po návratu z této metody, proto se hned přesune.
        guard let status = (downloadTask.response as? HTTPURLResponse)?.statusCode, status == 200 else { return }
        let target = URL.cachesDirectory.appending(path: "model-\(downloadTask.taskIdentifier).tar")
        try? FileManager.default.removeItem(at: target)
        do {
            try FileManager.default.moveItem(at: location, to: target)
            lock.withLock { downloaded[downloadTask.taskIdentifier] = target }
        } catch {}
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (variant, version) = Self.parse(task.taskDescription)
        let file = lock.withLock { downloaded.removeValue(forKey: task.taskIdentifier) }
        let failure = error ?? (file == nil ? URLError(.badServerResponse) : nil)
        onFinished?(variant, version, file, failure)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async { [weak self] in
            self?.backgroundCompletion?()
            self?.backgroundCompletion = nil
        }
    }
}
