import AppKit
import SwiftUI

struct ContentView: View {
    @ObservedObject var state: AppState
    @State private var sidebarVisible = true
    @State private var inspectorVisible = true
    @State private var isDropTargeted = false

    var body: some View {
        Group {
            if state.frames.isEmpty {
                WelcomeView(state: state)
                    .navigationTitle("OpenWB")
                    .navigationSubtitle("")
            } else {
                HSplitView {
                    if sidebarVisible {
                        FrameSidebarView(state: state)
                            .frame(minWidth: 212, idealWidth: 236, maxWidth: 290)
                    }
                    CanvasWorkspaceView(state: state)
                        .frame(minWidth: 528, idealWidth: 700)
                    if inspectorVisible {
                        WBInspectorView(state: state)
                            .frame(minWidth: 304, idealWidth: 326, maxWidth: 370)
                    }
                }
                .navigationTitle(state.activeFrame?.name ?? "OpenWB")
                .navigationSubtitle(subtitleText)
                .toolbar(id: "OpenWBWorkspace") {
                    ToolbarItem(id: "sidebar", placement: .navigation) {
                        Button {
                            sidebarVisible.toggle()
                        } label: {
                            Label(L10n.tr("曝光图列表"), systemImage: "sidebar.left")
                        }
                        .keyboardShortcut("s", modifiers: [.control, .command])
                        .help(L10n.tr("显示或隐藏左侧列表 (⌃⌘S)"))
                    }
                    ToolbarItem(id: "open", placement: .navigation) {
                        Button {
                            state.presentOpenImagePanel()
                        } label: {
                            Label(L10n.tr("打开曝光图"), systemImage: "folder.badge.plus")
                        }
                        .help(L10n.tr("添加曝光图或项目 (⌘O)"))
                    }
                    ToolbarItem(id: "undo") {
                        Button {
                            state.undo()
                        } label: {
                            Label(L10n.tr("撤销"), systemImage: "arrow.uturn.backward")
                        }
                        .disabled(!state.canUndo)
                        .help(L10n.tr("撤销 (⌘Z)"))
                    }
                    ToolbarItem(id: "redo") {
                        Button {
                            state.redo()
                        } label: {
                            Label(L10n.tr("重做"), systemImage: "arrow.uturn.forward")
                        }
                        .disabled(!state.canRedo)
                        .help(L10n.tr("重做 (⇧⌘Z)"))
                    }
                    ToolbarItem(id: "saveCopy") {
                        Button {
                            state.saveCopy()
                        } label: {
                            Label(L10n.tr("保存副本"), systemImage: "doc.on.doc")
                        }
                        .disabled(state.activeFrame == nil)
                        .help(L10n.tr("保存当前通道显示副本 (⇧⌘S)"))
                    }
                    ToolbarItem(id: "exportMerge") {
                        Button {
                            state.presentExportSheet(isMerge: true)
                        } label: {
                            Label(L10n.tr("导出 Merge 图"), systemImage: "square.and.arrow.up")
                        }
                        .disabled(state.activeFrame == nil)
                        .help(L10n.tr("导出带 Marker 与泳道标注的合并图 (⇧⌘E)"))
                    }
                    ToolbarItem(id: "inspector") {
                        Button {
                            inspectorVisible.toggle()
                        } label: {
                            Label(L10n.tr("检查器"), systemImage: "sidebar.right")
                        }
                        .keyboardShortcut("i", modifiers: [.option, .command])
                        .help(L10n.tr("显示或隐藏右侧检查器 (⌥⌘I)"))
                    }
                }
            }
        }
        .frame(minWidth: 1048, minHeight: 620)
        .background(.background)
        .disabled(state.isBusy)
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8]))
                    .background(Color.accentColor.opacity(0.08))
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
        .overlay {
            if state.isBusy {
                ZStack {
                    Color.black.opacity(0.22)
                    HStack(spacing: 12) {
                        ProgressView().controlSize(.small)
                        Text(state.busyLabel.isEmpty ? L10n.tr("正在处理…") : state.busyLabel)
                            .font(.callout.weight(.medium))
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .workspaceHUD()
                }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard !files.isEmpty else { return false }
            state.openURLs(files)
            return true
        } isTargeted: { active in
            isDropTargeted = active
        }
        .sheet(isPresented: $state.showingExportSheet) {
            ExportSheet(state: state)
        }
        .alert(
            L10n.tr("提示"),
            isPresented: Binding(
                get: { state.errorMessage != nil },
                set: { if !$0 { state.errorMessage = nil } }
            )
        ) {
            Button(L10n.tr("确定"), role: .cancel) { state.errorMessage = nil }
        } message: {
            Text(state.errorMessage ?? "")
        }
    }

    private var subtitleText: String {
        guard let f = state.activeFrame else { return "" }
        var parts = [
            f.formatLabel,
            L10n.fmt("%lld × %lld px", f.displayWidth, f.displayHeight),
            L10n.fmt("%lld 位灰度", f.bits),
        ]
        if f.isRotated { parts.append(L10n.fmt("旋转 %@", f.formattedTotalRotation)) }
        if f.isDerived { parts.append(L10n.tr("派生副本")) }
        if state.hasDirtyFrames { parts.append(L10n.tr("未保存")) }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Welcome Empty State

struct WelcomeView: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(spacing: 24) {
            BrandHeader(subtitle: L10n.tr("查看 Western Blot 原始曝光图，无损调节色阶、对齐 Marker 与标注泳道。"))
            VStack(spacing: 12) {
                HStack(spacing: 12) {
                    CapsuleAction(L10n.tr("打开曝光图…"), systemImage: "doc.badge.plus", primary: true) {
                        state.presentOpenImagePanel()
                    }
                    CapsuleAction(L10n.tr("打开项目…"), systemImage: "folder") {
                        state.presentOpenProjectPanel()
                    }
                }
                .controlSize(.large)
                Text(L10n.tr("拖入 FCZ、PNG、TIFF、SCN、MSCN、1SC、CLX、ZIP 或 .openwb / .magicwb 项目"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(20)
            .workspaceSurface()
        }
        .frame(maxWidth: 480)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Left Sidebar (Exposure Frames & Channels)

struct FrameSidebarView: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(spacing: 14) {
            VStack(spacing: 12) {
                HStack {
                    Text(L10n.tr("曝光图")).font(.headline)
                    Text("\(state.frames.count)")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button {
                        state.presentOpenImagePanel()
                    } label: {
                        Label(L10n.tr("添加曝光图"), systemImage: "plus")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.circle)
                    .help(L10n.tr("添加曝光图或项目 (⌘O)"))
                }
                HStack(spacing: 8) {
                    CapsuleAction(L10n.tr("打开项目")) {
                        state.presentOpenProjectPanel()
                    }
                    CapsuleAction(L10n.tr("清空"), role: .destructive) {
                        state.clearWorkspace()
                    }
                }
            }
            .padding(14)
            .workspaceSurface()

            List(state.frames) { frame in
                FrameRowView(
                    frame: frame,
                    thumbnail: state.thumbnails[frame.id],
                    isActive: state.activeFrame?.id == frame.id,
                    onSelect: { state.activeFrameID = frame.id },
                    onRemove: { state.removeFrame(frame.id) }
                )
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .padding(.vertical, 6)
            .workspaceSurface()
        }
        .padding(12)
        .background(.background)
    }
}

private struct FrameRowView: View {
    let frame: WBFrame
    let thumbnail: CGImage?
    let isActive: Bool
    let onSelect: () -> Void
    let onRemove: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 10) {
                Group {
                    if let thumbnail {
                        Image(decorative: thumbnail, scale: 1.0)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        Rectangle().fill(Color.secondary.opacity(0.15))
                    }
                }
                .frame(width: 40, height: 34)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(.primary.opacity(0.12), lineWidth: 0.5)
                )

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Text(frame.name)
                            .font(.body.weight(isActive ? .semibold : .regular))
                            .foregroundStyle(isActive ? Color.accentColor : .primary)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                        Text(frame.formatLabel)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                    HStack(spacing: 4) {
                        Text(L10n.fmt("%lld×%lld · %lld位", frame.displayWidth, frame.displayHeight, frame.bits))
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(.secondary)
                        if frame.isDerived {
                            Text(L10n.tr("派生"))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.orange)
                        }
                        if frame.isDirty {
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: 6, height: 6)
                                .accessibilityLabel(L10n.tr("有未保存更改"))
                        }
                    }
                }
                .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(isActive ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .contextMenu {
            if let url = frame.sourceURL {
                Button(L10n.tr("在访达中显示")) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                Divider()
            }
            Button(L10n.tr("关闭此图像"), role: .destructive, action: onRemove)
        }
    }
}

// MARK: - Right Inspector (Dual Tab: Display & Marker / Lanes & Export)

struct WBInspectorView: View {
    private enum LaneFieldFocus: Hashable {
        case lane(UUID, WBLaneTextField)
    }

    @ObservedObject var state: AppState
    @State private var sliderRotationToken: Int? = nil
    @State private var sliderSessionInvalidated = false
    @FocusState private var focusedLaneField: LaneFieldFocus?

    var body: some View {
        VStack(spacing: 0) {
            Picker(L10n.tr("检查器标签"), selection: $state.inspectorTab) {
                ForEach(InspectorTab.allCases) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.large)
            .frame(minHeight: 52)

            ScrollView {
                VStack(spacing: 14) {
                    if let frame = state.activeFrame {
                        if state.inspectorTab == .displayAndMarker {
                            levelsCard(frame: frame)
                            rotationCard(frame: frame)
                            markerCard(frame: frame)
                        } else {
                            lanesCard(frame: frame)
                            exportCard(frame: frame)
                        }
                    }
                }
                .font(.callout)
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
            }
        }
        .background(.background)
    }

    // MARK: Levels Card (Global Non-Destructive Only)

    private func levelsCard(frame: WBFrame) -> some View {
        WorkspaceCard(L10n.tr("灰度与色阶")) {
            HistogramView(bins: frame.histogramBins, lo: frame.lo, hi: frame.hi, scale: frame.levelScale)
                .frame(height: 84)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    Text(L10n.tr("黑场")).frame(width: 56, alignment: .leading)
                    TextField(L10n.tr("黑场"), value: loBinding(frame), format: .number)
                        .textFieldStyle(.roundedBorder)
                        .monospacedDigit()
                        .frame(width: 72)
                    Slider(
                        value: Binding(
                            get: { frame.levelScale.position(for: frame.lo) },
                            set: { pos in
                                state.mutateActive(continuous: true, rerender: true) { f in
                                    f.lo = min(f.hi - 1, max(0, f.levelScale.level(for: pos)))
                                }
                            }
                        ),
                        in: 0...1,
                        onEditingChanged: { editing in
                            if editing { state.beginContinuousEdit() } else {
                                state.endContinuousEdit()
                                if let f = state.activeFrame { state.refreshThumbnail(for: f) }
                            }
                        }
                    )
                    .accessibilityLabel(L10n.tr("黑场"))
                    .accessibilityValue("\(frame.lo)")
                    .help(L10n.tr("按当前图像灰度分布比例调节黑场"))
                }

                HStack(spacing: 8) {
                    Text(L10n.tr("白场")).frame(width: 56, alignment: .leading)
                    TextField(L10n.tr("白场"), value: hiBinding(frame), format: .number)
                        .textFieldStyle(.roundedBorder)
                        .monospacedDigit()
                        .frame(width: 72)
                    Slider(
                        value: Binding(
                            get: { frame.levelScale.position(for: frame.hi) },
                            set: { pos in
                                state.mutateActive(continuous: true, rerender: true) { f in
                                    f.hi = max(f.lo + 1, min(65_535, f.levelScale.level(for: pos)))
                                }
                            }
                        ),
                        in: 0...1,
                        onEditingChanged: { editing in
                            if editing { state.beginContinuousEdit() } else {
                                state.endContinuousEdit()
                                if let f = state.activeFrame { state.refreshThumbnail(for: f) }
                            }
                        }
                    )
                    .accessibilityLabel(L10n.tr("白场"))
                    .accessibilityValue("\(frame.hi)")
                    .help(L10n.tr("按当前图像灰度分布比例调节白场"))
                }

                HStack(spacing: 8) {
                    Text(L10n.tr("中间调")).frame(width: 56, alignment: .leading)
                    Slider(
                        value: Binding(
                            get: { Double(frame.midtone) },
                            set: { v in
                                state.mutateActive(continuous: true, rerender: true) { f in
                                    f.midtone = min(100, max(-100, Int(v.rounded())))
                                }
                            }
                        ),
                        in: -100...100,
                        onEditingChanged: { editing in
                            if editing { state.beginContinuousEdit() } else {
                                state.endContinuousEdit()
                                if let f = state.activeFrame { state.refreshThumbnail(for: f) }
                            }
                        }
                    )
                    .accessibilityLabel(L10n.tr("全局中间调曲线"))
                    Text("\(frame.midtone)%")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .trailing)
                }
            }

            SwitchRow(L10n.tr("反相显示"), isOn: Binding(
                get: { frame.displayInverted },
                set: { newVal in
                    guard newVal != frame.displayInverted else { return }
                    state.toggleInvert()
                }
            ))

            HStack(spacing: 8) {
                CapsuleAction(L10n.tr("自动色阶")) { state.applyAutoLevels() }
                CapsuleAction(L10n.tr("重置显示")) { state.resetDisplay() }
            }

            Text(L10n.tr("仅作全局无损显示映射，原始像素数据始终保持不变。"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func loBinding(_ frame: WBFrame) -> Binding<Int> {
        Binding(
            get: { frame.lo },
            set: { v in
                guard let current = state.activeFrame, current.id == frame.id else { return }
                let clamped = min(current.hi - 1, max(0, v))
                guard clamped != current.lo else { return }
                state.mutateActive(rerender: true) { $0.lo = clamped }
                if let f = state.activeFrame { state.refreshThumbnail(for: f) }
            }
        )
    }

    private func hiBinding(_ frame: WBFrame) -> Binding<Int> {
        Binding(
            get: { frame.hi },
            set: { v in
                guard let current = state.activeFrame, current.id == frame.id else { return }
                let clamped = max(current.lo + 1, min(65_535, v))
                guard clamped != current.hi else { return }
                state.mutateActive(rerender: true) { $0.hi = clamped }
                if let f = state.activeFrame { state.refreshThumbnail(for: f) }
            }
        )
    }

    // MARK: Rotation Card (360° Continuous Free Rotation + Lossless 90° Quick Turns)

    private func rotationCard(frame: WBFrame) -> some View {
        WorkspaceCard(L10n.tr("图像旋转")) {
            HStack(spacing: 10) {
                RotationDialView(
                    degrees: frame.rotationDegrees,
                    isSessionActive: state.isAdjustingRotation,
                    onBeginDrag: { state.beginRotationDrag() },
                    onChange: { deg, token in state.setRotation(deg, continuous: true, sessionToken: token) },
                    onEndDrag: { token in state.endRotationDrag(sessionToken: token) },
                    onReset: { state.resetRotation() }
                )

                HStack(spacing: 5) {
                    TextField(
                        L10n.tr("旋转角度"),
                        value: rotationBinding(frame),
                        format: .number.precision(.fractionLength(0...1))
                    )
                    .textFieldStyle(.roundedBorder)
                    .monospacedDigit()
                    .frame(width: 68)
                    Text("°")
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    CapsuleAction(
                        state.activeTool == .rotate ? L10n.tr("拖转中") : L10n.tr("画布拖转"),
                        systemImage: "crop.rotate",
                        primary: state.activeTool == .rotate
                    ) {
                        state.activeTool = (state.activeTool == .rotate) ? .browse : .rotate
                    }
                    .help(L10n.tr("在画布上任意拖动或双指旋转图像 (⌥2)"))
                }
            }

            VStack(spacing: 3) {
                Slider(
                    value: Binding(
                        get: { frame.rotationDegrees },
                        set: { rawVal in
                            guard !sliderSessionInvalidated else { return }
                            let shiftDown = NSEvent.modifierFlags.contains(.shift)
                            let target = shiftDown ? (rawVal / 15.0).rounded() * 15.0 : rawVal
                            if let tok = sliderRotationToken {
                                state.setRotation(target, continuous: true, sessionToken: tok)
                            } else {
                                state.setRotation(target, continuous: false)
                            }
                        }
                    ),
                    in: -180...180,
                    onEditingChanged: { editing in
                        if editing {
                            sliderSessionInvalidated = false
                            sliderRotationToken = state.beginRotationDrag()
                        } else {
                            let tok = sliderRotationToken
                            sliderRotationToken = nil
                            sliderSessionInvalidated = false
                            if let tok {
                                state.endRotationDrag(sessionToken: tok)
                            }
                        }
                    }
                )
                .onDisappear {
                    if let tok = sliderRotationToken {
                        sliderRotationToken = nil
                        sliderSessionInvalidated = false
                        state.endRotationDrag(sessionToken: tok)
                    } else {
                        sliderSessionInvalidated = false
                    }
                }
                .onChange(of: state.isAdjustingRotation) { _, adjusting in
                    if !adjusting && sliderRotationToken != nil {
                        // Keep stale non-nil token and mark invalidated until physical drag ends.
                        sliderSessionInvalidated = true
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
                    if let tok = sliderRotationToken {
                        sliderRotationToken = nil
                        sliderSessionInvalidated = false
                        state.endRotationDrag(sessionToken: tok)
                    } else {
                        sliderSessionInvalidated = false
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                    if let tok = sliderRotationToken {
                        sliderRotationToken = nil
                        sliderSessionInvalidated = false
                        state.endRotationDrag(sessionToken: tok)
                    } else {
                        sliderSessionInvalidated = false
                    }
                }
                .accessibilityLabel(L10n.tr("自由旋转角度"))
                .accessibilityValue(frame.formattedTotalRotation)
                .help(L10n.tr("在 −180° 至 +180° 之间自由调节任意角度（按住 ⇧ 每 15° 吸附）"))

                HStack {
                    Text("−180°")
                    Spacer()
                    Text("−90°")
                    Spacer()
                    Text("0°")
                    Spacer()
                    Text("+90°")
                    Spacer()
                    Text("+180°")
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
            }

            HStack(spacing: 8) {
                CapsuleAction(L10n.tr("左转 90°"), systemImage: "rotate.left") {
                    state.rotateLeft90()
                }
                .help(L10n.tr("向左旋转 90° (⌘L)"))
                CapsuleAction(L10n.tr("右转 90°"), systemImage: "rotate.right") {
                    state.rotateRight90()
                }
                .help(L10n.tr("向右旋转 90° (⌘R)"))
            }

            HStack(spacing: 6) {
                Text(L10n.fmt("当前：%@", frame.formattedTotalRotation))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                if frame.isRotated && frame.isLosslessRotation {
                    Text(L10n.tr("无损转向"))
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
                Spacer()
                if frame.isRotated {
                    Button(L10n.tr("重置旋转")) {
                        state.resetRotation()
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
            }
        }
    }

    private func rotationBinding(_ frame: WBFrame) -> Binding<Double> {
        Binding(
            get: { frame.rotationDegrees },
            set: { v in
                guard let current = state.activeFrame, current.id == frame.id else { return }
                let normalized = WBDisplayEngine.normalizeRotation(v)
                guard normalized != current.rotationDegrees else { return }
                state.setRotation(normalized, continuous: false)
            }
        )
    }

    // MARK: Marker Card

    private func markerCard(frame: WBFrame) -> some View {
        WorkspaceCard(L10n.tr("Marker 对照")) {
            if let m = frame.marker {
                HStack {
                    Text(m.name)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    Button(L10n.tr("替换…")) { state.presentImportMarkerPanel() }
                        .buttonStyle(.link)
                }

                SwitchRow(L10n.tr("显示 Marker"), isOn: Binding(
                    get: { m.show },
                    set: { show in
                        state.mutateActive { $0.marker?.show = show }
                    }
                ))

                let dispW = frame.displayWidth
                let dispH = frame.displayHeight
                let maxXBound = min(1e7, max(Double(dispW), Double(m.width) * m.scale, abs(m.x), 100))
                let maxYBound = min(1e7, max(Double(dispH), Double(m.height) * m.scale, abs(m.y), 100))
                let heightFactor = 100.0 * Double(m.height) / Double(max(1, dispH))
                let scalePct = m.scale * heightFactor
                let maxPct = min(400, WBMarker.maxCenteredScale(width: m.width) * heightFactor)
                let scaleRange = min(5, maxPct * 0.05)...maxPct
                let scaleLabel = String(format: scalePct < 5 ? "%.2f%%" : "%.0f%%", scalePct)

                markerSlider(L10n.tr("水平"), value: m.x, range: -maxXBound...maxXBound, label: "\(Int(m.x.rounded())) px") { val in
                    state.mutateActive(continuous: true) {
                        $0.marker?.x = val
                        $0.markerAnchor = nil
                    }
                }
                markerSlider(L10n.tr("垂直"), value: m.y, range: -maxYBound...maxYBound, label: "\(Int(m.y.rounded())) px") { val in
                    state.mutateActive(continuous: true) {
                        $0.marker?.y = val
                        $0.markerAnchor = nil
                    }
                }
                markerSlider(L10n.tr("缩放"), value: scalePct, range: scaleRange, label: scaleLabel) { pct in
                    state.mutateActive(continuous: true) { f in
                        guard var mm = f.marker else { return }
                        let k = pct * Double(f.displayHeight) / (100.0 * Double(max(1, mm.height)))
                        mm.x = min(1e7, max(-1e7, mm.x + (mm.scale - k) * Double(mm.width) / 2.0))
                        mm.y = min(1e7, max(-1e7, mm.y + (mm.scale - k) * Double(mm.height) / 2.0))
                        mm.scale = k
                        f.marker = mm
                        f.markerAnchor = nil
                    }
                }
                markerSlider(L10n.tr("透明"), value: m.alpha, range: 0...100, label: "\(Int(m.alpha.rounded()))%") { val in
                    state.mutateActive(continuous: true) { $0.marker?.alpha = val }
                }

                HStack(spacing: 8) {
                    CapsuleAction(L10n.tr("居中重置")) { state.centerMarker() }
                    CapsuleAction(L10n.tr("移除 Marker"), role: .destructive) { state.removeMarker() }
                }
            } else {
                Text(L10n.tr("导入可见光或预染 Marker 照片，叠加对齐分子量刻度。"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                CapsuleAction(L10n.tr("导入 Marker…"), systemImage: "ruler") {
                    state.presentImportMarkerPanel()
                }
            }
        }
    }

    private func markerSlider(
        _ title: String,
        value: Double,
        range: ClosedRange<Double>,
        label: String,
        onChange: @escaping @Sendable @MainActor (Double) -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Text(title).frame(width: 50, alignment: .leading)
            Slider(
                value: Binding(
                    get: { min(range.upperBound, max(range.lowerBound, value)) },
                    set: { newValue in MainActor.assumeIsolated { onChange(newValue) } }
                ),
                in: range,
                onEditingChanged: { editing in
                    if editing { state.beginContinuousEdit() } else { state.endContinuousEdit() }
                }
            )
            .accessibilityLabel(L10n.fmt("Marker %@", title))
            Text(label)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 56, alignment: .trailing)
        }
    }

    // MARK: Lanes Table Card

    private func lanesCard(frame: WBFrame) -> some View {
        WorkspaceCard(L10n.tr("泳道与条带表")) {
            HStack(spacing: 8) {
                CapsuleAction(L10n.tr("画泳道框"), systemImage: "rectangle.split.3x1", primary: state.activeTool == .lane) {
                    state.activeTool = .lane
                }
                CapsuleAction(L10n.tr("清空泳道"), role: .destructive) {
                    state.clearLanes()
                }
                .disabled(frame.lanes.isEmpty)
            }

            SwitchRow(L10n.tr("显示泳道框"), isOn: $state.showLaneBoxes)
            SwitchRow(L10n.tr("显示泳道编号"), isOn: $state.showLaneLabels)

            if frame.lanes.isEmpty {
                Text(L10n.tr("切换到「泳道」模式并在画布上横向拖动即可创建泳道框。"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
            } else {
                VStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Text("#")
                            .frame(width: 28)
                        Text(L10n.tr("条带名称"))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(L10n.tr("样本信息"))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Spacer().frame(width: 18)
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)

                    LazyVStack(spacing: 8) {
                        ForEach(Array(frame.lanes.enumerated()), id: \.element.id) { index, lane in
                            let selected = state.selectedLaneID == lane.id
                            HStack(spacing: 6) {
                                Button("\(index + 1)") {
                                    state.activeTool = .lane
                                    state.selectedLaneID = lane.id
                                }
                                .buttonStyle(.bordered)
                                .tint(selected ? .accentColor : nil)
                                .controlSize(.small)
                                .frame(minWidth: 28)

                                TextField(L10n.tr("条带名称"), text: laneTextBinding(lane.id, .name))
                                    .textFieldStyle(.roundedBorder)
                                    .controlSize(.small)
                                    .focused($focusedLaneField, equals: .lane(lane.id, .name))

                                TextField(L10n.tr("样本信息"), text: laneTextBinding(lane.id, .sample))
                                    .textFieldStyle(.roundedBorder)
                                    .controlSize(.small)
                                    .focused($focusedLaneField, equals: .lane(lane.id, .sample))

                                Button(role: .destructive) {
                                    state.deleteLane(id: lane.id)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.caption.weight(.semibold))
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel(L10n.fmt("删除泳道 %lld", index + 1))
                            }
                            .padding(6)
                            .background(
                                Color.accentColor.opacity(selected ? 0.10 : 0),
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                        }
                    }
                }
            }
        }
        .onChange(of: focusedLaneField) { _, next in
            if case .lane(let laneID, let field) = next {
                state.beginLaneTextEdit(laneID: laneID, field: field)
            } else {
                state.endLaneTextEdit()
            }
        }
        .onDisappear {
            state.endLaneTextEdit()
        }
    }

    private func laneTextBinding(_ laneID: UUID, _ field: WBLaneTextField) -> Binding<String> {
        Binding(
            get: {
                guard let lane = state.activeFrame?.lanes.first(where: { $0.id == laneID }) else { return "" }
                return lane[keyPath: field.keyPath]
            },
            set: { val in
                state.updateLaneText(laneID: laneID, field: field, value: val)
            }
        )
    }

    // MARK: Export Card

    private func exportCard(frame: WBFrame) -> some View {
        WorkspaceCard(L10n.tr("保存与导出")) {
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    CapsuleAction(L10n.tr("保存副本"), systemImage: "doc.on.doc") {
                        state.saveCopy()
                    }
                    CapsuleAction(L10n.tr("保存项目"), systemImage: "square.and.arrow.down") {
                        state.saveProject()
                    }
                }
                CapsuleAction(L10n.tr("导出单图 / 格式转换…"), systemImage: "arrow.down.doc") {
                    state.presentExportSheet(isMerge: false)
                }
                CapsuleAction(L10n.tr("导出 Merge 合并图…"), systemImage: "square.and.arrow.up", primary: true) {
                    state.presentExportSheet(isMerge: true)
                }
                .controlSize(.large)
            }
        }
    }
}

// MARK: - Interactive 360° Free-Rotation Dial

private struct RotationDialView: View {
    let degrees: Double
    let isSessionActive: Bool
    let onBeginDrag: () -> Int
    let onChange: (Double, Int) -> Void
    let onEndDrag: (Int) -> Void
    let onReset: () -> Void

    @State private var sessionToken: Int? = nil
    @GestureState private var isDialDragging = false

    private var isDragging: Bool { sessionToken != nil && isSessionActive }

    var body: some View {
        let size: CGFloat = 42
        let center = CGPoint(x: size / 2, y: size / 2)
        let radius: CGFloat = 17

        Canvas { ctx, _ in
            let ringRect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
            ctx.fill(Path(ellipseIn: ringRect), with: .color(Color.secondary.opacity(0.08)))
            ctx.stroke(
                Path(ellipseIn: ringRect),
                with: .color(isDragging ? Color.accentColor : Color.secondary.opacity(0.35)),
                lineWidth: isDragging ? 1.5 : 1.0
            )

            // 8 subtle reference ticks (every 45°)
            for i in 0..<8 {
                let a = (Double(i) * 45.0 - 90.0) * .pi / 180.0
                let len: CGFloat = (i % 2 == 0) ? 3.5 : 2.2
                var tick = Path()
                tick.move(to: CGPoint(x: center.x + CGFloat(cos(a)) * (radius - len), y: center.y + CGFloat(sin(a)) * (radius - len)))
                tick.addLine(to: CGPoint(x: center.x + CGFloat(cos(a)) * radius, y: center.y + CGFloat(sin(a)) * radius))
                ctx.stroke(tick, with: .color(.secondary.opacity(i == 0 ? 0.85 : 0.4)), lineWidth: i == 0 ? 1.4 : 0.9)
            }

            // Angle needle & rim handle (0° at 12 o'clock)
            let rad = (degrees - 90.0) * .pi / 180.0
            let tip = CGPoint(x: center.x + CGFloat(cos(rad)) * (radius - 2), y: center.y + CGFloat(sin(rad)) * (radius - 2))
            var needle = Path()
            needle.move(to: center)
            needle.addLine(to: tip)
            ctx.stroke(needle, with: .color(.accentColor), lineWidth: 1.8)

            let dot = Path(ellipseIn: CGRect(x: center.x - 2.2, y: center.y - 2.2, width: 4.4, height: 4.4))
            ctx.fill(dot, with: .color(.accentColor))

            let knobPt = CGPoint(x: center.x + CGFloat(cos(rad)) * radius, y: center.y + CGFloat(sin(rad)) * radius)
            let knob = Path(ellipseIn: CGRect(x: knobPt.x - 3.5, y: knobPt.y - 3.5, width: 7, height: 7))
            ctx.fill(knob, with: .color(.accentColor))
            ctx.stroke(knob, with: .color(.white), lineWidth: 1.0)
        }
        .frame(width: size, height: size)
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 1)
                .updating($isDialDragging) { _, active, _ in
                    active = true
                }
                .onChanged { value in
                    let tok: Int
                    if let existing = sessionToken {
                        tok = existing
                    } else {
                        tok = onBeginDrag()
                        sessionToken = tok
                    }
                    let dx = Double(value.location.x - center.x)
                    let dy = Double(value.location.y - center.y)
                    guard hypot(dx, dy) >= 2.0 else { return }
                    let rawDeg = atan2(dy, dx) * 180.0 / .pi + 90.0
                    let shift = NSEvent.modifierFlags.contains(.shift)
                    let target = shift ? (rawDeg / 15.0).rounded() * 15.0 : rawDeg
                    onChange(target, tok)
                }
                .onEnded { _ in
                    if let tok = sessionToken {
                        sessionToken = nil
                        onEndDrag(tok)
                    }
                }
        )
        .onChange(of: isDialDragging) { _, active in
            if !active, let tok = sessionToken {
                sessionToken = nil
                onEndDrag(tok)
            }
        }
        .onDisappear {
            if let tok = sessionToken {
                sessionToken = nil
                onEndDrag(tok)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            if let tok = sessionToken {
                sessionToken = nil
                onEndDrag(tok)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            if let tok = sessionToken {
                sessionToken = nil
                onEndDrag(tok)
            }
        }
        .onTapGesture(count: 2) {
            onReset()
        }
        .accessibilityLabel(L10n.tr("360 度旋转旋钮"))
        .accessibilityValue(String(format: "%.1f°", degrees))
        .help(L10n.tr("拖动旋钮在 360° 内自由旋转（按住 ⇧ 每 15° 吸附，双击归零）"))
    }
}

// MARK: - 128-bin Logarithmic Grayscale Histogram

private struct HistogramView: View {
    let bins: [Double]
    let lo: Int
    let hi: Int
    let scale: WBLevelScale
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.primary.opacity(colorScheme == .dark ? 0.06 : 0.04)))
            let maxCount = max(1.0, bins.max() ?? 1.0)
            let top = log1p(maxCount)
            let barW = w / CGFloat(max(1, bins.count))
            let barColor = Color.primary.opacity(colorScheme == .dark ? 0.45 : 0.35)

            for (i, n) in bins.enumerated() {
                let bh = CGFloat(log1p(max(0.0, n)) / top) * (h - 6)
                let rect = CGRect(x: CGFloat(i) * barW, y: h - bh, width: barW + 0.5, height: bh)
                ctx.fill(Path(rect), with: .color(barColor))
            }

            let loX = w * CGFloat(scale.position(for: lo))
            let hiX = w * CGFloat(scale.position(for: hi))
            let maskColor = Color.black.opacity(colorScheme == .dark ? 0.38 : 0.14)
            ctx.fill(Path(CGRect(x: 0, y: 0, width: loX, height: h)), with: .color(maskColor))
            ctx.fill(Path(CGRect(x: hiX, y: 0, width: max(0, w - hiX), height: h)), with: .color(maskColor))

            ctx.fill(Path(CGRect(x: max(0, min(w - 2, loX)), y: 0, width: 2, height: h)), with: .color(.accentColor))
            ctx.fill(Path(CGRect(x: max(0, min(w - 2, hiX - 1)), y: 0, width: 2, height: h)), with: .color(.accentColor))
        }
        .accessibilityLabel(L10n.fmt("灰度直方图，黑场 %lld，白场 %lld", lo, hi))
    }
}

// MARK: - Export Sheet

struct ExportSheet: View {
    @ObservedObject var state: AppState

    private var availableFormats: [WBExportFormat] {
        guard state.activeFrame != nil else { return [.png] }
        if state.exportOptions.isMerge {
            return [.png, .tiff8, .tiff16]
        }
        var list: [WBExportFormat] = [.png, .tiff8, .tiff16, .rawTIFF16, .derivedSCN]
        if scopeFrames.allSatisfy(\.canExportDerivedFCZ) {
            list.append(.derivedFCZ)
        }
        return list
    }

    private var archiveFrames: [WBFrame] {
        guard let zip = state.activeFrame?.archive else { return [] }
        return state.frames.filter { $0.archive?.id == zip.id }
    }

    private var scopeFrames: [WBFrame] {
        guard let f = state.activeFrame else { return [] }
        return state.exportOptions.bundleIntoSourceZIP && f.archive != nil ? archiveFrames : [f]
    }

    var body: some View {
        let frame = state.activeFrame
        let isMerge = state.exportOptions.isMerge
        let hasMarker = scopeFrames.contains { $0.marker?.show == true }
        let hasLanes = scopeFrames.contains { !$0.lanes.isEmpty }
        let allUnmodifiedSensor = !scopeFrames.isEmpty && scopeFrames.allSatisfy(\.isUnmodifiedSensorSource)

        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(isMerge ? L10n.tr("导出合并图") : L10n.tr("导出图像与格式转换"))
                    .font(.title2.bold())
                Spacer()
                if let frame {
                    let keepRawGeometry = state.exportOptions.format == .rawTIFF16 || state.exportOptions.format == .derivedFCZ
                    let outW = keepRawGeometry ? frame.width : frame.displayWidth
                    let outH = keepRawGeometry ? frame.height : frame.displayHeight
                    Text(L10n.fmt("%lld × %lld px", outW, outH))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            WorkspaceCard(L10n.tr("导出格式")) {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    ForEach(availableFormats) { fmt in
                        let title: String = {
                            if fmt == .rawTIFF16 && !allUnmodifiedSensor {
                                return L10n.tr("当前灰度 16 位 TIFF")
                            }
                            return fmt.localizedTitle
                        }()
                        CapsuleAction(title, primary: state.exportOptions.format == fmt) {
                            state.exportOptions.format = fmt
                        }
                    }
                }

                if state.exportOptions.format == .derivedSCN {
                    Toggle(L10n.tr("将当前明暗与反相显示曲线写入 16 位 SCN 像素"), isOn: $state.exportOptions.bakeDisplayIntoSCN)
                        .padding(.top, 4)
                }
            }

            if isMerge {
                WorkspaceCard(L10n.tr("合并图层")) {
                    Toggle(L10n.tr("叠加已显示的 Marker 对照图"), isOn: $state.exportOptions.includeMarker)
                        .disabled(!hasMarker)
                    Toggle(L10n.tr("绘制泳道框"), isOn: $state.exportOptions.includeLaneBoxes)
                        .disabled(!hasLanes)
                    Toggle(L10n.tr("附上泳道编号、条带名称与样本信息"), isOn: $state.exportOptions.includeLaneLabels)
                        .disabled(!hasLanes)
                }
            }

            if let archive = frame?.archive {
                WorkspaceCard(L10n.tr("来源压缩包")) {
                    let limit = archive.bundleLimitMessage(results: archiveFrames.count)
                    let incompatibleFCZ = state.exportOptions.format == .derivedFCZ && !archiveFrames.allSatisfy(\.canExportDerivedFCZ)
                    Toggle(L10n.tr("打包为新 ZIP（原样保留源压缩包中全部文件）"), isOn: Binding(
                        get: { state.exportOptions.bundleIntoSourceZIP },
                        set: { state.setExportBundling($0) }
                    ))
                        .disabled(incompatibleFCZ || limit != nil)
                    if let limit {
                        Text(limit)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else if incompatibleFCZ {
                        Text(L10n.tr("压缩包中有图像无法导出 FCZ 显示副本。请单独导出，或选择其他格式打包。"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Text(exportExplanation)
                .font(.footnote)
                .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button(L10n.tr("取消")) {
                    state.showingExportSheet = false
                }
                .keyboardShortcut(.cancelAction)
                Button(L10n.tr("选择保存位置…")) {
                    state.executeExport()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .buttonBorderShape(.capsule)
            .controlSize(.large)
        }
        .padding(24)
        .frame(width: 480)
        .background(.background)
    }

    private var exportExplanation: String {
        let allUnmodifiedSensor = !scopeFrames.isEmpty && scopeFrames.allSatisfy(\.isUnmodifiedSensorSource)
        let hasRotation = scopeFrames.contains(where: \.isRotated)
        switch state.exportOptions.format {
        case .png:
            return state.exportOptions.isMerge
                ? L10n.tr("导出带显示效果、旋转与勾选标注的 PNG 合并图，并附带 OpenWB 派生标记。原文件保持不变。")
                : L10n.tr("按当前全局色阶、旋转与反相效果导出 PNG，并附带 OpenWB 派生标记。原文件保持不变。")
        case .tiff8:
            return L10n.tr("按当前全局显示范围与旋转效果导出 8 位灰度 TIFF，并附带 OpenWB 派生标记。原文件保持不变。")
        case .tiff16:
            return L10n.tr("按当前全局显示范围与旋转效果导出 16 位灰度 TIFF，并附带 OpenWB 派生标记。原文件保持不变。")
        case .rawTIFF16:
            return allUnmodifiedSensor
                ? L10n.tr("导出未经显示曲线与旋转处理的原始 16 位灰度 TIFF，不含标注与仪器元数据。")
                : L10n.tr("导出当前未旋转灰度，不应用显示曲线。转换过或无法确认原始灰度的图像会标记为派生副本。")
        case .derivedSCN:
            return state.exportOptions.bakeDisplayIntoSCN
                ? L10n.tr("生成带 OpenWB 派生标记的单通道 16 位 SCN，并将当前旋转、明暗与反相曲线写入像素。")
                : L10n.tr("生成带 OpenWB 派生标记的单通道 16 位 SCN，保留当前通道灰度（含旋转，8 位图按比例扩展），不叠加标注。")
        case .derivedFCZ:
            return hasRotation
                ? L10n.tr("保留原始传感器 PNG 与采集记录 run.xml 逐字节不变，仅更新明暗显示参数与预览图（FCZ 格式不含旋转）。")
                : L10n.tr("保留原始传感器 PNG 与采集记录 run.xml 逐字节不变，仅更新分析显示参数与预览图生成 FCZ 显示副本。")
        }
    }
}
