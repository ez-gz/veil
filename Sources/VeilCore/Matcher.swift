import Foundation
import CoreGraphics

public struct Secret {
    public let label: String
    public let value: String
    public init(label: String, value: String) { self.label = label; self.value = value }
}

public struct Match: Equatable {
    /// UTF-16 offsets, as required by macOS accessibility text ranges.
    public var range: NSRange
    public var labels: Set<String>
}

public struct Matcher {
    public let threshold: Int
    private static let base: UInt64 = 257
    private let fragments: [UInt64: [([UInt8], Set<String>)]]
    private let leadingPower: UInt64

    public init(secrets: [Secret], threshold: Int = 6) throws {
        guard (1...1024).contains(threshold) else { throw ConfigurationError("Choose a minimum match length from 1 to 1024 characters.") }
        self.threshold = threshold
        var power: UInt64 = 1
        for _ in 1..<threshold { power = power &* Self.base }
        leadingPower = power
        var index: [UInt64: [([UInt8], Set<String>)]] = [:]
        for secret in secrets {
            guard !secret.label.trimmingCharacters(in: .whitespaces).isEmpty else {
                throw ConfigurationError("Each secret needs a label.")
            }
            guard secret.value.utf8.allSatisfy({ $0 >= 33 && $0 <= 126 }), secret.value.utf8.count >= threshold else {
                throw ConfigurationError("Secret ‘\(secret.label)’ must contain at least \(threshold) printable ASCII characters without spaces.")
            }
            let characters = Array(secret.value.utf8)
            var hash: UInt64 = 0
            for end in characters.indices {
                if end >= threshold {
                    hash = hash &- (UInt64(characters[end - threshold]) &* power)
                }
                hash = (hash &* Self.base) &+ UInt64(characters[end])
                guard end >= threshold - 1 else { continue }
                let fragment = characters[(end - threshold + 1)...end]
                if let entry = index[hash]?.firstIndex(where: { $0.0.elementsEqual(fragment) }) {
                    index[hash]![entry].1.insert(secret.label)
                } else {
                    index[hash, default: []].append((Array(fragment), [secret.label]))
                }
            }
        }
        fragments = index
    }

    public func matches(in text: String, offset: Int = 0) -> [Match] {
        guard !fragments.isEmpty else { return [] }
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: threshold) { window in
            var matches: [Match] = []
            var hash: UInt64 = 0
            var runLength = 0
            var slot = 0
            for (end, unit) in text.utf16.enumerated() {
                guard (33...126).contains(unit) else {
                    hash = 0; runLength = 0; slot = 0
                    continue
                }
                if runLength == threshold {
                    hash = hash &- (UInt64(window[slot]) &* leadingPower)
                } else {
                    runLength += 1
                }
                window[slot] = UInt8(unit)
                slot += 1
                if slot == threshold { slot = 0 }
                hash = (hash &* Self.base) &+ UInt64(unit)
                guard runLength == threshold, let entries = fragments[hash] else { continue }
                for (bytes, labels) in entries {
                    guard bytes.indices.allSatisfy({ index in
                        let position = slot + index
                        return bytes[index] == window[position < threshold ? position : position - threshold]
                    }) else { continue }
                    let next = NSRange(location: offset + end - threshold + 1, length: threshold)
                    let last = matches.count - 1
                    if last >= 0, NSMaxRange(matches[last].range) >= next.location {
                        matches[last].range = NSUnionRange(matches[last].range, next)
                        matches[last].labels.formUnion(labels)
                    } else {
                        matches.append(Match(range: next, labels: labels))
                    }
                    break
                }
            }
            return matches
        }
    }
}

public struct AppScope {
    public var allApps: Bool
    public var bundleIDs: Set<String>

    public init(allApps: Bool, bundleIDs: Set<String>) {
        self.allApps = allApps
        self.bundleIDs = bundleIDs
    }

    public func allows(_ bundleID: String?, excluding ownBundleID: String) -> Bool {
        guard let bundleID, bundleID != ownBundleID else { return false }
        return allApps || bundleIDs.contains(bundleID)
    }
}

public struct ConfigurationError: LocalizedError {
    public let errorDescription: String?
    public init(_ message: String) { errorDescription = message }
}

public enum Geometry {
    /// AX is top-left based; AppKit uses the primary display's bottom-left origin.
    public static func appKitRect(_ ax: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: ax.minX, y: primaryHeight - ax.maxY, width: ax.width, height: ax.height)
    }
}
