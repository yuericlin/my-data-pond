import Foundation

public enum PondFormat {
    /// REQ-BR-1 / REQ-DR-3: human-readable byte size, e.g. "0 B", "512 B",
    /// "1.5 KB", "2 GB". Decimal (1000-based) units, matching how drive
    /// capacities are marketed. One fractional digit, dropped when ".0".
    public static func byteSize(_ bytes: Int64) -> String {
        if bytes < 1000 {
            return "\(bytes) B"
        }
        let units = ["KB", "MB", "GB", "TB", "PB"]
        var value = Double(bytes)
        var unitIndex = -1
        while value >= 1000, unitIndex < units.count - 1 {
            value /= 1000
            unitIndex += 1
        }
        let rounded = (value * 10).rounded() / 10
        if rounded == rounded.rounded() {
            return "\(Int(rounded)) \(units[unitIndex])"
        }
        return String(format: "%.1f %@", rounded, units[unitIndex])
    }

    /// REQ-DR-3: pick free capacity from candidate readings, in order.
    /// External FAT/exFAT volumes report 0/nil for the important-usage
    /// reading, so the first positive candidate wins; 0 if none do.
    public static func freeCapacity(candidates: [Int64?]) -> Int64 {
        for candidate in candidates {
            if let candidate, candidate > 0 { return candidate }
        }
        return 0
    }

    /// REQ-DR-3: fraction of capacity in use, clamped to 0...1.
    /// Returns 0 when the total is unknown (<= 0).
    public static func capacityFraction(used: Int64, total: Int64) -> Double {
        guard total > 0 else { return 0 }
        let fraction = Double(used) / Double(total)
        if fraction < 0 { return 0 }
        if fraction > 1 { return 1 }
        return fraction
    }

    /// REQ-DR-8: segmented capacity for the Settings bar
    /// (Managed / Other / Free, like iOS storage). Nil when the
    /// total is unknown (<= 0) — the caller hides the bar.
    /// Free is clamped to 0...total and Managed to 0...used, so
    /// stale index sizes or a free reading above total can never
    /// produce a negative Other segment or fractions outside
    /// 0...1. Other is whatever used space the index does not
    /// account for.
    public static func capacitySegments(
        total: Int64, free: Int64, managed: Int64
    ) -> PondCapacitySegments? {
        guard total > 0 else { return nil }
        let freeBytes = min(max(free, 0), total)
        let usedBytes = total - freeBytes
        let managedBytes = min(max(managed, 0), usedBytes)
        return PondCapacitySegments(
            totalBytes: total,
            usedBytes: usedBytes,
            managedBytes: managedBytes,
            otherBytes: usedBytes - managedBytes,
            freeBytes: freeBytes)
    }
}

/// REQ-DR-8: one drive's capacity split for the segmented bar.
/// Byte counts always sum: managed + other + free == total.
public struct PondCapacitySegments: Equatable, Sendable {
    public var totalBytes: Int64
    public var usedBytes: Int64
    public var managedBytes: Int64
    public var otherBytes: Int64
    public var freeBytes: Int64

    public init(
        totalBytes: Int64, usedBytes: Int64, managedBytes: Int64,
        otherBytes: Int64, freeBytes: Int64
    ) {
        self.totalBytes = totalBytes
        self.usedBytes = usedBytes
        self.managedBytes = managedBytes
        self.otherBytes = otherBytes
        self.freeBytes = freeBytes
    }

    public var managedFraction: Double {
        PondFormat.capacityFraction(used: managedBytes, total: totalBytes)
    }
    public var otherFraction: Double {
        PondFormat.capacityFraction(used: otherBytes, total: totalBytes)
    }
    public var freeFraction: Double {
        PondFormat.capacityFraction(used: freeBytes, total: totalBytes)
    }
}
