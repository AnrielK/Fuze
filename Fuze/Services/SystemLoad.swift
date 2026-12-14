import Foundation
import SwiftUI
import UIKit
import Darwin

/// Zátěž zařízení během přehrávání (diagnostika), stejně měřená pro všechny přehrávače,
/// aby se daly porovnat: procesor celé appky, GPU (pokud ho iOS prozradí), paměť, teplota
/// a vybíjení baterie. Výsledky se průběžně ukládají (SystemLoad.Result, Nastavení → Diagnostika).
/// iOS appce neprozradí její vlastní spotřebu ve wattech; vybíjení baterie je nejbližší náhrada
/// (měří celý telefon, takže porovnávat se stejným jasem a bez nabíjení).
@MainActor
@Observable
final class SystemLoad {
    /// Procesor teď (100 % = jedno jádro naplno) a průměr od začátku měření.
    private(set) var cpu: Double = 0
    private(set) var cpuAverage: Double = 0
    /// Vytížení GPU celého telefonu (%, ne jen appky); nil = iOS ho nedá.
    private(set) var gpu: Double?
    private(set) var gpuAverage: Double?
    /// Paměť appky (phys_footprint, totéž co Xcode ukazuje jako Memory), MB; a nejvíc za měření.
    private(set) var memory: Double = 0
    private(set) var memoryPeak: Double = 0
    private(set) var thermal = ProcessInfo.processInfo.thermalState
    private(set) var battery: Float = -1
    private(set) var charging = false
    /// Pokles baterie od začátku měření (%) a z toho úbytek za hodinu.
    private(set) var batteryDrop: Double = 0
    private(set) var drainPerHour: Double?
    /// Vybíjení změřené mezi dvěma změnami úrovně (přesné), jinak jen hrubý odhad.
    private(set) var drainExact = false
    private(set) var measured: TimeInterval = 0

    private var lastCPU: Double?
    private var lastTime: Double?
    private var startCPU: Double?
    private var startTime: Double?
    private var gpuSum: Double = 0
    private var gpuSamples = 0
    private var batteryStart: (level: Float, time: Double)?
    /// Kdy iOS poprvé a naposled ohlásil změnu úrovně (appka ji dostává jen po 5 %).
    private var firstStep: (level: Float, time: Double)?
    private var lastStep: (level: Float, time: Double)?
    private var result: Result?
    private var lastSave: Double = 0
    private var runs = 0

    /// Měří, dokud běží úloha (`.task { await load.run(player:title:) }`). Když SwiftUI úlohu
    /// zruší a spustí znovu (přeskládání obrazovky), měření pokračuje, nic se nenuluje.
    func run(player: String, title: String, interval: Duration = .seconds(2)) async {
        Self.enableBatteryMonitoring()
        runs += 1
        defer {
            runs -= 1
            if runs == 0 { save(force: true) }
        }
        if result == nil {
            result = Result(id: UUID(), date: .now, player: player, title: title)
        }
        result?.player = player
        while !Task.isCancelled {
            sample()
            try? await Task.sleep(for: interval)
        }
    }

    /// Sledování baterie se zapne jednou a už se nevypíná (vypínání při přeskládání
    /// zobrazení vracelo úroveň -1 a měření vybíjení se pořád nulovalo).
    private static var batteryMonitoring = false
    private static func enableBatteryMonitoring() {
        guard !batteryMonitoring else { return }
        batteryMonitoring = true
        UIDevice.current.isBatteryMonitoringEnabled = true
    }

    private func sample() {
        let now = ProcessInfo.processInfo.systemUptime
        let cpuTime = Self.processCPUTime()
        if let lastCPU, let lastTime, now - lastTime > 0.5 {
            cpu = (cpuTime - lastCPU) / (now - lastTime) * 100
        }
        lastCPU = cpuTime
        lastTime = now
        if startCPU == nil { startCPU = cpuTime; startTime = now }
        if let startCPU, let startTime, now - startTime > 0.5 {
            cpuAverage = (cpuTime - startCPU) / (now - startTime) * 100
            measured = now - startTime
        }
        if let value = GPUStatistics.utilization() {
            gpu = value
            gpuSum += value
            gpuSamples += 1
            gpuAverage = gpuSum / Double(gpuSamples)
        }
        memory = Self.footprint() / 1_048_576
        memoryPeak = max(memoryPeak, memory)
        thermal = ProcessInfo.processInfo.thermalState

        let device = UIDevice.current
        let level = device.batteryLevel
        let nowCharging = device.batteryState == .charging || device.batteryState == .full
        // Neznámá úroveň (-1) je jen výpadek čtení: nic nenulovat, počkat na další vzorek.
        if level >= 0 {
            battery = level
            if nowCharging != charging {
                batteryStart = nil; firstStep = nil; lastStep = nil; drainPerHour = nil; batteryDrop = 0
            }
            charging = nowCharging
            if !charging {
                if let start = batteryStart {
                    batteryDrop = max(0, Double(start.level - level) * 100)
                    // iOS dává appce úroveň jen po 5 %. Přesně jde měřit jen mezi dvěma okamžiky,
                    // kdy se hodnota změnila; do té doby odhad od začátku (podhodnocený).
                    if level < (lastStep?.level ?? start.level) {
                        if firstStep == nil { firstStep = (level, now) }
                        lastStep = (level, now)
                    }
                    if let firstStep, let lastStep, lastStep.time - firstStep.time > 60 {
                        drainPerHour = Double(firstStep.level - lastStep.level) * 100 / ((lastStep.time - firstStep.time) / 3600)
                        drainExact = true
                    } else if batteryDrop > 0 {
                        drainPerHour = batteryDrop / ((now - start.time) / 3600)
                        drainExact = false
                    } else {
                        drainPerHour = nil
                    }
                } else {
                    batteryStart = (level, now)
                }
            }
        }
        save(force: false)
    }

    /// Průběžně (jednou za minutu a na konci) uloží výsledek, ať se dají přehrávače porovnat.
    private func save(force: Bool) {
        guard var result, measured >= 60 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastSave >= 60 else { return }
        lastSave = now
        result.minutes = measured / 60
        result.cpu = cpuAverage
        result.gpu = gpuAverage
        result.memory = memoryPeak
        result.batteryDrop = charging ? nil : batteryDrop
        result.drainPerHour = charging ? nil : drainPerHour
        result.drainExact = drainExact
        result.charging = charging
        result.hot = result.hot || thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        self.result = result
        Result.store(result)
    }

    /// Procesorový čas celé appky (všechna vlákna včetně skončených), sekundy.
    private static func processCPUTime() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    private static func footprint() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) : 0
    }

    /// Řádky do diagnostiky.
    var summary: String {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        var lines = [String(format: "zátěž: CPU %.0f %% · průměr %.0f %% (100 %% = 1 jádro, max %d00 %%)", cpu, cpuAverage, cores)]
        if let gpu, let gpuAverage {
            lines.append(String(format: "GPU %.0f %% · průměr %.0f %% (celý telefon) · paměť %.0f MB", gpu, gpuAverage, memory))
        } else {
            lines.append(String(format: "GPU: iOS nedá · paměť %.0f MB", memory))
        }
        let temperature: String = switch thermal {
        case .nominal: "normální"
        case .fair: "zvýšená"
        case .serious: "vysoká (iOS už brzdí výkon)"
        case .critical: "kritická"
        @unknown default: "?"
        }
        var energy = "teplota \(temperature)"
        if battery >= 0 {
            energy += String(format: " · baterie %.0f %%", battery * 100)
            if charging {
                energy += " (nabíjí se, vybíjení neměřím)"
            } else if let drainPerHour {
                energy += String(format: " · −%.0f %% · vybíjení %@%.0f %%/h", batteryDrop,
                                 drainExact ? "" : "≈", drainPerHour)
                if !drainExact { energy += " (přesně po dalším poklesu o 5 %)" }
            } else {
                energy += " · vybíjení: čekám na pokles (iOS hlásí baterii appce jen po 5 %)"
            }
        }
        lines.append(energy + " · měřeno \(Int(measured / 60)) min")
        return lines.joined(separator: "\n")
    }

    /// Uložený výsledek jednoho přehrávání (Nastavení → Diagnostika → Výsledky měření).
    struct Result: Codable, Identifiable {
        let id: UUID
        let date: Date
        var player: String
        let title: String
        var minutes: Double = 0
        var cpu: Double = 0
        var gpu: Double?
        var memory: Double = 0
        var batteryDrop: Double?
        var drainPerHour: Double?
        var drainExact: Bool?
        var charging = false
        var hot = false

        static let key = "diagnosticsLoadResults"

        static func all() -> [Result] {
            guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
            return (try? JSONDecoder().decode([Result].self, from: data)) ?? []
        }

        static func store(_ result: Result) {
            var items = all().filter { $0.id != result.id }
            items.insert(result, at: 0)
            if let data = try? JSONEncoder().encode(Array(items.prefix(40))) {
                UserDefaults.standard.set(data, forKey: key)
            }
        }

        static func clear() { UserDefaults.standard.removeObject(forKey: key) }
    }
}

/// Vytížení GPU z IOKit (IOAccelerator → PerformanceStatistics → „Device Utilization %“).
/// Na iOS to není veřejné rozhraní: funkce se hledají za běhu a když je sandbox nepustí,
/// vrací nil a diagnostika napíše, že GPU iOS nedá.
enum GPUStatistics {
    private typealias Matching = @convention(c) (UnsafePointer<CChar>) -> Unmanaged<CFDictionary>?
    private typealias GetService = @convention(c) (mach_port_t, CFDictionary) -> UInt32
    private typealias CreateProperty = @convention(c) (UInt32, CFString, CFAllocator?, UInt32) -> Unmanaged<CFTypeRef>?

    private static let functions: (GetService, CreateProperty, Matching)? = {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY),
              let matching = dlsym(handle, "IOServiceMatching"),
              let get = dlsym(handle, "IOServiceGetMatchingService"),
              let property = dlsym(handle, "IORegistryEntryCreateCFProperty") else { return nil }
        return (unsafeBitCast(get, to: GetService.self), unsafeBitCast(property, to: CreateProperty.self),
                unsafeBitCast(matching, to: Matching.self))
    }()

    nonisolated(unsafe) private static var service: UInt32 = 0
    nonisolated(unsafe) private static var unavailable = false

    static func utilization() -> Double? {
        guard !unavailable, let functions else { return nil }
        let (get, property, matching) = functions
        if service == 0 {
            // IOServiceGetMatchingService si slovník převezme (uvolní ho sám).
            guard let dict = matching("IOAccelerator") else { unavailable = true; return nil }
            service = get(0, dict.takeUnretainedValue())
            guard service != 0 else { unavailable = true; return nil }
        }
        guard let value = property(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [String: Any] else { unavailable = true; return nil }
        for key in ["Device Utilization %", "GPU Activity(%)", "Renderer Utilization %"] {
            if let number = value[key] as? NSNumber { return number.doubleValue }
        }
        unavailable = true
        return nil
    }
}

/// Stejný panel zátěže pro přehrávače VLC a AetherEngine (mpv ho má v diagnostice).
struct SystemLoadOverlay: View {
    let load: SystemLoad
    /// Řádky přehrávače nad zátěží; čtou se při každém obnovení zátěže (2 s).
    let text: () -> String

    var body: some View {
        Text(text() + "\n" + load.summary)
            .font(.caption2.monospaced())
            .foregroundStyle(.white)
            .padding(8)
            .background(.black.opacity(0.6), in: .rect(cornerRadius: 8))
            .padding(.top, 60)
            .padding(.leading)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .allowsHitTesting(false)
    }
}

/// Uložené výsledky měření, nejnovější nahoře (Nastavení → Přehrávač → Diagnostika).
struct LoadResultsView: View {
    @State private var results = SystemLoad.Result.all()

    var body: some View {
        List {
            if results.isEmpty {
                Text("Zatím nic. Zapni diagnostiku a přehrávej aspoň minutu; výsledek se ukládá průběžně.")
                    .foregroundStyle(.secondary)
            }
            ForEach(results) { result in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(result.player).font(.fuzeRowTitle)
                        Spacer()
                        Text(result.date.formatted(Date.FormatStyle(locale: Locale(identifier: "cs_CZ")).day().month().hour().minute()))
                            .font(.fuzeMeta).foregroundStyle(.secondary)
                    }
                    Text(result.title).font(.fuzeSubtitle).lineLimit(1)
                    Text(line(result)).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Výsledky měření")
        .toolbar {
            if !results.isEmpty {
                Button("Smazat", role: .destructive) {
                    SystemLoad.Result.clear()
                    results = []
                }
            }
        }
    }

    private func line(_ r: SystemLoad.Result) -> String {
        var parts = [String(format: "%.0f min", r.minutes), String(format: "CPU ø %.0f %%", r.cpu)]
        if let gpu = r.gpu { parts.append(String(format: "GPU ø %.0f %%", gpu)) }
        parts.append(String(format: "paměť max %.0f MB", r.memory))
        if r.charging {
            parts.append("nabíjel se")
        } else if let drop = r.batteryDrop {
            parts.append(String(format: "baterie −%.0f %%", drop)
                         + (r.drainPerHour.map { String(format: " (%@%.0f %%/h)", r.drainExact == true ? "" : "≈", $0) } ?? ""))
        }
        if r.hot { parts.append("přehřátý") }
        return parts.joined(separator: " · ")
    }
}

/// Log AetherEngine z posledního přehrávání (zapisuje ho AetherBridge do Caches), ke sdílení.
struct EngineLogView: View {
    private let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("aetherengine.log")
    @State private var text = ""

    var body: some View {
        ScrollView {
            Text(text.isEmpty ? "Prázdné. Pusť video v AetherEngine (log se píše při každém přehrávání)." : text)
                .font(.caption2.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .navigationTitle("Log AetherEngine")
        .toolbar {
            if !text.isEmpty { ShareLink(item: url) }
        }
        .task {
            // Na obrazovku začátek (načtení a volba cesty) a kousek konce; celý soubor jde
            // poslat tlačítkem Sdílet (přiložit jako soubor).
            let all = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            text = all.count > 60_000
                ? String(all.prefix(50_000)) + "\n\n… (zkráceno, celý log přes Sdílet) …\n\n" + String(all.suffix(10_000))
                : all
        }
    }
}
