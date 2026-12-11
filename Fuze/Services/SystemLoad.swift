import Foundation
import SwiftUI
import UIKit
import Darwin

/// Zátěž zařízení během přehrávání (diagnostika), stejně měřená pro všechny přehrávače,
/// aby se daly porovnat: procesor celé appky, paměť, teplota a vybíjení baterie.
/// iOS appce neprozradí její vlastní spotřebu ve wattech ani vytížení GPU; vybíjení baterie
/// je nejbližší náhrada (měří celý telefon, takže porovnávat se stejným jasem a bez nabíjení).
@MainActor
@Observable
final class SystemLoad {
    /// Procesor teď (100 % = jedno jádro naplno) a průměr od začátku přehrávání.
    private(set) var cpu: Double = 0
    private(set) var cpuAverage: Double = 0
    /// Paměť appky (phys_footprint, totéž co Xcode ukazuje jako Memory), MB.
    private(set) var memory: Double = 0
    private(set) var thermal = ProcessInfo.processInfo.thermalState
    private(set) var battery: Float = -1
    private(set) var charging = false
    /// Úbytek baterie v % za hodinu od začátku měření (bez nabíjení, po prvním procentu).
    private(set) var drainPerHour: Double?
    private(set) var measured: TimeInterval = 0

    private var lastCPU: Double?
    private var lastTime: Double?
    private var startCPU: Double?
    private var startTime: Double?
    private var batteryStart: (level: Float, time: Double)?

    /// Měří, dokud běží úloha (`.task { await load.run() }`).
    func run(interval: Duration = .seconds(2)) async {
        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = true
        defer { device.isBatteryMonitoringEnabled = false }
        while !Task.isCancelled {
            sample()
            try? await Task.sleep(for: interval)
        }
    }

    private func sample() {
        let now = ProcessInfo.processInfo.systemUptime
        let cpuTime = Self.processCPUTime()
        if let lastCPU, let lastTime, now > lastTime {
            cpu = (cpuTime - lastCPU) / (now - lastTime) * 100
        }
        lastCPU = cpuTime
        lastTime = now
        if startCPU == nil { startCPU = cpuTime; startTime = now }
        if let startCPU, let startTime, now - startTime > 0.5 {
            cpuAverage = (cpuTime - startCPU) / (now - startTime) * 100
            measured = now - startTime
        }
        memory = Self.footprint() / 1_048_576
        thermal = ProcessInfo.processInfo.thermalState

        let device = UIDevice.current
        battery = device.batteryLevel
        let nowCharging = device.batteryState == .charging || device.batteryState == .full
        if nowCharging != charging || battery < 0 { batteryStart = nil; drainPerHour = nil }
        charging = nowCharging
        guard !charging, battery >= 0 else { return }
        if let start = batteryStart {
            let drop = Double(start.level - battery) * 100
            let hours = (now - start.time) / 3600
            // Úroveň baterie skáče po procentech; dokud neklesne aspoň o jedno, nic neříká.
            drainPerHour = drop >= 1 && hours > 0 ? drop / hours : nil
        } else {
            batteryStart = (battery, now)
        }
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

    /// Dva řádky do diagnostiky.
    var summary: String {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        var lines = [String(format: "zátěž: CPU %.0f %% · průměr %.0f %% (100 %% = 1 jádro, max %d00 %%) · paměť %.0f MB",
                            cpu, cpuAverage, cores, memory)]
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
                energy += String(format: " · vybíjení %.1f %%/h", drainPerHour)
            } else {
                energy += " · vybíjení: čekám na pokles o 1 %"
            }
        }
        let minutes = Int(measured / 60)
        lines.append(energy + " · měřeno \(minutes) min")
        return lines.joined(separator: "\n")
    }
}

/// Stejný panel zátěže pro přehrávače VLC a AetherEngine (mpv ho má v diagnostice).
struct SystemLoadOverlay: View {
    let title: String
    let load: SystemLoad

    var body: some View {
        Text(title + "\n" + load.summary)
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
