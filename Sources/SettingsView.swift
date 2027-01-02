import SwiftUI

struct OpenWBSettingsView: View {
    @ObservedObject var state: AppState
    #if OPENWB_APPSTORE
    @ObservedObject var store: StorePurchases
    @State private var showingStoreOffer = false
    #endif

    private var versionString: String {
        let short = WBAppVersion.current
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "21"
        return "\(short) (\(build))"
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                WorkspaceCard(L10n.tr("界面语言")) {
                    HStack {
                        Text(L10n.tr("显示语言"))
                        Spacer()
                        Picker(L10n.tr("显示语言"), selection: Binding(
                            get: { state.appLanguage },
                            set: { state.setAppLanguage($0) }
                        )) {
                            ForEach(AppLanguage.allCases) { lang in
                                Text(lang.menuTitle).tag(lang)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 180)
                    }
                }

                WorkspaceCard(L10n.tr("保存副本目录（可选）")) {
                    Text(L10n.tr("在 macOS 沙盒下，默认点击「保存副本 (⇧⌘S)」时弹出保存面板。若希望一键直接输出到固定目录，可在此授权目标文件夹。"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    HStack {
                        Text(state.copyFolderPathDisplay ?? L10n.tr("每次询问保存位置"))
                            .font(.callout)
                            .foregroundStyle(state.copyFolderPathDisplay == nil ? .secondary : .primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        if state.copyFolderPathDisplay != nil {
                            Button(L10n.tr("清除")) { state.clearCopyOutputFolder() }
                                .buttonStyle(.bordered)
                                .buttonBorderShape(.capsule)
                        }
                        Button(L10n.tr("选择目录…")) { state.chooseCopyOutputFolder() }
                            .buttonStyle(.borderedProminent)
                            .buttonBorderShape(.capsule)
                    }
                }

                #if OPENWB_APPSTORE
                WorkspaceCard(L10n.tr("完整功能")) {
                    HStack {
                        Text(L10n.tr("授权状态"))
                        Spacer()
                        if store.busy {
                            ProgressView().controlSize(.small)
                        }
                        Text(storeStatusText)
                            .foregroundStyle(store.canWorkNow ? .green : .secondary)
                    }
                    if store.access == .lifetime {
                        Text(L10n.tr("已永久解锁全部功能，无订阅限制，全部图像处理均在本机离线完成。"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        HStack(spacing: 10) {
                            CapsuleAction(L10n.tr("查看试用与购买…")) {
                                showingStoreOffer = true
                            }
                            .disabled(store.busy)
                            CapsuleAction(L10n.tr("恢复购买")) {
                                Task { await store.restore() }
                            }
                            .disabled(store.busy)
                        }
                        if let notice = store.notice {
                            Text(notice)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .sheet(isPresented: $showingStoreOffer) {
                    StoreOffer(store: store, dismiss: { showingStoreOffer = false })
                }
                #else
                WorkspaceCard(L10n.tr("发行渠道")) {
                    settingRow(L10n.tr("版本渠道"), L10n.tr("GitHub 开源免费版（Apache 2.0）"))
                    settingRow(L10n.tr("开发者证书"), L10n.tr("本地签名（无 Apple 开发者证书与公证）"))
                }
                #endif

                WorkspaceCard(L10n.tr("关于与隐私")) {
                    settingRow(L10n.tr("开发者"), "Lancet Studio")
                    HStack {
                        Text(L10n.tr("网站"))
                        Spacer()
                        Link("https://lancet.studio", destination: URL(string: "https://lancet.studio")!)
                    }
                    HStack {
                        Text(L10n.tr("支持邮箱"))
                        Spacer()
                        Link("support@lancet.studio", destination: URL(string: "mailto:support@lancet.studio")!)
                    }
                    settingRow(L10n.tr("离线与隐私"), L10n.tr("全部图像处理均在本机离线完成，不联网上传"))
                    settingRow(L10n.tr("版本"), versionString)
                }
            }
            .padding(20)
        }
        .frame(width: 500, height: 540)
        .background(.background)
        .onAppear {
            state.refreshCopyFolderDisplay()
        }
    }

    private func settingRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer(minLength: 12)
            Text(value)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }

    #if OPENWB_APPSTORE
    private var storeStatusText: String {
        switch store.access {
        case .checking: return L10n.tr("正在检查…")
        case .lifetime: return L10n.tr("已永久解锁")
        case .trial(let end): return L10n.fmt("试用中（至 %@）", L10n.formatDate(end))
        case .expired: return L10n.tr("3 天试用已结束")
        case .revoked: return L10n.tr("已退款或撤销")
        case .locked: return L10n.tr("未激活")
        }
    }
    #endif
}
