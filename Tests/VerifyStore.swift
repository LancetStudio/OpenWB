import Combine
import Foundation

private final class StoreChangeCounter: @unchecked Sendable {
    var count = 0
}

@main
struct VerifyStore {
    static func main() throws {
        let first = Date(timeIntervalSince1970: 1_800_000_000)
        let end = first.addingTimeInterval(72 * 60 * 60)
        let halfway = first.addingTimeInterval(36 * 60 * 60)

        func order(_ id: String, _ number: UInt64, _ date: Date, revoked: Bool = false) -> StoreOrder {
            StoreOrder(product: id, originalID: number, start: date, signed: date, revoked: revoked)
        }

        // 1. Account scope strict isolation (empty never wildcards verified account, and anonymous cannot persist)
        precondition(StoreAccountScope(rawAccountID: "") == .anonymous)
        precondition(StoreAccountScope(rawAccountID: "acct-1") == .verified("acct-1"))
        precondition(StoreAccountScope(rawAccountID: "") != StoreAccountScope(rawAccountID: "acct-1"))
        precondition(StoreAccountScope(rawAccountID: "acct-1") != StoreAccountScope(rawAccountID: "acct-2"))
        precondition(StoreOwner(environment: "Production", scope: .anonymous).canUsePersistentCache == false)
        precondition(StoreOwner(environment: "Production", scope: .verified("acct-1")).canUsePersistentCache == true)

        // 2. Initial locked state & foreign product rejection
        var blank = StoreRecord()
        precondition(blank.access(at: first) == .locked)
        blank.merge(order("another.app.lifetime", 1, first))
        precondition(blank.access(at: first) == .locked)
        precondition(!StoreAccess.checking.allowsWork(at: first))

        // 3. 72-hour trial, clock rollback, future clock, exact expiry boundary
        var record = blank
        let trial = order(StoreID.trial, 0, first)
        record.merge(trial)
        precondition(record.access(at: first) == .trial(until: end))
        record.merge(order(StoreID.trial, 0, halfway))
        precondition(record.access(at: halfway) == .trial(until: end))

        var rollback = record
        precondition(rollback.access(at: first) == .expired)
        precondition(rollback.access(at: halfway) == .expired)

        var future = blank
        future.merge(trial)
        precondition(future.access(at: first.addingTimeInterval(-1)) == .expired)

        precondition(record.access(at: end.addingTimeInterval(-1)).allowsWork(at: end.addingTimeInterval(-1)))
        precondition(record.access(at: end) == .expired)
        record.merge(trial)
        precondition(record.access(at: first) == .expired)

        // 4. Lifetime purchase, offline persistence, revocation tombstone, replay block, repurchase
        let bought = order(StoreID.lifetime, 1, halfway)
        record.merge(bought)
        precondition(record.access(at: end) == .lifetime)
        var cached = try JSONDecoder().decode(StoreRecord.self, from: JSONEncoder().encode(record))
        precondition(cached.access(at: end) == .lifetime)

        cached.merge(order(StoreID.lifetime, 1, halfway, revoked: true))
        cached.merge(bought) // replay of revoked order must NOT resurrect unlock
        precondition(cached.access(at: end) == .revoked)

        cached.merge(order(StoreID.lifetime, 2, end)) // fresh orderID after refund
        precondition(cached.access(at: end) == .lifetime)

        // 5. Revoked trial stays expired
        var withdrawn = blank
        withdrawn.merge(trial)
        withdrawn.merge(order(StoreID.trial, 0, first, revoked: true))
        precondition(withdrawn.access(at: first) == .expired)

        // 6. StorePurchases pure read-only canWorkNow vs imperative reconcile/allowsWork
        precondition(StorePurchases.evaluateCanWork(access: .lifetime, appRejected: false, at: first))
        precondition(!StorePurchases.evaluateCanWork(access: .lifetime, appRejected: true, at: first))
        precondition(StorePurchases.evaluateCanWork(access: .trial(until: end), appRejected: false, at: halfway))
        precondition(!StorePurchases.evaluateCanWork(access: .trial(until: end), appRejected: true, at: halfway))
        precondition(!StorePurchases.evaluateCanWork(access: .trial(until: end), appRejected: false, at: end))
        precondition(!StorePurchases.evaluateCanWork(access: .checking, appRejected: false, at: first))
        precondition(!StorePurchases.evaluateCanWork(access: .locked, appRejected: false, at: first))
        precondition(!StorePurchases.evaluateCanWork(access: .expired, appRejected: false, at: first))
        precondition(!StorePurchases.evaluateCanWork(access: .revoked, appRejected: false, at: first))

        MainActor.assumeIsolated {
            let store = StorePurchases()
            let changes = StoreChangeCounter()
            let cancellable = store.objectWillChange.sink { _ in
                changes.count += 1
            }
            defer { cancellable.cancel() }

            precondition(store.access == .checking && !store.appRejected)
            precondition(!store.canWorkNow)
            precondition(store.access == .checking && changes.count == 0, "canWorkNow must be pure and non-mutating")
            precondition(!store.allowsWork())
            precondition(store.access == .checking && changes.count == 0)

            _ = store.reconcile()
            precondition(store.access == .locked && changes.count == 1)
            precondition(!store.canWorkNow && changes.count == 1)
            precondition(!store.allowsWork() && changes.count == 1)

            // Outside the App Store bundle, start() marks appRejected synchronously without touching StoreKit/Keychain.
            store.start()
            precondition(store.appRejected && store.access == .locked && !store.canWorkNow && !store.allowsWork())
        }

        print("PASS: StoreKit trial boundary, account scope isolation, rollback, refund tombstones, replay, repurchase & pure canWorkNow")
    }
}
