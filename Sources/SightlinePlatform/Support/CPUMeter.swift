import Darwin
import Foundation

/// Measures this process's CPU usage (percent of one core) between successive calls to `sample()`.
public struct CPUMeter: Sendable {
    private var lastCPUSeconds: Double
    private var lastWall: Double

    public init() {
        lastCPUSeconds = Self.processCPUSeconds()
        lastWall = ProcessInfo.processInfo.systemUptime
    }

    /// CPU percent since the previous sample (100 = one full core).
    public mutating func sample() -> Double {
        let cpu = Self.processCPUSeconds()
        let wall = ProcessInfo.processInfo.systemUptime
        let dWall = wall - lastWall
        let dCPU = cpu - lastCPUSeconds
        lastCPUSeconds = cpu
        lastWall = wall
        guard dWall > 0 else { return 0 }
        return max(0, dCPU / dWall * 100)
    }

    /// User + system CPU time consumed by this process so far.
    public static func processCPUSeconds() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }
}
