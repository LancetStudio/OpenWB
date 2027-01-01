#if OPENWB_APPSTORE
import SwiftUI

struct StoreWorkspace: View {
    @ObservedObject var state: AppState
    @ObservedObject var store: StorePurchases
    @Environment(\.scenePhase) private var phase
    @State private var showingOffer = false

    var body: some View {
        Group {
            if store.canWorkNow {
                ContentView(state: state)
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        if case .trial(let end) = store.access {
                            HStack {
                                Image(systemName: "clock")
                                    .accessibilityHidden(true)
                                Text(L10n.fmt("试用至 %@", L10n.formatDate(end)))
                                Spacer()
                                Button(L10n.tr("永久解锁…")) { showingOffer = true }
                                    .buttonStyle(.borderedProminent)
                                    .buttonBorderShape(.capsule)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 7)
                            .background(.bar)
                        }
                    }
                    .sheet(isPresented: $showingOffer) {
                        StoreOffer(store: store, dismiss: { showingOffer = false })
                    }
            } else {
                StoreOffer(store: store)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.background)
            }
        }
        .frame(minWidth: 1048, minHeight: 620)
        .onAppear { store.start() }
        .onChange(of: store.access, initial: true) { _, newValue in
            showingOffer = false
            state.accessChanged(newValue)
        }
        .onChange(of: phase) { _, value in
            if value == .active {
                if store.access != .checking { store.reconcile() }
                Task { await store.refresh() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in
            if store.access != .checking { store.reconcile() }
        }
    }
}

struct StoreOffer: View {
    @ObservedObject var store: StorePurchases
    var dismiss: (() -> Void)?

    private var title: String {
        switch store.access {
        case .checking: L10n.tr("正在验证购买…")
        case .expired: L10n.tr("3 天试用已结束")
        case .revoked: L10n.tr("永久解锁已撤销")
        case .trial: L10n.tr("正在免费试用")
        case .locked: L10n.tr("免费试用 3 天")
        case .lifetime: L10n.tr("已永久解锁")
        }
    }

    var body: some View {
        VStack(spacing: 20) {
            BrandHeader(subtitle: L10n.tr("查看 FCZ、SCN、TIFF 与 PNG 曝光图，无损调节色阶、对齐 Marker 与标注泳道。"))
            VStack(spacing: 12) {
                Text(title).font(.title2.bold())
                if store.access == .checking {
                    ProgressView().controlSize(.small)
                } else if store.access == .lifetime {
                    Label(L10n.tr("已永久解锁全部功能，无订阅限制。"), systemImage: "checkmark.seal.fill")
                        .foregroundStyle(.green)
                    Text(L10n.tr("全部图像处理与导出均在本机离线完成，无需再次购买。"))
                        .foregroundStyle(.secondary)
                } else {
                    if store.access == .locked {
                        Text(L10n.tr("确认领取后可使用全部功能 72 小时，试用结束不会自动扣费。"))
                    } else if case .trial(let end) = store.access {
                        Text(L10n.fmt("试用至 %@，到期不会自动扣费。", L10n.formatDate(end)))
                    }
                    Text(L10n.tr("试用到期后，打开图像、标注和导出需要永久解锁。原文件及未保存工作均不受影响。"))
                        .foregroundStyle(.secondary)
                    if store.price != nil {
                        Text(L10n.tr("一次购买，永久使用全部功能，无订阅。"))
                    }
                    VStack(spacing: 10) {
                        if store.access == .locked {
                            CapsuleAction(L10n.tr("开始 3 天免费试用"), primary: true) {
                                Task { await store.buy(StoreID.trial) }
                            }
                            .disabled(!store.canTry)
                        }
                        if let price = store.price {
                            CapsuleAction(L10n.fmt("永久解锁  %@", price), primary: store.access != .locked) {
                                Task { await store.buy(StoreID.lifetime) }
                            }
                            .disabled(!store.canBuy)
                        }
                    }
                    .frame(maxWidth: 320)
                    if store.loading {
                        ProgressView(L10n.tr("正在获取 App Store 价格…")).controlSize(.small)
                    } else if !store.appRejected && (store.price == nil || (store.access == .locked && !store.canTry)) {
                        Text(L10n.tr("部分商品暂不可用，请检查 App Store 连接后重试。"))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .controlSize(.large)
            .disabled(store.busy)
            .frame(maxWidth: .infinity)
            .padding(22)
            .workspaceSurface()

            if store.access != .lifetime, let notice = store.notice {
                Text(notice).foregroundStyle(.secondary)
            }

            HStack(spacing: 24) {
                if store.access != .lifetime {
                    Button(L10n.tr("恢复购买")) { Task { await store.restore() } }
                    Button(L10n.tr("重新检查")) {
                        store.loadCatalog()
                        Task { await store.refresh() }
                    }
                }
                if let dismiss {
                    Button(L10n.tr("返回工作区"), action: dismiss).keyboardShortcut(.cancelAction)
                }
                if store.busy { ProgressView().controlSize(.small) }
            }
            .buttonStyle(.link)
            .disabled(store.busy)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(26)
        .frame(minWidth: 490, idealWidth: 554, maxWidth: 554)
    }
}
#endif
