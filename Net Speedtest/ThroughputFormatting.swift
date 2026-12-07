import Foundation

enum ThroughputFormatting {
    static func bitsPerSecondText(_ bitsPerSecond: Double) -> String {
        let clampedValue = max(0, bitsPerSecond)

        if clampedValue >= 1_000_000_000 {
            return String(format: "%.2f Gbps", clampedValue / 1_000_000_000)
        }

        if clampedValue >= 1_000_000 {
            return String(format: "%.1f Mbps", clampedValue / 1_000_000)
        }

        return String(format: "%.1f Kbps", clampedValue / 1_000)
    }

    static func compactBitsPerSecondText(_ bitsPerSecond: Double) -> String {
        let clampedValue = max(0, bitsPerSecond)

        if clampedValue >= 1_000_000_000 {
            return String(format: "%.2fG", clampedValue / 1_000_000_000)
        }

        if clampedValue >= 1_000_000 {
            return String(format: "%.0fM", clampedValue / 1_000_000)
        }

        return String(format: "%.0fK", clampedValue / 1_000)
    }

    static func gigabytesText(bytes: Int64) -> String {
        String(format: "%.4f GB", Double(max(0, bytes)) / 1_000_000_000)
    }
}
