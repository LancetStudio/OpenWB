#if OPENWB_APPSTORE
import Foundation
import Security
import StoreKit

enum KeychainLoadResult {
    case found(StoreRecord)
    case notFound
    case unreadable
}

/// Scopes Keychain records strictly by `(environment, verifiedAccountID, perInstallationUUID)`.
/// Anonymous sessions (`scope == .anonymous`) NEVER read or write persisted Keychain grants.
struct StoreOwner: Hashable, Sendable {
    let environment: String
    let scope: StoreAccountScope

    var canUsePersistentCache: Bool {
        if case .verified = scope { return true }
        return false
    }

    private var marker: URL {
        URL.applicationSupportDirectory.appending(path: "OpenWB-Store-\(environment)")
    }

    private enum MarkerRead {
        case uuid(UUID)
        case missing
        case unreadable
    }

    private func readMarker() -> MarkerRead {
        guard FileManager.default.fileExists(atPath: marker.path) else {
            return .missing
        }
        guard let data = try? Data(contentsOf: marker),
              let value = UUID(uuidString: String(decoding: data, as: UTF8.self))
        else {
            return .unreadable
        }
        return .uuid(value)
    }

    private func query(installation: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: StoreID.bundle + ".access.v1",
            kSecAttrAccount as String: "\(environment):\(installation.uuidString):\(scope.keyComponent)",
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: false,
        ]
    }

    private func createInstallationMarker() throws -> UUID {
        let installation = UUID()
        try FileManager.default.createDirectory(
            at: marker.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(installation.uuidString.utf8).write(to: marker, options: .atomic)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var file = marker
        try? file.setResourceValues(values)
        return installation
    }

    func load() -> KeychainLoadResult {
        guard canUsePersistentCache else { return .notFound }
        let installation: UUID
        switch readMarker() {
        case .uuid(let u): installation = u
        case .missing: return .notFound
        case .unreadable: return .unreadable
        }
        var q = query(installation: installation)
        q[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound {
            return .notFound
        }
        guard status == errSecSuccess,
              let bytes = result as? Data,
              let decoded = try? JSONDecoder().decode(StoreRecord.self, from: bytes)
        else {
            return .unreadable
        }
        return .found(decoded)
    }

    func save(_ record: StoreRecord) -> Bool {
        guard canUsePersistentCache,
              let data = try? JSONEncoder().encode(record)
        else { return false }

        let installation: UUID
        switch readMarker() {
        case .uuid(let u):
            installation = u
        case .missing:
            guard let created = try? createInstallationMarker() else { return false }
            installation = created
        case .unreadable:
            // Do not blindly regenerate over an unreadable marker; caller must invalidate explicitly.
            return false
        }

        let q = query(installation: installation)
        let attrs: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(q as CFDictionary, attrs as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var insert = q
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(insert as CFDictionary, nil) == errSecSuccess
    }

    /// Invalidates BOTH the per-installation marker file and the Keychain item.
    /// Returns `true` only if the marker is confirmed gone OR the Keychain item is confirmed deleted/absent.
    func invalidate() -> Bool {
        var keychainDeleted = false
        if case .uuid(let u) = readMarker() {
            let delStatus = SecItemDelete(query(installation: u) as CFDictionary)
            keychainDeleted = (delStatus == errSecSuccess || delStatus == errSecItemNotFound)
        }
        if FileManager.default.fileExists(atPath: marker.path) {
            try? FileManager.default.removeItem(at: marker)
        }
        let markerGone = !FileManager.default.fileExists(atPath: marker.path)
        return markerGone || keychainDeleted
    }
}

enum StoreNotice: Equatable, Sendable {
    case invalidBundleID
    case storeTimeout
    case receiptVerificationFailed
    case accountChanged
    case localCacheUpdateFailed
    case transactionVerificationFailed
    case transactionAccountMismatch
    case transactionNotActiveYet
    case purchasePending
    case transactionIncomplete
    case purchaseFailed
    case restoreNotFound
    case restoreTrialExpired
    case restoreRevoked
    case restoreFailed

    var localizedText: String {
        switch self {
        case .invalidBundleID: L10n.tr("应用标识不正确，无法验证购买。")
        case .storeTimeout: L10n.tr("暂时无法连接 App Store，请重新检查或恢复购买。")
        case .receiptVerificationFailed: L10n.tr("未能验证 App Store 凭证，请重试或恢复购买。")
        case .accountChanged: L10n.tr("商店账户发生了变化，请重新检查或恢复购买。")
        case .localCacheUpdateFailed: L10n.tr("无法更新本地授权缓存，已暂停使用权限，请重启应用后重试。")
        case .transactionVerificationFailed: L10n.tr("未能验证交易，请恢复购买。")
        case .transactionAccountMismatch: L10n.tr("交易与当前商店账户不匹配，请确认账户后恢复购买。")
        case .transactionNotActiveYet: L10n.tr("交易尚未生效，请重新检查购买。")
        case .purchasePending: L10n.tr("正在等待 Apple 确认，批准后将自动解锁。")
        case .transactionIncomplete: L10n.tr("交易尚未完成，请稍后恢复购买。")
        case .purchaseFailed: L10n.tr("购买未完成，请检查 App Store 连接后重试。")
        case .restoreNotFound: L10n.tr("未找到有效购买，请确认使用了原购买账户。")
        case .restoreTrialExpired: L10n.tr("未找到永久解锁记录，当前 3 天试用已结束。")
        case .restoreRevoked: L10n.tr("永久解锁记录已被撤销，如需继续使用请重新购买。")
        case .restoreFailed: L10n.tr("恢复购买未完成，请检查 App Store 账户后重试。")
        }
    }
}

@MainActor
final class StorePurchases: ObservableObject {
    @Published private(set) var access: StoreAccess = .checking
    @Published private(set) var appRejected = false
    @Published private(set) var products: [String: Product] = [:]
    @Published private(set) var busy = false
    @Published private(set) var noticeMessage: StoreNotice?
    @Published private(set) var loading = false

    var notice: String? { noticeMessage?.localizedText }

    struct VerifiedRefreshItem: Sendable {
        let owner: StoreOwner
        let order: StoreOrder
        let revisionKey: String
    }

    private struct RefreshFlight {
        let epoch: UInt64
        let task: Task<Void, Never>
        var watchdogID: UInt64 = 0
        var watchdog: Task<Void, Never>?
        var waiters: [CheckedContinuation<Bool, Never>] = []
    }

    private var owner: StoreOwner?
    private var record = StoreRecord()
    private var keychainWritable = true
    private var started = false
    private var inFlightRefresh: RefreshFlight?
    private var refreshEpoch: UInt64 = 0
    private var refreshStateVersion: UInt64 = 0
    private var refreshPending = false
    var refreshTimeout: Duration = .seconds(12)
    private var catalogRevision = 0
    private var expiryTimer: Task<Void, Never>?
    private var lastSave = Date.distantPast
    /// Holds verified transaction revisions awaiting merge & persistence so a newer foreground refresh never drops a refund.
    private var pendingTransactions: [String: Transaction] = [:]
    private var finishedTransactionKeys: Set<String> = []

    private static func transactionRevisionKey(_ tx: Transaction) -> String {
        let rev = tx.revocationDate?.timeIntervalSinceReferenceDate.bitPattern ?? 0
        return "\(tx.id)|\(tx.signedDate.timeIntervalSinceReferenceDate.bitPattern)|\(rev)"
    }

    private static func isAppTransactionRevoked(_ proof: AppTransaction) -> Bool {
        #if compiler(>=6.4)
        if proof.revocationDate != nil { return true }
        #endif
        if let json = try? JSONSerialization.jsonObject(with: proof.jsonRepresentation) as? [String: Any],
           let raw = json["appRevocationDate"], !(raw is NSNull) {
            if let s = raw as? String { return !s.isEmpty }
            return true
        }
        return false
    }

    var price: String? { products[StoreID.lifetime]?.displayPrice }
    var canBuy: Bool {
        !appRejected && access != .checking && access != .lifetime && price != nil
    }
    var canTry: Bool {
        !appRejected && access == .locked && products[StoreID.trial]?.price == 0 && price != nil
    }

    func start() {
        guard !started else { return }
        started = true
        guard Bundle.main.bundleIdentifier == StoreID.bundle else {
            appRejected = true
            access = .locked
            noticeMessage = .invalidBundleID
            return
        }
        Task {
            for await update in Transaction.updates {
                await receive(update)
            }
        }
        Task {
            for await _ in Storefront.updates {
                products = [:]
                loadCatalog()
                await refresh()
            }
        }
        Task {
            await refresh()
            for await result in Transaction.unfinished {
                await receive(result)
            }
        }
        loadCatalog()
    }

    func loadCatalog() {
        catalogRevision += 1
        let token = catalogRevision
        loading = true
        Task {
            do {
                let items = try await Product.products(for: StoreID.products)
                guard token == catalogRevision else { return }
                products = Dictionary(uniqueKeysWithValues: items.filter {
                    $0.type == .nonConsumable && ($0.id == StoreID.trial ? $0.price == 0 : $0.price > 0)
                }.map { ($0.id, $0) })
            } catch {
                guard token == catalogRevision else { return }
                products = [:]
            }
            loading = false
        }
        Task {
            try? await Task.sleep(for: .seconds(12))
            guard token == catalogRevision else { return }
            loading = false
        }
    }

    /// Returns whether `epoch` is still the active (non-timed-out) refresh epoch.
    func isCurrentRefreshEpoch(_ epoch: UInt64) -> Bool {
        epoch == refreshEpoch
    }

    /// Captures the current monotonic state version for mid-cycle staleness checks.
    func currentRefreshStateVersion() -> UInt64 {
        refreshStateVersion
    }

    /// Marks that transaction/entitlement inputs changed so any in-flight refresh snapshot
    /// must be discarded and rerun before publishing.
    func noteRefreshStateChanged() {
        refreshStateVersion &+= 1
    }

    /// Checks whether a refresh cycle may commit its collected snapshot.
    /// - If `epoch` has timed out or been superseded, returns `false` without mutating any state.
    /// - If `epoch` is active but a newer transaction/revocation or refresh request arrived since
    ///   `cycleVersion`, marks `refreshPending = true` so the coalesced loop reruns immediately,
    ///   and returns `false` so the stale snapshot is discarded without publishing or finishing.
    func shouldCommitRefreshCycle(epoch: UInt64, cycleVersion: UInt64) -> Bool {
        guard epoch == refreshEpoch else { return false }
        if cycleVersion != refreshStateVersion {
            refreshPending = true
            return false
        }
        return true
    }

    private func armRefreshWatchdog(for epoch: UInt64) {
        guard var flight = inFlightRefresh,
              flight.epoch == epoch,
              epoch == refreshEpoch
        else { return }
        flight.watchdog?.cancel()
        flight.watchdogID &+= 1
        let watchdogID = flight.watchdogID
        let timeout = refreshTimeout
        flight.watchdog = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.handleRefreshTimeout(for: epoch, watchdogID: watchdogID)
        }
        inFlightRefresh = flight
    }

    private func completeRefreshFlight(epoch: UInt64) {
        guard let flight = inFlightRefresh,
              flight.epoch == epoch,
              epoch == refreshEpoch
        else { return }
        inFlightRefresh = nil
        flight.watchdog?.cancel()
        for waiter in flight.waiters {
            waiter.resume(returning: true)
        }
    }

    private func handleRefreshTimeout(for epoch: UInt64, watchdogID: UInt64) {
        guard let flight = inFlightRefresh,
              flight.epoch == epoch,
              flight.watchdogID == watchdogID,
              epoch == refreshEpoch
        else { return }

        // Invalidate the hung epoch and detach `inFlightRefresh` BEFORE resuming waiters so any
        // late completion from the hung task can NEVER mutate state or finish transactions, and
        // subsequent Retry / Restore / Buy calls can immediately launch a fresh cycle on a new epoch.
        refreshEpoch &+= 1
        refreshPending = false
        inFlightRefresh = nil
        flight.watchdog?.cancel()
        flight.task.cancel()

        if access != .lifetime {
            noticeMessage = .storeTimeout
        }
        if access == .checking {
            access = .locked
        }

        for waiter in flight.waiters {
            waiter.resume(returning: false)
        }
    }

    /// Single-flight coalesced refresh runner with epoch-based timeout detachment:
    /// - Concurrent callers (`receive()`, `restore()`, `scenePhase`, `Storefront.updates`)
    ///   mark `refreshPending = true`, increment `refreshStateVersion`, and await the active
    ///   coalesced loop until a cycle starting at or after their request completes.
    /// - Each cycle is bounded by `refreshTimeout` (12s by default). If a cycle hangs past the
    ///   deadline, the watchdog advances `refreshEpoch`, detaches `inFlightRefresh`, sets the
    ///   timeout state cleanly, and unblocks all waiters with `false`.
    @discardableResult
    func runCoalescedRefresh(_ cycle: @escaping @MainActor (UInt64) async -> Void) async -> Bool {
        if let active = inFlightRefresh {
            let epoch = active.epoch
            refreshPending = true
            noteRefreshStateChanged()
            return await withCheckedContinuation { continuation in
                if self.inFlightRefresh?.epoch == epoch {
                    self.inFlightRefresh?.waiters.append(continuation)
                } else {
                    continuation.resume(returning: epoch == self.refreshEpoch)
                }
            }
        }

        refreshEpoch &+= 1
        let epoch = refreshEpoch
        refreshPending = false
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            repeat {
                guard epoch == self.refreshEpoch else { return }
                self.refreshPending = false
                self.armRefreshWatchdog(for: epoch)
                await cycle(epoch)
                guard epoch == self.refreshEpoch else { return }
            } while self.refreshPending
            self.completeRefreshFlight(epoch: epoch)
        }
        inFlightRefresh = RefreshFlight(epoch: epoch, task: task)

        return await withCheckedContinuation { continuation in
            if self.inFlightRefresh?.epoch == epoch {
                self.inFlightRefresh?.waiters.append(continuation)
            } else {
                continuation.resume(returning: epoch == self.refreshEpoch)
            }
        }
    }

    /// Collects AppTransaction, currentEntitlements, latest transactions, and all queued
    /// `pendingTransactions` atomically inside a single-flight coalesced refresh cycle.
    /// Publishes once after full revocation merge, discards stale mid-cycle snapshots, and
    /// finishes queued transactions ONLY after persistence/invalidation succeeds.
    @discardableResult
    func refresh() async -> Bool {
        guard Bundle.main.bundleIdentifier == StoreID.bundle else { return false }
        return await runCoalescedRefresh { [weak self] epoch in
            await self?.performRefreshCycle(epoch: epoch)
        }
    }

    /// Atomically resolves owner, loads cache, merges orders, verifies BOTH `epoch` and
    /// `cycleVersion`, and publishes state once on `@MainActor`.
    /// Returns the merged revision keys when committed and safely persisted/invalidated,
    /// or `nil` if discarded (stale/timed out), rejected, or unsafe to finish.
    @discardableResult
    func commitRefreshSnapshot(
        epoch: UInt64,
        cycleVersion: UInt64,
        verifiedAppOwner: StoreOwner?,
        nextAppRejected: Bool,
        items: [VerifiedRefreshItem]
    ) -> Set<String>? {
        guard shouldCommitRefreshCycle(epoch: epoch, cycleVersion: cycleVersion) else {
            return nil
        }

        // 3. Enforce single consistent StoreOwner across AppTransaction + all collected transactions
        let resolvedOwner: StoreOwner?
        if let appOwner = verifiedAppOwner {
            resolvedOwner = appOwner
        } else {
            let txOwners = Set(items.map(\.owner))
            if txOwners.count > 1 {
                appRejected = true
                owner = nil
                record = StoreRecord()
                access = .locked
                noticeMessage = .accountChanged
                return nil
            }
            resolvedOwner = txOwners.first ?? owner
        }

        // 4. Load cached record ONLY for verified (non-anonymous) account scopes without publishing early
        let ownerChanged = (owner != resolvedOwner)
        var candidateRecord: StoreRecord
        var canWriteKeychain = true
        if let resolvedOwner, resolvedOwner.canUsePersistentCache {
            if !ownerChanged {
                candidateRecord = record
                canWriteKeychain = keychainWritable
            } else {
                switch resolvedOwner.load() {
                case .found(let loaded):
                    candidateRecord = loaded
                case .notFound:
                    candidateRecord = StoreRecord()
                case .unreadable:
                    candidateRecord = StoreRecord()
                    canWriteKeychain = false
                }
            }
        } else {
            // Anonymous account scope: never load or persist cross-session lifetime grants.
            candidateRecord = StoreRecord()
            canWriteKeychain = false
        }

        // 5. Merge only transactions matching resolvedOwner
        var mergedKeys = Set<String>()
        for item in items {
            if let resolvedOwner, item.owner != resolvedOwner { continue }
            candidateRecord.merge(item.order)
            mergedKeys.insert(item.revisionKey)
        }

        // 6. Commit atomically with clock sampled strictly AFTER all awaits.
        //    Final guard ensures a timed-out epoch or stale mid-cycle snapshot never publishes.
        guard shouldCommitRefreshCycle(epoch: epoch, cycleVersion: cycleVersion) else {
            return nil
        }
        appRejected = nextAppRejected
        if !appRejected { noticeMessage = nil }
        owner = resolvedOwner
        record = candidateRecord
        keychainWritable = canWriteKeychain
        if ownerChanged { lastSave = .distantPast }
        let persistedSafely = reconcile(forceSave: !mergedKeys.isEmpty)
        return persistedSafely ? mergedKeys : nil
    }

    private func performRefreshCycle(epoch: UInt64) async {
        guard epoch == refreshEpoch else { return }
        let startVersion = refreshStateVersion

        // 1. Verify AppTransaction. If previously rejected, only a fresh verified proof may clear `appRejected`.
        var verifiedAppOwner: StoreOwner?
        var nextAppRejected = appRejected
        do {
            let appResult = try await AppTransaction.shared
            guard shouldCommitRefreshCycle(epoch: epoch, cycleVersion: startVersion) else { return }
            guard case .verified(let proof) = appResult,
                  proof.bundleID == StoreID.bundle,
                  !Self.isAppTransactionRevoked(proof),
                  StoreID.environments.contains(proof.environment.rawValue)
            else {
                appRejected = true
                owner = nil
                record = StoreRecord()
                access = .locked
                noticeMessage = .receiptVerificationFailed
                return
            }
            nextAppRejected = false
            verifiedAppOwner = StoreOwner(
                environment: proof.environment.rawValue,
                scope: StoreAccountScope(rawAccountID: proof.appTransactionID)
            )
        } catch {
            guard shouldCommitRefreshCycle(epoch: epoch, cycleVersion: startVersion) else { return }
            if appRejected {
                owner = nil
                record = StoreRecord()
                access = .locked
                noticeMessage = .receiptVerificationFailed
                return
            }
        }

        // 2. Capture version right before collecting transactions, then collect ALL verified orders
        //    (queued pending + currentEntitlements + latest for refunds).
        guard epoch == refreshEpoch else { return }
        let cycleVersion = refreshStateVersion
        var orders: [Transaction] = Array(pendingTransactions.values).filter(valid)
        for await result in Transaction.currentEntitlements {
            guard shouldCommitRefreshCycle(epoch: epoch, cycleVersion: cycleVersion) else { return }
            if case .verified(let tx) = result, valid(tx) { orders.append(tx) }
        }
        guard shouldCommitRefreshCycle(epoch: epoch, cycleVersion: cycleVersion) else { return }
        for id in StoreID.products {
            guard shouldCommitRefreshCycle(epoch: epoch, cycleVersion: cycleVersion) else { return }
            let latest = await Transaction.latest(for: id)
            guard shouldCommitRefreshCycle(epoch: epoch, cycleVersion: cycleVersion) else { return }
            if case .verified(let tx) = latest, valid(tx) { orders.append(tx) }
        }

        let items = orders.map { tx in
            VerifiedRefreshItem(
                owner: StoreOwner(
                    environment: tx.environment.rawValue,
                    scope: StoreAccountScope(rawAccountID: tx.appTransactionID)
                ),
                order: StoreOrder(
                    product: tx.productID,
                    originalID: tx.originalID,
                    start: min(tx.originalPurchaseDate, tx.purchaseDate),
                    signed: tx.signedDate,
                    revoked: tx.revocationDate != nil
                ),
                revisionKey: Self.transactionRevisionKey(tx)
            )
        }

        // Steps 3–6: atomically verify epoch & cycleVersion, merge, persist, and publish.
        guard let mergedKeys = commitRefreshSnapshot(
            epoch: epoch,
            cycleVersion: cycleVersion,
            verifiedAppOwner: verifiedAppOwner,
            nextAppRejected: nextAppRejected,
            items: items
        ) else {
            return
        }

        // 7. Finish only queued transaction revisions that were confirmed merged & safely persisted/invalidated.
        // Claim matching revisions synchronously BEFORE any `await tx.finish()` so a newer revision
        // arriving during suspension is never deleted from `pendingTransactions`.
        var readyToFinish: [(key: String, tx: Transaction)] = []
        for (key, tx) in pendingTransactions where mergedKeys.contains(key) {
            readyToFinish.append((key, tx))
        }
        for item in readyToFinish {
            pendingTransactions.removeValue(forKey: item.key)
        }
        for item in readyToFinish {
            guard epoch == refreshEpoch else { return }
            if finishedTransactionKeys.insert(item.key).inserted {
                await item.tx.finish()
            }
        }
    }

    private func valid(_ tx: Transaction) -> Bool {
        tx.appBundleID == StoreID.bundle &&
            tx.productType == .nonConsumable &&
            StoreID.environments.contains(tx.environment.rawValue) &&
            StoreID.products.contains(tx.productID)
    }

    /// Evaluates current access and persists/invalidates Keychain safely.
    /// Returns `false` ONLY if a revocation/expiry failed both Keychain save AND cache invalidation.
    @discardableResult
    func reconcile(forceSave: Bool = false) -> Bool {
        guard !appRejected else {
            access = .locked
            return false
        }
        let now = Date()
        let next = record.access(at: now)
        let changed = next != access
        var safeToFinish = true

        if let owner, owner.canUsePersistentCache {
            let mustPersistRevocationOrExpiry = (next == .revoked || next == .expired)
            let shouldSave = forceSave || (next != .locked && (changed || now.timeIntervalSince(lastSave) > 60))
            if shouldSave {
                if keychainWritable && owner.save(record) {
                    lastSave = now
                } else if mustPersistRevocationOrExpiry {
                    let cleared = owner.invalidate()
                    if !cleared {
                        safeToFinish = false
                        noticeMessage = .localCacheUpdateFailed
                    }
                }
            }
        }

        if changed {
            access = next
            expiryTimer?.cancel()
            expiryTimer = nil
            if case .trial(let end) = next {
                expiryTimer = Task { [weak self] in
                    while !Task.isCancelled {
                        let delay = min(60.0, max(0.05, end.timeIntervalSinceNow))
                        do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                        self?.reconcile()
                    }
                }
            }
        }
        return safeToFinish
    }

    nonisolated static func evaluateCanWork(access: StoreAccess, appRejected: Bool, at now: Date) -> Bool {
        !appRejected && access.allowsWork(at: now)
    }

    /// Pure, non-mutating entitlement check safe for SwiftUI `Scene.body` and `View.body`.
    /// Performs zero Keychain/file I/O and mutates no `@Published` properties.
    var canWorkNow: Bool {
        Self.evaluateCanWork(access: access, appRejected: appRejected, at: Date())
    }

    /// Explicit imperative boundary check that reconciles expiry/persistence before checking access.
    func allowsWork() -> Bool {
        guard !appRejected, access != .checking else { return false }
        reconcile()
        return canWorkNow
    }

    private func receive(_ result: VerificationResult<Transaction>) async {
        guard case .verified(let tx) = result, valid(tx) else {
            noticeMessage = .transactionVerificationFailed
            return
        }
        let key = Self.transactionRevisionKey(tx)
        pendingTransactions[key] = tx
        noteRefreshStateChanged()
        let completed = await refresh()
        guard completed else { return }
        if pendingTransactions[key] != nil {
            let txOwner = StoreOwner(
                environment: tx.environment.rawValue,
                scope: StoreAccountScope(rawAccountID: tx.appTransactionID)
            )
            if appRejected || (owner != nil && owner != txOwner) {
                pendingTransactions.removeValue(forKey: key)
                noteRefreshStateChanged()
                noticeMessage = .transactionAccountMismatch
            }
        } else if access == .locked {
            noticeMessage = .transactionNotActiveYet
        }
    }

    func buy(_ id: String) async {
        guard !busy, !appRejected, access != .lifetime, access != .checking,
              let product = products[id],
              id == StoreID.lifetime || (id == StoreID.trial && canTry)
        else { return }
        busy = true
        noticeMessage = nil
        defer { busy = false }
        do {
            switch try await product.purchase() {
            case .success(let result):
                await receive(result)
            case .pending:
                noticeMessage = .purchasePending
            case .userCancelled:
                break
            @unknown default:
                noticeMessage = .transactionIncomplete
            }
        } catch {
            noticeMessage = .purchaseFailed
        }
    }

    /// Explicit user-triggered Restore Purchases only. Never called passively on launch.
    func restore() async {
        guard !busy else { return }
        busy = true
        noticeMessage = nil
        defer { busy = false }
        do {
            try await AppStore.sync()
            let completed = await refresh()
            if completed && noticeMessage == nil {
                switch access {
                case .locked:
                    noticeMessage = .restoreNotFound
                case .expired:
                    noticeMessage = .restoreTrialExpired
                case .revoked:
                    noticeMessage = .restoreRevoked
                default:
                    break
                }
            }
        } catch {
            noticeMessage = .restoreFailed
        }
    }
}
#endif
