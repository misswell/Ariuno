import Foundation
import StoreKit

/// Owns the one-time "browser profiles" entitlement. The feature is a single
/// non-consumable purchase, so an entitlement is either present or not; there is
/// no renewal state to reconcile.
@MainActor
final class ProfileUnlockStore: ObservableObject {
    static let productID = "com.misswell.Ariuno.profiles.unlock"
    /// Cached so the picker opens instantly and still works offline. StoreKit
    /// remains the source of truth whenever it can be reached.
    static let cachedUnlockKey = "cf.browserProfiles.unlocked.v1"

    @Published private(set) var isUnlocked: Bool
    @Published private(set) var product: Product?
    @Published private(set) var isPurchasing = false
    @Published private(set) var isRestoring = false
    @Published private(set) var isLoadingProduct = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var infoMessage: String?

    private let defaults: UserDefaults
    private let forcedUnlocked: Bool?
    private var updatesTask: Task<Void, Never>?

    init(defaults: UserDefaults = .standard, forcedUnlocked: Bool? = nil) {
        self.defaults = defaults
        self.forcedUnlocked = forcedUnlocked
        self.isUnlocked = forcedUnlocked ?? defaults.bool(forKey: Self.cachedUnlockKey)
    }

    deinit {
        updatesTask?.cancel()
    }

    /// Starts listening for transactions approved outside the current purchase
    /// flow (for example Ask to Buy). The paywall calls this on appearance, so
    /// launch never performs StoreKit work.
    func start() {
        guard updatesTask == nil else { return }
        updatesTask = Task { [weak self] in
            for await result in Transaction.updates {
                guard let self else { return }
                await self.handle(transactionUpdate: result)
            }
        }
    }

    func stop() {
        updatesTask?.cancel()
        updatesTask = nil
    }

    /// Called by the paywall. Re-checks the entitlement so a purchase made on
    /// another device is picked up before showing the buy button.
    func prepare() async {
        start()
        await refreshEntitlements()
        await loadProduct()
    }

    func loadProduct() async {
        guard product == nil, !isLoadingProduct else { return }
        isLoadingProduct = true
        defer { isLoadingProduct = false }
        do {
            let products = try await Product.products(for: [Self.productID])
            product = products.first
        } catch {
            // The paywall keeps the fallback localized price visible. A failed
            // product lookup only becomes an error if the user tries to buy.
            product = nil
        }
    }

    func purchase() async {
        guard !isPurchasing else { return }
        errorMessage = nil
        infoMessage = nil
        isPurchasing = true
        defer { isPurchasing = false }

        if product == nil {
            await loadProduct()
        }
        guard let product else {
            errorMessage = "暂时无法连接 App Store，请检查网络后重试。"
            return
        }

        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                switch verification {
                case .verified(let transaction):
                    guard transaction.productID == Self.productID else {
                        errorMessage = "购买的商品与多账户解锁不匹配。"
                        await transaction.finish()
                        return
                    }
                    setUnlocked(true)
                    await transaction.finish()
                    infoMessage = "已解锁浏览器多账户。"
                case .unverified:
                    errorMessage = "购买校验失败，请稍后重试或恢复购买。"
                }
            case .userCancelled:
                break
            case .pending:
                infoMessage = "购买正在等待批准，批准后会自动解锁。"
            @unknown default:
                break
            }
        } catch {
            errorMessage = "购买失败，请稍后重试。"
        }
    }

    func restore() async {
        guard !isRestoring else { return }
        errorMessage = nil
        infoMessage = nil
        isRestoring = true
        defer { isRestoring = false }

        do {
            try await AppStore.sync()
            await refreshEntitlements()
            if isUnlocked {
                infoMessage = "已恢复多账户解锁。"
            } else {
                infoMessage = "此 Apple ID 没有找到多账户解锁的购买记录。"
            }
        } catch {
            errorMessage = "恢复购买失败，请检查网络后重试。"
        }
    }

    var priceText: String {
        product?.displayPrice ?? "¥6 / US$0.99"
    }

    var productName: String {
        product?.displayName ?? "多账户解锁"
    }

    private func refreshEntitlements() async {
        guard forcedUnlocked == nil else { return }
        var unlocked = false
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result else { continue }
            if transaction.productID == Self.productID,
               transaction.revocationDate == nil {
                unlocked = true
            }
        }
        setUnlocked(unlocked)
    }

    private func handle(transactionUpdate: VerificationResult<Transaction>) async {
        guard case .verified(let transaction) = transactionUpdate,
              transaction.productID == Self.productID else {
            return
        }
        setUnlocked(transaction.revocationDate == nil)
        await transaction.finish()
    }

    private func setUnlocked(_ value: Bool) {
        if forcedUnlocked == nil {
            defaults.set(value, forKey: Self.cachedUnlockKey)
        }
        if isUnlocked != value {
            isUnlocked = value
        }
    }
}
