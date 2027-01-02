# OpenWB

Native macOS viewer and annotator for Western blot exposure images. OpenWB runs completely offline on Apple silicon and Intel Macs with macOS 14 or later.

OpenWB 用于在 Mac 上离线查看与整理 Western Blot 原始曝光图，支持 **FCZ、SCN、MSCN、1SC、CLX、8/16 位 TIFF、PNG、JPEG、BMP、WebP 与 ZIP 压缩包**。软件仅提供**全局无损显示调整**（直方图、黑场/白场、全局中间调曲线、反相与原图对比），**不包含局部加深或减淡笔刷**，原始曝光像素始终保持不变。

## 下载与安装

[下载 OpenWB 2.1.2（通用 DMG）](https://github.com/LancetStudio/OpenWB/releases/download/v2.1.2/OpenWB-2.1.2-macOS-universal-unsigned.dmg) · [SHA-256 校验值](https://github.com/LancetStudio/OpenWB/releases/download/v2.1.2/SHA256SUMS.txt)

**GitHub 版**免费开放全部功能，无试用期、无内购。打开 DMG 后将 `OpenWB` 拖入“应用程序”。此版本仅作本地签名，未使用 Apple 开发者证书，也未经公证，macOS 可能会在首次打开时提示安全限制。请核对下载来源与 SHA-256 校验值，并参阅 [Apple 的安全提示](https://support.apple.com/zh-cn/102445)。

**Mac App Store 版**通过 Apple 正式签名与 StoreKit 验证购买。确认领取试用后可使用全部功能 72 小时，到期不自动扣费；中国大陆定价为一次性买断 ¥38（其他地区以当地商店显示为准），无需订阅，已购用户可随时恢复购买。两种版本均在本机离线处理图像。

The GitHub build is free, licensed under GPL-3.0-only, and compiled with no StoreKit dependency, Developer ID certificate, or notarization. The separate Mac App Store build (`com.siweili.product0003`) is distributed by Lancet Studio as sole copyright holder and uses a 72-hour free trial and a one-time lifetime purchase with no subscription.

## 主要功能

- **多格式原生离线读取**：原生解析 FluorChem E (`.fcz`)、Bio-Rad Image Lab (`.scn` / `.mscn`)、Quantity One (`.1sc`)、试验性 `.clx`、8/16 位多页 TIFF、8/16 位 PNG、JPEG/BMP/WebP、ZIP 压缩包、`.openwb` 项目文件，并兼容读取旧版 `.magicwb` 项目。
- **纯全局无损显示与自适应色阶**：按图像灰度分布占比自适应伸缩的 128 段对数直方图与黑场/白场滑杆（低曝光化学发光图暗部精细展开）、全局均匀中间调曲线、反相显示、一键自动色阶、重置显示与「按住查看原图」对比；完全移除局部加深与减淡笔刷，原始像素数据不可变。
- **360° 非破坏性自由旋转**：支持画布任意位置拖拽自由旋转、触控板双指扭转（旋转模式）、检查器 360° 旋钮与 `−180° ~ +180°` 全范围滑杆、方向键 `0.1°` 微调及实时水平对齐参考线；`±90° / 180°` 自动走无损像素置换，任意角度基于不可变 16 位原始像素单次双线性重采样并以膜边界中位灰度无缝补边。
- **Marker 对照对齐**：导入任意可见光或预染 Marker 图像，支持画布拖拽、方向键像素微调（按住 `⇧` 步进 10 px）、缩放、不透明度与一键居中重置。
- **泳道标注与条带表**：在画布直接拖出泳道框、拖动边线微调宽度或整体移动，右侧结构化条带表实时同步编号、条带名称与样本信息，支持完整撤销与重做（`⌘Z` / `⇧⌘Z`）。
- **严谨派生导出与原件保护**：
  - `⇧⌘S` 保存当前通道显示副本（默认通过保存面板防误覆盖，也可在「设置」中授权固定输出目录并自动编号）。
  - `⇧⌘E` 导出 Merge 合并图（PNG / 8 位 TIFF / 16 位 TIFF，可选叠加 Marker、泳道框与底部标注，或打包回新 ZIP 原样保留源文件）。
  - `⌥⌘E` 导出单图、原始/当前 16 位灰度 TIFF、单通道派生 `.scn` 或单通道 `.fcz` 显示副本（原始传感器 PNG 与 `run.xml` 逐字节保留）。

## 隐私与安全

OpenWB 完全在本机读取和处理你选择的图像与项目文件，不申请网络权限，不含广告或第三方统计，不会上传任何实验图像、文件名或标注记录。

Mac App Store 版仅通过 Apple StoreKit 处理试用、购买与恢复购买，授权状态本地保存，开发者不收集付款或个人数据。详见 [Apple 隐私政策](https://www.apple.com/legal/privacy/)。

如需技术支持或有隐私问题，请联系 [support@lancet.studio](mailto:support@lancet.studio)。

## 构建与测试

使用 Xcode 16 或更高版本打开 `OpenWB.xcodeproj` 并运行 `OpenWB` Scheme；或在终端中构建通用架构（Apple silicon + Intel）无签名社区版：

```sh
xcodebuild -project OpenWB.xcodeproj -scheme OpenWB -configuration Release \
  -destination 'generic/platform=macOS' ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO \
  -derivedDataPath build/dd CODE_SIGN_IDENTITY=- build
```

运行核心格式解析、安全与导出回归测试（仅使用合成数据，无外部依赖）：

```sh
mkdir -p build
xcrun swiftc -swift-version 6 -O -lz \
  Sources/Core/ZlibCodec.swift Sources/Core/ZipArchive.swift \
  Sources/Core/RasterCodec.swift Sources/Core/ExposureCodec.swift \
  Sources/Core/FCZCodec.swift Sources/Core/WBModels.swift \
  Tests/VerifyCore.swift -o build/VerifyCore
build/VerifyCore
```

社区版默认 `OPENWB_CHANNEL=community`（`org.openwb.OpenWB`），不链接 StoreKit。Mac App Store 渠道使用独立构建参数 `OPENWB_CHANNEL=store`（`com.siweili.product0003`），对应测试目录位于 `Tests/OpenWB.storekit`。验证试用边界、时钟回拨、账户隔离、退款撤销与重购逻辑：

```sh
xcrun swiftc -swift-version 6 -O -D OPENWB_APPSTORE \
  Sources/StoreAccess.swift Sources/StorePurchases.swift Tests/VerifyStore.swift -o build/VerifyStore
build/VerifyStore
```

## License & Trademarks / 开源协议与商标声明

[GNU General Public License v3.0 (`GPL-3.0-only`)](LICENSE)

- **Trademarks & Brand Assets (GPLv3 § 7(e))**: `GPL-3.0-only` applies **only to the source code** and does **not** grant rights to use the **Lancet Studio** name/logo, **OpenWB** product name, official app icons, screenshots, or bundle identifiers; third-party builds or forks must rebrand — see [TRADEMARKS.md](TRADEMARKS.md).
- **App Store Releases & Contributions**: Copyright © 2026–2027 Lancet Studio. The official Mac App Store release is distributed separately by Lancet Studio as sole copyright holder. External pull requests containing copyrightable code will not be merged into official Mac App Store commercial releases without a separate written CLA — see [CONTRIBUTING.md](CONTRIBUTING.md).

`GPL-3.0-only` **仅开源源代码**，不授权 **Lancet Studio** 名称与 Logo、**OpenWB** 产品名及官方图标（第三方编译或分叉须替换品牌标识，详见 [TRADEMARKS.md](TRADEMARKS.md)）；未另行签署书面 CLA 的外部代码 PR 不会合入 Mac App Store 官方商业版（详见 [CONTRIBUTING.md](CONTRIBUTING.md)）。
