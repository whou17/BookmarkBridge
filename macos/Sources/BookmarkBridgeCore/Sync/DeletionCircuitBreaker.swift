import Foundation

public struct CircuitBreakerConfig: Codable, Equatable, Sendable {
    public var maxDeleteCount: Int
    public var maxDeleteRatio: Double

    public init(maxDeleteCount: Int = 10, maxDeleteRatio: Double = 0.15) {
        self.maxDeleteCount = maxDeleteCount
        self.maxDeleteRatio = maxDeleteRatio
    }
}

public struct CircuitBreakerTrip: Equatable, Identifiable, Sendable {
    public let id: String
    public let targetSide: SyncSource
    public let deleteCount: Int
    public let existingCount: Int
    public let deleteRatio: Double
    public let previews: [DeletionPreviewItem]

    public init(
        id: String = UUID().uuidString,
        targetSide: SyncSource,
        deleteCount: Int,
        existingCount: Int,
        deleteRatio: Double,
        previews: [DeletionPreviewItem]
    ) {
        self.id = id
        self.targetSide = targetSide
        self.deleteCount = deleteCount
        self.existingCount = existingCount
        self.deleteRatio = deleteRatio
        self.previews = previews
    }
}

public enum CircuitBreakerAssessment: Equatable, Sendable {
    case safe
    case tripped([CircuitBreakerTrip])
}

/// Prevents catastrophic mass deletion caused by cloud-sync hiccups or accidental folder wipes.
/// Trips when deletes targeting a browser exceed BOTH `maxDeleteCount` AND `maxDeleteRatio`.
public struct DeletionCircuitBreaker: Sendable {
    public let config: CircuitBreakerConfig

    public init(config: CircuitBreakerConfig = CircuitBreakerConfig()) {
        self.config = config
    }

    public func evaluate(
        chromeDeletePreviews: [DeletionPreviewItem],
        existingChromeCount: Int,
        safariDeletePreviews: [DeletionPreviewItem],
        existingSafariCount: Int
    ) -> CircuitBreakerAssessment {
        var trips: [CircuitBreakerTrip] = []

        if let chromeTrip = checkSide(
            side: .chrome,
            previews: chromeDeletePreviews,
            existingCount: existingChromeCount
        ) {
            trips.append(chromeTrip)
        }

        if let safariTrip = checkSide(
            side: .safari,
            previews: safariDeletePreviews,
            existingCount: existingSafariCount
        ) {
            trips.append(safariTrip)
        }

        return trips.isEmpty ? .safe : .tripped(trips)
    }

    private func checkSide(
        side: SyncSource,
        previews: [DeletionPreviewItem],
        existingCount: Int
    ) -> CircuitBreakerTrip? {
        let count = previews.count
        guard count > config.maxDeleteCount else { return nil }
        let denom = max(existingCount, 1)
        let ratio = Double(count) / Double(denom)
        guard ratio > config.maxDeleteRatio else { return nil }

        return CircuitBreakerTrip(
            targetSide: side,
            deleteCount: count,
            existingCount: existingCount,
            deleteRatio: ratio,
            previews: previews
        )
    }
}
