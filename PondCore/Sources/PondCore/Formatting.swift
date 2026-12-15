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
}
