<div align="center">

# OpenWB

**Native offline macOS workbench for Western blot exposure images — global non-destructive levels, lanes & Marker**  
**原生离线 macOS Western Blot 曝光图工作台——纯全局无损色阶、泳道标注与 Marker 对齐**

[![CI](https://github.com/LancetStudio/OpenWB/actions/workflows/ci.yml/badge.svg)](https://github.com/LancetStudio/OpenWB/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/LancetStudio/OpenWB?color=3478F6)](https://github.com/LancetStudio/OpenWB/releases/latest)
[![License: Apache-2.0](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)
[![Platform](https://img.shields.io/badge/Platform-macOS%2014%2B-111827)](https://lancet.studio/product/openwb/)

[Website · 官网](https://lancet.studio/product/openwb/) · [Releases · 下载](https://github.com/LancetStudio/OpenWB/releases) · [Support · 支持](mailto:support@lancet.studio)

<br />

<img src="https://lancet.studio/assets/images/openwb/openwb-levels-zh.jpg" alt="OpenWB global non-destructive levels on macOS" width="92%" />

</div>

<details name="lang">
<summary><strong>简体中文（点击原地切换）</strong></summary>

OpenWB 用于在 Mac（Apple Silicon 与 Intel，macOS 14 及以上）上完全离线查看与整理 Western Blot 原始曝光图，支持 **FCZ、SCN、MSCN、1SC、CLX、8/16 位 TIFF、PNG、JPEG、BMP、WebP 与 ZIP 压缩包**。软件仅提供**全局无损显示调整**（直方图、黑场/白场、全局中间调曲线、反相与原图对比），**不包含局部加深或减淡笔刷**，原始曝光像素始终保持不变。

## 下载与安装

- **GitHub 社区版**：`main` 分支源码遵循 `Apache-2.0` 开源，免费开放全部功能，无试用期、无内购、不链接 StoreKit。可前往 [Releases](https://github.com/LancetStudio/OpenWB/releases) 下载通用架构无签名 DMG 并核对 `SHA256SUMS.txt`（各历史版本的具体协议以对应 Release 标注为准）。打开 DMG 后将 `OpenWB` 拖入「应用程序」；因社区版未经公证，首次打开若遇系统安全提示，请核对校验值并参阅 [Apple 安全提示](https://support.apple.com/zh-cn/102445)。
- **Mac App Store 版**：由 Lancet Studio 通过 Apple 正式签名与 StoreKit 验证分发，确认领取试用后可使用全部功能 72 小时（到期不自动扣费），中国大陆一次性永久买断 ¥38（其他地区以当地商店显示为准），无订阅、支持随时恢复购买。

两种版本均在本机完全离线处理图像。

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

Mac App Store 版仅通过 Apple StoreKit 处理试用、购买与恢复购买，授权状态本地保存，开发者不收集付款或个人数据。详见 [Apple 隐私政策](https://www.apple.com/legal/privacy/)。如需技术支持或隐私咨询，请联系 [support@lancet.studio](mailto:support@lancet.studio)。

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

社区版默认 `OPENWB_CHANNEL=community`（`org.openwb.OpenWB`），不链接 StoreKit。Mac App Store 渠道使用独立构建参数 `OPENWB_CHANNEL=store`，对应测试目录位于 `Tests/OpenWB.storekit`。验证试用边界、时钟回拨、账户隔离、退款撤销与重购逻辑：

```sh
xcrun swiftc -swift-version 6 -O -D OPENWB_APPSTORE \
  Sources/StoreAccess.swift Sources/StorePurchases.swift Tests/VerifyStore.swift -o build/VerifyStore
build/VerifyStore
```

## 开源协议与商标声明

[Apache License, Version 2.0 (`Apache-2.0`)](LICENSE) · [NOTICE](NOTICE) · [SECURITY.md](SECURITY.md)

- **商标与品牌边界（Apache-2.0 第 6 条）**：`Apache-2.0` **仅开源源代码**，不授权 **Lancet Studio** 名称与 Logo、**OpenWB** 产品名、官方应用图标及截图（第三方编译或分叉须替换品牌标识并保留版权声明，详见 [TRADEMARKS.md](TRADEMARKS.md)）。
- **参与贡献与商店发行**：Copyright © 2026–2027 Lancet Studio。欢迎直接提交 Pull Request 参与共建（无需签署书面 CLA），合入的贡献可同时惠及 GitHub 开源版与官方 Mac App Store 版，详见 [CONTRIBUTING.md](CONTRIBUTING.md)。

</details>

<details name="lang" open>
<summary><strong>English</strong></summary>

OpenWB is a native offline macOS viewer and annotation workbench for Western blot exposure images on Apple silicon and Intel Macs (macOS 14 or later), supporting **FCZ, SCN, MSCN, 1SC, CLX, 8/16-bit TIFF, PNG, JPEG, BMP, WebP, and ZIP archives**. It provides **global non-destructive display adjustments only** (histogram, black/white levels, global midtone curve, invert, and hold-to-compare original) — **with no local dodge/burn brushes**, keeping raw exposure pixels immutable.

## Download & Installation

- **GitHub Community Build**: Source on `main` is licensed under `Apache-2.0`, free with all features unlocked, no trial, no in-app purchases, and zero `StoreKit` linkage. Download unsigned universal DMGs and `SHA256SUMS.txt` from [Releases](https://github.com/LancetStudio/OpenWB/releases) (historical releases state their respective license). Drag `OpenWB` to **Applications**; because community builds are not notarized, see [Apple's Gatekeeper guide](https://support.apple.com/en-us/102445) if macOS prompts on first launch.
- **Mac App Store Edition**: Signed and distributed by Lancet Studio via Apple StoreKit with a 72-hour full-feature free trial (no auto-billing), one-time lifetime purchase (¥38 in Mainland China; local pricing in other storefronts), no subscription, and Restore Purchases.

Both editions process all images strictly offline on your Mac.

## Key Features

- **Multi-Format Native Offline Parsing**: Reads FluorChem E (`.fcz`), Bio-Rad Image Lab (`.scn` / `.mscn`), Quantity One (`.1sc`), experimental `.clx`, 8/16-bit multi-page TIFF, 8/16-bit PNG, JPEG/BMP/WebP, ZIP archives, `.openwb` projects, and legacy `.magicwb` projects.
- **Global Non-Destructive Levels & Adaptive Histogram**: 128-bin log histogram scaled to intensity occupancy with black/white sliders (fine shadow expansion for low-exposure chemiluminescence), uniform global midtone curve, invert, auto levels, reset, and hold-to-compare original. Local dodge/burn tools are excluded by design; raw pixel values remain unchanged.
- **360° Non-Destructive Free Rotation**: Drag anywhere on canvas, trackpad two-finger twist, inspector 360° dial & `−180° ~ +180°` slider, `0.1°` arrow nudging, and live horizon guides. `±90° / 180°` use lossless pixel transposition; arbitrary angles perform a single bilinear resample from immutable 16-bit source pixels with border median-gray fill.
- **Marker Overlay Alignment**: Import visible-light or prestained Marker images with canvas drag, pixel arrow nudge (`⇧` for 10 px steps), scaling, opacity, and one-click center reset.
- **Lane Annotations & Band Table**: Draw and adjust lane boxes directly on canvas with live numbered band/sample table syncing and full undo/redo (`⌘Z` / `⇧⌘Z`).
- **Safe Derived Exports & Original Protection**:
  - `⇧⌘S` saves the current channel display copy (Save panel by default, or authorized fixed output folder with auto-numbering).
  - `⇧⌘E` exports Merge composites (PNG / 8-bit TIFF / 16-bit TIFF, optional Marker/lanes/labels, or repackaged ZIP keeping originals intact).
  - `⌥⌘E` exports single frames, raw/adjusted 16-bit grayscale TIFF, single-channel derived `.scn`, or single-channel `.fcz` copies (preserving original sensor PNG and `run.xml` byte-for-byte).

## Privacy & Security

OpenWB reads and processes only the images and project files you select on your Mac. It requests no network entitlement, includes no ads or third-party telemetry, and never uploads images, filenames, or annotations.

The Mac App Store edition uses Apple StoreKit solely for trial, purchase, and Restore Purchases; access state stays local and the developer collects no payment or personal data. See [Apple's Privacy Policy](https://www.apple.com/legal/privacy/). For support or privacy inquiries, contact [support@lancet.studio](mailto:support@lancet.studio).

## Build & Test

Open `OpenWB.xcodeproj` in Xcode 16 or later and run the `OpenWB` scheme, or build an unsigned universal community app from Terminal:

```sh
xcodebuild -project OpenWB.xcodeproj -scheme OpenWB -configuration Release \
  -destination 'generic/platform=macOS' ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO \
  -derivedDataPath build/dd CODE_SIGN_IDENTITY=- build
```

Run core codec, security, and export regression tests (synthetic fixtures only, zero external dependencies):

```sh
mkdir -p build
xcrun swiftc -swift-version 6 -O -lz \
  Sources/Core/ZlibCodec.swift Sources/Core/ZipArchive.swift \
  Sources/Core/RasterCodec.swift Sources/Core/ExposureCodec.swift \
  Sources/Core/FCZCodec.swift Sources/Core/WBModels.swift \
  Tests/VerifyCore.swift -o build/VerifyCore
build/VerifyCore
```

The default channel is `OPENWB_CHANNEL=community` (`org.openwb.OpenWB`, no StoreKit linkage). Mac App Store builds use `OPENWB_CHANNEL=store` with local StoreKit test catalog `Tests/OpenWB.storekit`:

```sh
xcrun swiftc -swift-version 6 -O -D OPENWB_APPSTORE \
  Sources/StoreAccess.swift Sources/StorePurchases.swift Tests/VerifyStore.swift -o build/VerifyStore
build/VerifyStore
```

## License & Trademarks

[Apache License, Version 2.0 (`Apache-2.0`)](LICENSE) · [NOTICE](NOTICE) · [SECURITY.md](SECURITY.md)

- **Trademarks & Brand Assets (Apache-2.0 § 6)**: `Apache-2.0` applies **only to the source code** and does **not** grant rights to use the **Lancet Studio** name/logo, **OpenWB** product name, official app icons, screenshots, or bundle identifiers; third-party builds or forks must rebrand and retain required notices — see [TRADEMARKS.md](TRADEMARKS.md).
- **App Store Releases & Contributions**: Copyright © 2026–2027 Lancet Studio. Pull requests are warmly welcomed under `Apache-2.0` (no CLA required); accepted contributions may be shipped in both the GitHub open-source edition and official Mac App Store releases — see [CONTRIBUTING.md](CONTRIBUTING.md).

</details>
