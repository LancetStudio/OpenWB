#if MAGICWB_APPSTORE
import Foundation

enum StoreID {
    static let bundle = "com.siweili.product0003"
    static let trial = bundle + ".trial3days"
    static let lifetime = bundle + ".lifetime"
    static let products = [trial, lifetime]
    static let duration: TimeInterval = 72 * 3600
    static let environments: Set<String> = ["Production", "Sandbox", "Xcode"]
}

enum StoreAccess: Equatable, Sendable {
    case checking, locked, expired, revoked, lifetime
    case trial(until: Date)

    func allowsWork(at now: Date) -> Bool {
        switch self {
        case .lifetime:
            return true
        case .trial(let end):
            return now >= end.addingTimeInterval(-StoreID.duration) && now < end
        default:
            return false
        }
    }
}

/// Snapshot of a StoreKit-verified non-consumable transaction.
/// Never construct from an unverified StoreKit result.
struct StoreOrder: Sendable {
    let product: String
    let originalID: UInt64
    let start: Date
    let signed: Date
    let revoked: Bool
}

/// Strict owner scope: an empty/anonymous account never wildcards a verified account.
enum StoreAccountScope: Hashable, Sendable {
    case verified(String)
    case anonymous

    init(rawAccountID: String) {
        let trimmed = rawAccountID.trimmingCharacters(in: .whitespacesAndNewlines)
        self = trimmed.isEmpty ? .anonymous : .verified(trimmed)
    }

    var keyComponent: String {
        switch self {
        case .verified(let id): return "acct:\(id)"
        case .anonymous: return "anon"
        }
    }
}

/// Scoped to one app, one StoreKit environment, and one Apple account scope.
/// Empty entitlement queries do not erase a verified purchase; only a verified revocation does.
struct StoreRecord: Codable, Equatable, Sendable {
    private(set) var lifetime: Set<UInt64> = []
    private(set) var refunds: Set<UInt64> = []
    private(set) var trialStart: Date?
    private(set) var highWater: Date?
    private(set) var expired = false

    mutating func merge(_ order: StoreOrder) {
        guard StoreID.products.contains(order.product) else { return }
        if order.product == StoreID.lifetime {
            if order.revoked {
                refunds.insert(order.originalID)
                lifetime.remove(order.originalID)
                expired = true
            } else if !refunds.contains(order.originalID) {
                lifetime.insert(order.originalID)
            }
        } else {
            if order.revoked { expired = true }
            guard order.start.timeIntervalSince1970 > 0, order.start <= order.signed else { return }
            trialStart = min(trialStart ?? order.start, order.start)
            highWater = max(highWater ?? order.signed, order.signed)
        }
    }

    mutating func access(at now: Date) -> StoreAccess {
        if !lifetime.isEmpty { return .lifetime }
        if !refunds.isEmpty { return .revoked }
        if expired { return .expired }
        guard let start = trialStart else { return .locked }
        let end = start.addingTimeInterval(StoreID.duration)
        let latest = max(highWater ?? start, now)
        guard now >= start, now >= latest.addingTimeInterval(-300), latest < end else {
            expired = true
            return .expired
        }
        highWater = latest
        return .trial(until: end)
    }
}
#endif
