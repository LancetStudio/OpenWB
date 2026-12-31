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

@MainActor
final class StorePurchases: ObservableObject {
    @Published private(set) var access: StoreAccess = .checking
    @Published private(set) var appRejected = false
    @Published private(set) var products: [String: Product] = [:]
    @Published private(set) var busy = false
    @Published private(set) var notice: String?
    @Published private(set) var loading = false

    private var owner: StoreOwner?
    private var record = StoreRecord()
    private var keychainWritable = true
    private var started = false
    private var revision = 0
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
    var canTry: Bool {
        !appRejected && access == .locked && products[StoreID.trial]?.price == 0 && price != nil
    }

    func start() {
        guard !started else { return }
        started = true
        guard Bundle.main.bundleIdentifier == StoreID.bundle else {
            appRejected = true
            access = .locked
            notice = "应用标识不正确，无法验证购买。"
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

    /// Collects AppTransaction, currentEntitlements, latest transactions, and all queued
    /// `pendingTransactions` atomically. Publishes once after full revocation merge, and
    /// finishes queued transactions ONLY after persistence/invalidation succeeds.
    func refresh() async {
        guard Bundle.main.bundleIdentifier == StoreID.bundle else { return }
        revision += 1
        let token = revision

        if access == .checking {
            Task {
                try? await Task.sleep(for: .seconds(12))
                guard revision == token, access == .checking else { return }
                notice = "暂时无法连接 App Store，请重新检查或恢复购买。"
                access = .locked
            }
        }

        // 1. Verify AppTransaction. If previously rejected, only a fresh verified proof may clear `appRejected`.
        var verifiedAppOwner: StoreOwner?
        do {
            let appResult = try await AppTransaction.shared
            guard token == revision else { return }
            guard case .verified(let proof) = appResult,
                  proof.bundleID == StoreID.bundle,
                  !Self.isAppTransactionRevoked(proof),
                  StoreID.environments.contains(proof.environment.rawValue)
            else {
                appRejected = true
                owner = nil
                record = StoreRecord()
                access = .locked
                notice = "未能验证 App Store 凭证，请重试或恢复购买。"
                return
            }
            appRejected = false
            verifiedAppOwner = StoreOwner(
                environment: proof.environment.rawValue,
                scope: StoreAccountScope(rawAccountID: proof.appTransactionID)
            )
        } catch {
            guard token == revision else { return }
            if appRejected {
                owner = nil
                record = StoreRecord()
                access = .locked
                notice = "未能验证 App Store 凭证，请重试或恢复购买。"
                return
            }
        }
        guard token == revision else { return }

        // 2. Collect ALL verified orders (queued pending + currentEntitlements + latest for refunds)
        var orders: [Transaction] = Array(pendingTransactions.values).filter(valid)
        for await result in Transaction.currentEntitlements {
            if case .verified(let tx) = result, valid(tx) { orders.append(tx) }
        }
        for id in StoreID.products {
            if case .verified(let tx) = await Transaction.latest(for: id), valid(tx) { orders.append(tx) }
        }
        guard token == revision else { return }

        // 3. Enforce single consistent StoreOwner across AppTransaction + all collected transactions
        let resolvedOwner: StoreOwner?
        if let appOwner = verifiedAppOwner {
            resolvedOwner = appOwner
        } else {
            let txOwners = Set(orders.map {
                StoreOwner(environment: $0.environment.rawValue, scope: StoreAccountScope(rawAccountID: $0.appTransactionID))
            })
            if txOwners.count > 1 {
                appRejected = true
                owner = nil
                record = StoreRecord()
                access = .locked
                notice = "商店账户发生了变化，请重新检查或恢复购买。"
                return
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
        for tx in orders {
            let txOwner = StoreOwner(
                environment: tx.environment.rawValue,
                scope: StoreAccountScope(rawAccountID: tx.appTransactionID)
            )
            if let resolvedOwner, txOwner != resolvedOwner { continue }
            candidateRecord.merge(StoreOrder(
                product: tx.productID,
                originalID: tx.originalID,
                start: min(tx.originalPurchaseDate, tx.purchaseDate),
                signed: tx.signedDate,
                revoked: tx.revocationDate != nil
            ))
            mergedKeys.insert(Self.transactionRevisionKey(tx))
        }

        // 6. Commit atomically with clock sampled strictly AFTER all awaits
        guard token == revision else { return }
        if !appRejected { notice = nil }
        owner = resolvedOwner
        record = candidateRecord
        keychainWritable = canWriteKeychain
        if ownerChanged { lastSave = .distantPast }
        let persistedSafely = reconcile(forceSave: !mergedKeys.isEmpty)

        // 7. Finish only queued transaction revisions that were confirmed merged & safely persisted/invalidated.
        // Claim matching revisions synchronously BEFORE any `await tx.finish()` so a newer revision
        // arriving during suspension is never deleted from `pendingTransactions`.
        if persistedSafely {
            var readyToFinish: [(key: String, tx: Transaction)] = []
            for (key, tx) in pendingTransactions where mergedKeys.contains(key) {
                readyToFinish.append((key, tx))
            }
            for item in readyToFinish {
                pendingTransactions.removeValue(forKey: item.key)
            }
            for item in readyToFinish {
                if finishedTransactionKeys.insert(item.key).inserted {
                    await item.tx.finish()
                }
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
                        notice = "无法更新本地授权缓存，已暂停使用权限，请重启应用后重试。"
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
            notice = "未能验证交易，请恢复购买。"
            return
        }
        let key = Self.transactionRevisionKey(tx)
        pendingTransactions[key] = tx
        await refresh()
        if pendingTransactions[key] != nil {
            let txOwner = StoreOwner(
                environment: tx.environment.rawValue,
                scope: StoreAccountScope(rawAccountID: tx.appTransactionID)
            )
            if appRejected || (owner != nil && owner != txOwner) {
                pendingTransactions.removeValue(forKey: key)
                notice = "交易与当前商店账户不匹配，请确认账户后恢复购买。"
            }
        } else if access == .locked {
            notice = "交易尚未生效，请重新检查购买。"
        }
    }

    func buy(_ id: String) async {
        guard !busy, !appRejected, access != .lifetime, access != .checking,
              let product = products[id],
              id == StoreID.lifetime || (id == StoreID.trial && canTry)
        else { return }
        busy = true
        notice = nil
        defer { busy = false }
        do {
            switch try await product.purchase() {
            case .success(let result):
                await receive(result)
            case .pending:
                notice = "正在等待 Apple 确认，批准后将自动解锁。"
            case .userCancelled:
                break
            @unknown default:
                notice = "交易尚未完成，请稍后恢复购买。"
            }
        } catch {
            notice = "购买未完成，请检查 App Store 连接后重试。"
        }
    }

    /// Explicit user-triggered Restore Purchases only. Never called passively on launch.
    func restore() async {
        guard !busy else { return }
        busy = true
        notice = nil
        defer { busy = false }
        do {
            try await AppStore.sync()
            await refresh()
            if access == .locked {
                notice = "未找到有效购买，请确认使用了原购买账户。"
            }
        } catch {
            notice = "恢复购买未完成，请检查 App Store 账户后重试。"
        }
    }
}
#endif
