import Combine
import Foundation

private final class StoreChangeCounter: @unchecked Sendable {
    var count = 0
}

@main
struct VerifyStore {
    static func main() async throws {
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

        await MainActor.run {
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
            // P2-2: Unlock button disabled when appRejected
            precondition(!store.canBuy && !store.canTry && store.notice != nil)
        }

        // 7. P1-1: Single-flight coalesced refresh prevents early return on stale state and preserves queued transactions
        try await testCoalescedConcurrentRefresh()

        // 8. P1-1: Mid-cycle mutation/revocation discards stale active-trial snapshot without ever publishing it
        try await testMidCycleRevocationDiscardsStaleTrialSnapshot()

        // 9. P1-2: Hung refresh timeout detaches inFlightRefresh, advances refreshEpoch, blocks late commits, and unblocks Retry
        try await testHungRefreshTimeoutDetachesEpochAndUnblocksRetry()

        // 10. P1-4: L10n headless fallback & locale-matched date formatting
        precondition(L10n.tr("恢复购买") == "恢复购买")
        let zhTrial = L10n.fmt("试用至 %@", L10n.formatDate(end, language: .zhHans))
        let enDate = L10n.formatDate(end, language: .english)
        precondition(zhTrial.hasPrefix("试用至 ") && !enDate.isEmpty)

        print("PASS: StoreKit trial boundary, account scope isolation, rollback, refund tombstones, replay, repurchase, pure canWorkNow, coalesced refresh, stale-snapshot discard, timeout epoch detachment & L10n")
    }

    @MainActor
    static func testCoalescedConcurrentRefresh() async throws {
        let store = StorePurchases()
        var pendingKeys: Set<String> = []
        var activeCycles = 0
        var maxConcurrentCycles = 0
        var totalCycles = 0
        var staleAppRejected = true
        var committedAccess: StoreAccess = .locked
        var cycle1Gate: CheckedContinuation<Void, Never>?
        var cycle1StartedGate: CheckedContinuation<Void, Never>?

        @MainActor
        func simulatedRefreshCycle(_ epoch: UInt64) async {
            guard store.isCurrentRefreshEpoch(epoch) else { return }
            totalCycles += 1
            let cycleNumber = totalCycles
            activeCycles += 1
            maxConcurrentCycles = max(maxConcurrentCycles, activeCycles)
            defer { activeCycles -= 1 }

            // Snapshot pending keys at start of cycle (mirrors StorePurchases.performRefreshCycle step 2)
            let snapshotKeys = pendingKeys
            if cycleNumber == 1 {
                cycle1StartedGate?.resume()
                cycle1StartedGate = nil
                await withCheckedContinuation { cont in
                    cycle1Gate = cont
                }
                // Cycle 1 ran before the transaction arrived; it must not delete newly queued keys.
                return
            }

            // Cycle 2 runs after Cycle 1 finishes because refreshPending was coalesced.
            staleAppRejected = false
            if snapshotKeys.contains("tx-lifetime-1") {
                committedAccess = .lifetime
                pendingKeys.remove("tx-lifetime-1")
            }
        }

        // Start Cycle 1 (e.g. foreground scenePhase refresh)
        let scenePhaseTask = Task { @MainActor in
            await store.runCoalescedRefresh { epoch in await simulatedRefreshCycle(epoch) }
        }
        await withCheckedContinuation { cont in
            if totalCycles >= 1 {
                cont.resume()
            } else {
                cycle1StartedGate = cont
            }
        }

        // While Cycle 1 is suspended, receive() queues a verified transaction and calls refresh(),
        // and restore() concurrently calls refresh().
        pendingKeys.insert("tx-lifetime-1")
        store.noteRefreshStateChanged()
        var receiveSawStaleState = false
        var restoreSawStaleState = false

        let receiveTask = Task { @MainActor in
            let completed = await store.runCoalescedRefresh { epoch in await simulatedRefreshCycle(epoch) }
            if !completed || staleAppRejected || pendingKeys.contains("tx-lifetime-1") || committedAccess != .lifetime {
                receiveSawStaleState = true
            }
            return completed
        }
        let restoreTask = Task { @MainActor in
            let completed = await store.runCoalescedRefresh { epoch in await simulatedRefreshCycle(epoch) }
            if !completed || committedAccess != .lifetime {
                restoreSawStaleState = true
            }
            return completed
        }

        // Yield so both concurrent callers register with inFlightRefresh before Cycle 1 resumes.
        await Task.yield()
        await Task.yield()
        precondition(totalCycles == 1 && pendingKeys.contains("tx-lifetime-1"))

        // Release Cycle 1; coalesced loop must run Cycle 2 before ANY caller resumes.
        cycle1Gate?.resume()
        cycle1Gate = nil

        let sceneCompleted = await scenePhaseTask.value
        let receiveCompleted = await receiveTask.value
        let restoreCompleted = await restoreTask.value

        precondition(sceneCompleted && receiveCompleted && restoreCompleted)
        precondition(maxConcurrentCycles == 1, "Coalesced refresh allowed overlapping cycles")
        precondition(totalCycles == 2, "Expected 2 coalesced cycles, got \(totalCycles)")
        precondition(!receiveSawStaleState, "receive() resumed on stale state or failed to consume queued transaction")
        precondition(!restoreSawStaleState, "restore() resumed on stale locked state")
        precondition(!staleAppRejected && committedAccess == .lifetime && pendingKeys.isEmpty)
    }

    @MainActor
    static func testMidCycleRevocationDiscardsStaleTrialSnapshot() async throws {
        let anonOwner = StoreOwner(environment: "Production", scope: .anonymous)
        let now = Date()
        let trialStart = now.addingTimeInterval(-3600)
        let activeTrialItem = StorePurchases.VerifiedRefreshItem(
            owner: anonOwner,
            order: StoreOrder(product: StoreID.trial, originalID: 10, start: trialStart, signed: trialStart, revoked: false),
            revisionKey: "tx-trial-active"
        )
        let revokedTrialItem = StorePurchases.VerifiedRefreshItem(
            owner: anonOwner,
            order: StoreOrder(product: StoreID.trial, originalID: 10, start: trialStart, signed: now, revoked: true),
            revisionKey: "tx-trial-revoked"
        )

        // Sub-case A: Trial revocation + coalesced refresh arrive while Cycle 1 is suspended awaiting Transaction.latest.
        do {
            let store = StorePurchases()
            var publishedAccesses: [StoreAccess] = []
            let cancellable = store.$access.sink { publishedAccesses.append($0) }
            defer { cancellable.cancel() }

            var pendingItems: [String: StorePurchases.VerifiedRefreshItem] = [
                activeTrialItem.revisionKey: activeTrialItem
            ]
            var finishedKeysByCycle: [Int: Set<String>] = [:]
            var totalCycles = 0
            var cycle1StartedGate: CheckedContinuation<Void, Never>?
            var cycle1LatestGate: CheckedContinuation<Void, Never>?

            @MainActor
            func simulatedCycle(_ epoch: UInt64) async {
                totalCycles += 1
                let cycleNumber = totalCycles
                let cycleVersion = store.currentRefreshStateVersion()
                let collected = Array(pendingItems.values)

                if cycleNumber == 1 {
                    // Simulate suspending at `await Transaction.latest(for:)` after reading active trial.
                    cycle1StartedGate?.resume()
                    cycle1StartedGate = nil
                    await withCheckedContinuation { cont in
                        cycle1LatestGate = cont
                    }
                }

                // Attempt to commit collected snapshot through the real StorePurchases commit path.
                guard let mergedKeys = store.commitRefreshSnapshot(
                    epoch: epoch,
                    cycleVersion: cycleVersion,
                    verifiedAppOwner: anonOwner,
                    nextAppRejected: false,
                    items: collected
                ) else {
                    // Stale snapshot discarded: MUST NOT publish or finish transactions.
                    return
                }
                for key in mergedKeys {
                    pendingItems.removeValue(forKey: key)
                }
                finishedKeysByCycle[cycleNumber] = mergedKeys
            }

            let launchTask = Task { @MainActor in
                await store.runCoalescedRefresh { epoch in await simulatedCycle(epoch) }
            }
            await withCheckedContinuation { cont in
                if totalCycles >= 1 {
                    cont.resume()
                } else {
                    cycle1StartedGate = cont
                }
            }

            // Mid-cycle: trial revocation arrives in pendingTransactions and triggers refresh().
            pendingItems[revokedTrialItem.revisionKey] = revokedTrialItem
            store.noteRefreshStateChanged()
            var receiveAccessAtResume: StoreAccess?
            let receiveTask = Task { @MainActor in
                let completed = await store.runCoalescedRefresh { epoch in await simulatedCycle(epoch) }
                receiveAccessAtResume = store.access
                return completed
            }

            await Task.yield()
            await Task.yield()
            precondition(totalCycles == 1 && store.access == .checking)

            // Resume Cycle 1; it MUST discard its stale active-trial snapshot without publishing `.trial`,
            // then immediately loop into Cycle 2 which commits `.expired`.
            cycle1LatestGate?.resume()
            cycle1LatestGate = nil

            let launchCompleted = await launchTask.value
            let receiveCompleted = await receiveTask.value

            precondition(launchCompleted && receiveCompleted)
            precondition(totalCycles == 2, "Expected 2 cycles (stale discard + fresh commit), got \(totalCycles)")
            precondition(store.access == .expired && !store.canWorkNow)
            precondition(receiveAccessAtResume == .expired)
            precondition(finishedKeysByCycle[1] == nil, "Stale Cycle 1 must NOT finish transactions")
            precondition(finishedKeysByCycle[2] == ["tx-trial-active", "tx-trial-revoked"])
            precondition(pendingItems.isEmpty)
            let everPublishedTrial = publishedAccesses.contains {
                if case .trial = $0 { return true }
                return false
            }
            precondition(!everPublishedTrial, "Stale active trial must NEVER be published before revocation commits: \(publishedAccesses)")
            precondition(publishedAccesses == [.checking, .expired], "Unexpected access transitions: \(publishedAccesses)")
        }

        // Sub-case B: pendingTransactions mutates mid-cycle via noteRefreshStateChanged() even before
        // a second runCoalescedRefresh() registers — shouldCommitRefreshCycle still discards and reruns.
        do {
            let store = StorePurchases()
            var publishedAccesses: [StoreAccess] = []
            let cancellable = store.$access.sink { publishedAccesses.append($0) }
            defer { cancellable.cancel() }

            var pendingItems: [String: StorePurchases.VerifiedRefreshItem] = [
                activeTrialItem.revisionKey: activeTrialItem
            ]
            var totalCycles = 0
            var cycle1StartedGate: CheckedContinuation<Void, Never>?
            var cycle1Gate: CheckedContinuation<Void, Never>?

            let task = Task { @MainActor in
                await store.runCoalescedRefresh { epoch in
                    totalCycles += 1
                    let cycleNumber = totalCycles
                    let cycleVersion = store.currentRefreshStateVersion()
                    let collected = Array(pendingItems.values)
                    if cycleNumber == 1 {
                        cycle1StartedGate?.resume()
                        cycle1StartedGate = nil
                        await withCheckedContinuation { cont in
                            cycle1Gate = cont
                        }
                    }
                    _ = store.commitRefreshSnapshot(
                        epoch: epoch,
                        cycleVersion: cycleVersion,
                        verifiedAppOwner: anonOwner,
                        nextAppRejected: false,
                        items: collected
                    )
                }
            }

            await withCheckedContinuation { cont in
                if totalCycles >= 1 {
                    cont.resume()
                } else {
                    cycle1StartedGate = cont
                }
            }

            // Mutate pendingItems and bump refreshStateVersion without invoking a second refresh call.
            pendingItems[revokedTrialItem.revisionKey] = revokedTrialItem
            store.noteRefreshStateChanged()
            cycle1Gate?.resume()
            cycle1Gate = nil

            let completed = await task.value
            precondition(completed && totalCycles == 2)
            precondition(store.access == .expired && !store.canWorkNow)
            precondition(publishedAccesses == [.checking, .expired], "Unexpected access transitions in Sub-case B: \(publishedAccesses)")
        }
    }

    @MainActor
    static func testHungRefreshTimeoutDetachesEpochAndUnblocksRetry() async throws {
        let anonOwner = StoreOwner(environment: "Production", scope: .anonymous)
        let now = Date()
        let trialStart = now.addingTimeInterval(-3600)
        let activeTrialItem = StorePurchases.VerifiedRefreshItem(
            owner: anonOwner,
            order: StoreOrder(product: StoreID.trial, originalID: 20, start: trialStart, signed: trialStart, revoked: false),
            revisionKey: "tx-hung-trial"
        )
        let lifetimeItem = StorePurchases.VerifiedRefreshItem(
            owner: anonOwner,
            order: StoreOrder(product: StoreID.lifetime, originalID: 21, start: now, signed: now, revoked: false),
            revisionKey: "tx-retry-lifetime"
        )

        // Sub-case A: Initial `.checking` hang times out, detaches inFlightRefresh, advances refreshEpoch,
        // unblocks waiting callers, allows immediate Retry on a fresh epoch, and blocks late stale commits/finishes.
        do {
            let store = StorePurchases()
            store.refreshTimeout = .milliseconds(80)

            var publishedAccesses: [StoreAccess] = []
            let cancellable = store.$access.sink { publishedAccesses.append($0) }
            defer { cancellable.cancel() }

            var hungEpoch: UInt64 = 0
            var hungStartedGate: CheckedContinuation<Void, Never>?
            var hungReleaseGate: CheckedContinuation<Void, Never>?
            var hungExited = false
            var hungExitedGate: CheckedContinuation<Void, Never>?
            var lateCommitted = false
            var lateFinished = false

            let launchTask = Task { @MainActor in
                await store.runCoalescedRefresh { epoch in
                    hungEpoch = epoch
                    let cycleVersion = store.currentRefreshStateVersion()
                    hungStartedGate?.resume()
                    hungStartedGate = nil

                    // Simulate a hung StoreKit await that ignores Task cancellation.
                    await withCheckedContinuation { cont in
                        hungReleaseGate = cont
                    }

                    // Late completion after timeout MUST NOT commit state or finish transactions.
                    if store.commitRefreshSnapshot(
                        epoch: epoch,
                        cycleVersion: cycleVersion,
                        verifiedAppOwner: anonOwner,
                        nextAppRejected: false,
                        items: [activeTrialItem]
                    ) != nil {
                        lateCommitted = true
                    }
                    if store.isCurrentRefreshEpoch(epoch) {
                        lateFinished = true
                    }
                    hungExited = true
                    hungExitedGate?.resume()
                    hungExitedGate = nil
                }
            }

            await withCheckedContinuation { cont in
                if hungEpoch != 0 {
                    cont.resume()
                } else {
                    hungStartedGate = cont
                }
            }

            // Concurrent restore/refresh caller joining while Refresh 1 is hung must also unblock on timeout.
            let concurrentCallerTask = Task { @MainActor in
                await store.runCoalescedRefresh { _ in }
            }

            let launchCompleted = await launchTask.value
            let concurrentCompleted = await concurrentCallerTask.value

            precondition(!launchCompleted, "Hung refresh must return false on timeout")
            precondition(!concurrentCompleted, "Caller waiting on hung refresh must unblock with false on timeout")
            precondition(store.access == .locked, "Initial .checking timeout must transition to .locked")
            precondition(store.noticeMessage == .storeTimeout)
            precondition(!store.isCurrentRefreshEpoch(hungEpoch), "Timeout must advance refreshEpoch")
            precondition(!hungExited, "Hung task should still be suspended while detached")

            // Retry immediately while the detached hung task is STILL suspended!
            var retryEpoch: UInt64 = 0
            let retryCompleted = await store.runCoalescedRefresh { epoch in
                retryEpoch = epoch
                let cycleVersion = store.currentRefreshStateVersion()
                let merged = store.commitRefreshSnapshot(
                    epoch: epoch,
                    cycleVersion: cycleVersion,
                    verifiedAppOwner: anonOwner,
                    nextAppRejected: false,
                    items: [lifetimeItem]
                )
                precondition(merged == ["tx-retry-lifetime"])
            }

            precondition(retryCompleted, "Retry on new epoch must succeed immediately while old task is hung")
            precondition(retryEpoch > hungEpoch, "Retry must run on a strictly newer epoch")
            precondition(store.access == .lifetime && store.canWorkNow && store.noticeMessage == nil)

            // Now finally release the hung task from epoch 1 and ensure it cannot corrupt committed `.lifetime` state.
            hungReleaseGate?.resume()
            hungReleaseGate = nil
            await withCheckedContinuation { cont in
                if hungExited {
                    cont.resume()
                } else {
                    hungExitedGate = cont
                }
            }

            precondition(!lateCommitted, "Timed-out epoch must NEVER commit late state")
            precondition(!lateFinished, "Timed-out epoch must NEVER finish transactions late")
            precondition(store.access == .lifetime && !store.appRejected && store.noticeMessage == nil)
            precondition(publishedAccesses == [.checking, .locked, .lifetime], "Unexpected access history: \(publishedAccesses)")
        }

        // Sub-case B: Timeout preserves already-verified `.lifetime` and active `.trial` grants.
        do {
            // B1: Verified `.lifetime` preserved without timeout notice
            let lifetimeStore = StorePurchases()
            lifetimeStore.refreshTimeout = .milliseconds(60)
            let seedCompleted = await lifetimeStore.runCoalescedRefresh { epoch in
                let version = lifetimeStore.currentRefreshStateVersion()
                _ = lifetimeStore.commitRefreshSnapshot(
                    epoch: epoch,
                    cycleVersion: version,
                    verifiedAppOwner: anonOwner,
                    nextAppRejected: false,
                    items: [lifetimeItem]
                )
            }
            precondition(seedCompleted && lifetimeStore.access == .lifetime)

            var hungGate1: CheckedContinuation<Void, Never>?
            let timedOut1 = await lifetimeStore.runCoalescedRefresh { _ in
                await withCheckedContinuation { cont in hungGate1 = cont }
            }
            precondition(!timedOut1)
            precondition(lifetimeStore.access == .lifetime && lifetimeStore.noticeMessage == nil)
            hungGate1?.resume()
            hungGate1 = nil

            // B2: Active `.trial` preserved (not downgraded to `.locked`), notice set to `.storeTimeout`,
            // and subsequent Retry clears notice cleanly.
            let trialStore = StorePurchases()
            trialStore.refreshTimeout = .milliseconds(60)
            let seedTrial = await trialStore.runCoalescedRefresh { epoch in
                let version = trialStore.currentRefreshStateVersion()
                _ = trialStore.commitRefreshSnapshot(
                    epoch: epoch,
                    cycleVersion: version,
                    verifiedAppOwner: anonOwner,
                    nextAppRejected: false,
                    items: [activeTrialItem]
                )
            }
            precondition(seedTrial)
            let initialTrialAccess = trialStore.access
            guard case .trial = initialTrialAccess else {
                preconditionFailure("Expected active trial access, got \(initialTrialAccess)")
            }

            var hungGate2: CheckedContinuation<Void, Never>?
            let timedOut2 = await trialStore.runCoalescedRefresh { _ in
                await withCheckedContinuation { cont in hungGate2 = cont }
            }
            precondition(!timedOut2)
            precondition(trialStore.access == initialTrialAccess, "Timeout must preserve active trial grant")
            precondition(trialStore.noticeMessage == .storeTimeout)

            let retryTrial = await trialStore.runCoalescedRefresh { epoch in
                let version = trialStore.currentRefreshStateVersion()
                _ = trialStore.commitRefreshSnapshot(
                    epoch: epoch,
                    cycleVersion: version,
                    verifiedAppOwner: anonOwner,
                    nextAppRejected: false,
                    items: [activeTrialItem]
                )
            }
            precondition(retryTrial && trialStore.access == initialTrialAccess && trialStore.noticeMessage == nil)
            hungGate2?.resume()
            hungGate2 = nil
        }

        // Sub-case C: Watchdog re-arms per cycle so a slow-but-healthy coalesced rerun is NOT falsely timed out
        // by Cycle 1's watchdog timer.
        do {
            let store = StorePurchases()
            store.refreshTimeout = .milliseconds(300)
            var totalCycles = 0

            let primaryTask = Task { @MainActor in
                await store.runCoalescedRefresh { epoch in
                    totalCycles += 1
                    let cycleNumber = totalCycles
                    let cycleVersion = store.currentRefreshStateVersion()
                    try? await Task.sleep(for: .milliseconds(180))
                    if cycleNumber == 2 {
                        _ = store.commitRefreshSnapshot(
                            epoch: epoch,
                            cycleVersion: cycleVersion,
                            verifiedAppOwner: anonOwner,
                            nextAppRejected: false,
                            items: [lifetimeItem]
                        )
                    } else {
                        _ = store.commitRefreshSnapshot(
                            epoch: epoch,
                            cycleVersion: cycleVersion,
                            verifiedAppOwner: anonOwner,
                            nextAppRejected: false,
                            items: [activeTrialItem]
                        )
                    }
                }
            }

            // Trigger coalescing mid-Cycle 1 so total elapsed (~360ms) exceeds single-cycle timeout (300ms).
            try? await Task.sleep(for: .milliseconds(60))
            let secondaryTask = Task { @MainActor in
                await store.runCoalescedRefresh { _ in }
            }

            let primaryCompleted = await primaryTask.value
            let secondaryCompleted = await secondaryTask.value
            precondition(primaryCompleted && secondaryCompleted, "Per-cycle watchdog must reset on coalesced rerun")
            precondition(totalCycles == 2 && store.access == .lifetime)
        }
    }
}
