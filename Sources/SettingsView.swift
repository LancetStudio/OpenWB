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
                WorkspaceCard("保存副本目录（可选）") {
                    Text("在 macOS 沙盒下，默认点击「保存副本 (⇧⌘S)」时弹出保存面板。若希望一键直接输出到固定目录，可在此授权目标文件夹。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    HStack {
                        Text(state.copyFolderPathDisplay ?? "每次询问保存位置")
                            .font(.callout)
                            .foregroundStyle(state.copyFolderPathDisplay == nil ? .secondary : .primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        if state.copyFolderPathDisplay != nil {
                            Button("清除") { state.clearCopyOutputFolder() }
                                .buttonStyle(.bordered)
                                .buttonBorderShape(.capsule)
                        }
                        Button("选择目录…") { state.chooseCopyOutputFolder() }
                            .buttonStyle(.borderedProminent)
                            .buttonBorderShape(.capsule)
                    }
                }

                #if OPENWB_APPSTORE
                WorkspaceCard("完整功能") {
                    HStack {
                        Text("授权状态")
                        Spacer()
                        Text(storeStatusText)
                            .foregroundStyle(store.canWorkNow ? .green : .secondary)
                    }
                    if store.access == .lifetime {
                        Text("已永久解锁全部功能，无订阅限制，全部图像处理均在本机离线完成。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        HStack(spacing: 10) {
                            CapsuleAction("查看试用与购买…") {
                                showingStoreOffer = true
                            }
                            CapsuleAction("恢复购买") {
                                Task { await store.restore() }
                            }
                            .disabled(store.busy)
                        }
                    }
                }
                .sheet(isPresented: $showingStoreOffer) {
                    StoreOffer(store: store, dismiss: { showingStoreOffer = false })
                }
                #else
                WorkspaceCard("发行渠道") {
                    settingRow("版本渠道", "GitHub 开源免费版（GPLv3）")
                    settingRow("开发者证书", "本地签名（无 Apple 开发者证书与公证）")
                }
                #endif

                WorkspaceCard("关于与隐私") {
                    settingRow("开发者", "Lancet Studio")
                    HStack {
                        Text("网站")
                        Spacer()
                        Link("https://lancet.studio", destination: URL(string: "https://lancet.studio")!)
                    }
                    HStack {
                        Text("支持邮箱")
                        Spacer()
                        Link("support@lancet.studio", destination: URL(string: "mailto:support@lancet.studio")!)
                    }
                    settingRow("离线与隐私", "全部图像处理均在本机离线完成，不联网上传")
                    settingRow("版本", versionString)
                }
            }
            .padding(20)
        }
        .frame(width: 500, height: 480)
        .background(.background)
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
        case .checking: return "正在检查…"
        case .lifetime: return "已永久解锁"
        case .trial(let end): return "试用中（至 \(end.formatted(date: .abbreviated, time: .shortened))）"
        case .expired: return "3 天试用已结束"
        case .revoked: return "已退款或撤销"
        case .locked: return "未激活"
        }
    }
    #endif
}
