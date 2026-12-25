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
                    .navigationTitle("Open WB")
                    .navigationSubtitle("")
            } else {
                HSplitView {
                    if sidebarVisible {
                        FrameSidebarView(state: state)
                            .frame(minWidth: 212, idealWidth: 236, maxWidth: 290)
                    }
                    CanvasWorkspaceView(state: state)
                        .frame(minWidth: 480, idealWidth: 700)
                    if inspectorVisible {
                        WBInspectorView(state: state)
                            .frame(minWidth: 304, idealWidth: 326, maxWidth: 370)
                    }
                }
                .navigationTitle(state.activeFrame?.name ?? "Open WB")
                .navigationSubtitle(subtitleText)
                .toolbar(id: "OpenWBWorkspace") {
                    ToolbarItem(id: "sidebar", placement: .navigation) {
                        Button {
                            sidebarVisible.toggle()
                        } label: {
                            Label("曝光图列表", systemImage: "sidebar.left")
                        }
                        .keyboardShortcut("s", modifiers: [.control, .command])
                        .help("显示或隐藏左侧列表 (⌃⌘S)")
                    }
                    ToolbarItem(id: "open", placement: .navigation) {
                        Button {
                            state.presentOpenImagePanel()
                        } label: {
                            Label("打开曝光图", systemImage: "folder.badge.plus")
                        }
                        .help("添加曝光图或项目 (⌘O)")
                    }
                    ToolbarItem(id: "undo") {
                        Button {
                            state.undo()
                        } label: {
                            Label("撤销", systemImage: "arrow.uturn.backward")
                        }
                        .disabled(!state.canUndo)
                        .help("撤销 (⌘Z)")
                    }
                    ToolbarItem(id: "redo") {
                        Button {
                            state.redo()
                        } label: {
                            Label("重做", systemImage: "arrow.uturn.forward")
                        }
                        .disabled(!state.canRedo)
                        .help("重做 (⇧⌘Z)")
                    }
                    ToolbarItem(id: "saveCopy") {
                        Button {
                            state.saveCopy()
                        } label: {
                            Label("保存副本", systemImage: "doc.on.doc")
                        }
                        .disabled(state.activeFrame == nil)
                        .help("保存当前通道显示副本 (⇧⌘S)")
                    }
                    ToolbarItem(id: "exportMerge") {
                        Button {
                            state.presentExportSheet(isMerge: true)
                        } label: {
                            Label("导出 Merge 图", systemImage: "square.and.arrow.up")
                        }
                        .disabled(state.activeFrame == nil)
                        .help("导出带 Marker 与泳道标注的合并图 (⇧⌘E)")
                    }
                    ToolbarItem(id: "inspector") {
                        Button {
                            inspectorVisible.toggle()
                        } label: {
                            Label("检查器", systemImage: "sidebar.right")
                        }
                        .keyboardShortcut("i", modifiers: [.option, .command])
                        .help("显示或隐藏右侧检查器 (⌥⌘I)")
                    }
                }
            }
        }
        .frame(minWidth: 1000, minHeight: 620)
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
                        Text(state.busyLabel.isEmpty ? "正在处理…" : state.busyLabel)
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
            "提示",
            isPresented: Binding(
                get: { state.errorMessage != nil },
                set: { if !$0 { state.errorMessage = nil } }
            )
        ) {
            Button("确定", role: .cancel) { state.errorMessage = nil }
        } message: {
            Text(state.errorMessage ?? "")
        }
    }

    private var subtitleText: String {
        guard let f = state.activeFrame else { return "" }
        var parts = [f.formatLabel, "\(f.width) × \(f.height) px", "\(f.bits) 位灰度"]
        if f.isDerived { parts.append("派生副本") }
        if state.hasDirtyFrames { parts.append("未保存") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Welcome Empty State

struct WelcomeView: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(spacing: 24) {
            BrandHeader(subtitle: "查看 Western Blot 原始曝光图，无损调节色阶、对齐 Marker 与标注泳道。")
            VStack(spacing: 12) {
                HStack(spacing: 12) {
                    CapsuleAction("打开曝光图…", systemImage: "doc.badge.plus", primary: true) {
                        state.presentOpenImagePanel()
                    }
                    CapsuleAction("打开项目…", systemImage: "folder") {
                        state.presentOpenProjectPanel()
                    }
                }
                .controlSize(.large)
                Text("拖入 FCZ、PNG、TIFF、SCN、MSCN、1SC、CLX、ZIP 或 .openwb / .magicwb 项目")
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
                    Text("曝光图").font(.headline)
                    Text("\(state.frames.count)")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button {
                        state.presentOpenImagePanel()
                    } label: {
                        Label("添加曝光图", systemImage: "plus")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.circle)
                    .help("添加曝光图或项目 (⌘O)")
                }
                HStack(spacing: 8) {
                    CapsuleAction("打开项目") {
                        state.presentOpenProjectPanel()
                    }
                    CapsuleAction("清空", role: .destructive) {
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
                        Text("\(frame.width)×\(frame.height) · \(frame.bits)位")
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(.secondary)
                        if frame.isDerived {
                            Text("派生")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.orange)
                        }
                        if frame.isDirty {
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: 6, height: 6)
                                .accessibilityLabel("有未保存更改")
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
                Button("在访达中显示") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                Divider()
            }
            Button("关闭此图像", role: .destructive, action: onRemove)
        }
    }
}

// MARK: - Right Inspector (Dual Tab: Display & Marker / Lanes & Export)

struct WBInspectorView: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(spacing: 0) {
            Picker("检查器标签", selection: $state.inspectorTab) {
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
        WorkspaceCard("灰度与色阶") {
            HistogramView(bins: frame.histogramBins, lo: frame.lo, hi: frame.hi)
                .frame(height: 84)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    Text("黑场").frame(width: 44, alignment: .leading)
                    TextField("黑场", value: loBinding(frame), format: .number)
                        .textFieldStyle(.roundedBorder)
                        .monospacedDigit()
                        .frame(width: 72)
                    Slider(
                        value: Binding(
                            get: { Double(frame.lo) },
                            set: { v in
                                state.mutateActive(recordHistory: false, rerender: true) { f in
                                    f.lo = min(f.hi - 1, max(0, Int(v.rounded())))
                                }
                            }
                        ),
                        in: 0...65_534,
                        onEditingChanged: { editing in
                            if editing { state.beginSliderEdit() } else {
                                state.endSliderEdit()
                                if let f = state.activeFrame { state.refreshThumbnail(for: f) }
                            }
                        }
                    )
                    .accessibilityLabel("黑场")
                }

                HStack(spacing: 8) {
                    Text("白场").frame(width: 44, alignment: .leading)
                    TextField("白场", value: hiBinding(frame), format: .number)
                        .textFieldStyle(.roundedBorder)
                        .monospacedDigit()
                        .frame(width: 72)
                    Slider(
                        value: Binding(
                            get: { Double(frame.hi) },
                            set: { v in
                                state.mutateActive(recordHistory: false, rerender: true) { f in
                                    f.hi = max(f.lo + 1, min(65_535, Int(v.rounded())))
                                }
                            }
                        ),
                        in: 1...65_535,
                        onEditingChanged: { editing in
                            if editing { state.beginSliderEdit() } else {
                                state.endSliderEdit()
                                if let f = state.activeFrame { state.refreshThumbnail(for: f) }
                            }
                        }
                    )
                    .accessibilityLabel("白场")
                }

                HStack(spacing: 8) {
                    Text("中间调").frame(width: 44, alignment: .leading)
                    Slider(
                        value: Binding(
                            get: { Double(frame.midtone) },
                            set: { v in
                                state.mutateActive(recordHistory: false, rerender: true) { f in
                                    f.midtone = min(100, max(-100, Int(v.rounded())))
                                }
                            }
                        ),
                        in: -100...100,
                        onEditingChanged: { editing in
                            if editing { state.beginSliderEdit() } else {
                                state.endSliderEdit()
                                if let f = state.activeFrame { state.refreshThumbnail(for: f) }
                            }
                        }
                    )
                    .accessibilityLabel("全局中间调曲线")
                    Text("\(frame.midtone)%")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .trailing)
                }
            }

            SwitchRow("反相显示", isOn: Binding(
                get: { frame.displayInverted },
                set: { newVal in
                    guard newVal != frame.displayInverted else { return }
                    state.toggleInvert()
                }
            ))

            HStack(spacing: 8) {
                CapsuleAction("自动色阶") { state.applyAutoLevels() }
                CapsuleAction("重置显示") { state.resetDisplay() }
            }

            Text("仅作全局无损显示映射，原始像素数据始终保持不变。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func loBinding(_ frame: WBFrame) -> Binding<Int> {
        Binding(
            get: { frame.lo },
            set: { v in
                let clamped = min(frame.hi - 1, max(0, v))
                guard clamped != frame.lo else { return }
                state.mutateActive(recordHistory: true, rerender: true) { $0.lo = clamped }
                if let f = state.activeFrame { state.refreshThumbnail(for: f) }
            }
        )
    }

    private func hiBinding(_ frame: WBFrame) -> Binding<Int> {
        Binding(
            get: { frame.hi },
            set: { v in
                let clamped = max(frame.lo + 1, min(65_535, v))
                guard clamped != frame.hi else { return }
                state.mutateActive(recordHistory: true, rerender: true) { $0.hi = clamped }
                if let f = state.activeFrame { state.refreshThumbnail(for: f) }
            }
        )
    }

    // MARK: Marker Card

    private func markerCard(frame: WBFrame) -> some View {
        WorkspaceCard("Marker 对照") {
            if let m = frame.marker {
                HStack {
                    Text(m.name)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    Button("替换…") { state.presentImportMarkerPanel() }
                        .buttonStyle(.link)
                }

                SwitchRow("显示 Marker", isOn: Binding(
                    get: { m.show },
                    set: { show in
                        state.mutateActive(recordHistory: true) { $0.marker?.show = show }
                    }
                ))

                let maxXBound = max(Double(frame.width), Double(m.width) * m.scale, abs(m.x), 100)
                let maxYBound = max(Double(frame.height), Double(m.height) * m.scale, abs(m.y), 100)
                let scalePct = max(5, min(400, (m.scale * 100.0 * Double(m.height) / Double(max(1, frame.height))).rounded()))

                markerSlider("水平", value: m.x, range: -maxXBound...maxXBound, label: "\(Int(m.x.rounded())) px") { val in
                    state.mutateActive(recordHistory: false) { $0.marker?.x = val }
                }
                markerSlider("垂直", value: m.y, range: -maxYBound...maxYBound, label: "\(Int(m.y.rounded())) px") { val in
                    state.mutateActive(recordHistory: false) { $0.marker?.y = val }
                }
                markerSlider("缩放", value: scalePct, range: 5...400, label: "\(Int(scalePct))%") { pct in
                    state.mutateActive(recordHistory: false) { f in
                        guard var mm = f.marker else { return }
                        let k = pct * Double(f.height) / (100.0 * Double(max(1, mm.height)))
                        mm.x += (mm.scale - k) * Double(mm.width) / 2.0
                        mm.y += (mm.scale - k) * Double(mm.height) / 2.0
                        mm.scale = k
                        f.marker = mm
                    }
                }
                markerSlider("透明", value: m.alpha, range: 0...100, label: "\(Int(m.alpha.rounded()))%") { val in
                    state.mutateActive(recordHistory: false) { $0.marker?.alpha = val }
                }

                HStack(spacing: 8) {
                    CapsuleAction("居中重置") { state.centerMarker() }
                    CapsuleAction("移除 Marker", role: .destructive) { state.removeMarker() }
                }
            } else {
                Text("导入可见光或预染 Marker 照片，叠加对齐分子量刻度。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                CapsuleAction("导入 Marker…", systemImage: "ruler") {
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
            Text(title).frame(width: 34, alignment: .leading)
            Slider(
                value: Binding(
                    get: { min(range.upperBound, max(range.lowerBound, value)) },
                    set: { newValue in MainActor.assumeIsolated { onChange(newValue) } }
                ),
                in: range,
                onEditingChanged: { editing in
                    if editing { state.beginSliderEdit() } else { state.endSliderEdit() }
                }
            )
            .accessibilityLabel("Marker \(title)")
            Text(label)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 56, alignment: .trailing)
        }
    }

    // MARK: Lanes Table Card

    private func lanesCard(frame: WBFrame) -> some View {
        WorkspaceCard("泳道与条带表") {
            HStack(spacing: 8) {
                CapsuleAction("画泳道框", systemImage: "rectangle.split.3x1", primary: state.activeTool == .lane) {
                    state.activeTool = .lane
                }
                CapsuleAction("清空泳道", role: .destructive) {
                    state.clearLanes()
                }
                .disabled(frame.lanes.isEmpty)
            }

            SwitchRow("显示泳道框", isOn: $state.showLaneBoxes)
            SwitchRow("显示泳道编号", isOn: $state.showLaneLabels)

            if frame.lanes.isEmpty {
                Text("切换到「泳道」模式并在画布上横向拖动即可创建泳道框。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
            } else {
                VStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Text("#")
                            .frame(width: 28)
                        Text("条带名称")
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text("样本信息")
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Spacer().frame(width: 18)
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)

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

                            TextField("条带名称", text: laneNameBinding(lane.id))
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)

                            TextField("样本信息", text: laneSampleBinding(lane.id))
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)

                            Button(role: .destructive) {
                                state.deleteLane(id: lane.id)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("删除泳道 \(index + 1)")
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

    private func laneNameBinding(_ laneID: UUID) -> Binding<String> {
        Binding(
            get: { state.activeFrame?.lanes.first(where: { $0.id == laneID })?.name ?? "" },
            set: { val in
                state.mutateActive(recordHistory: true) { f in
                    if let i = f.lanes.firstIndex(where: { $0.id == laneID }) {
                        f.lanes[i].name = String(val.prefix(120))
                    }
                }
            }
        )
    }

    private func laneSampleBinding(_ laneID: UUID) -> Binding<String> {
        Binding(
            get: { state.activeFrame?.lanes.first(where: { $0.id == laneID })?.sample ?? "" },
            set: { val in
                state.mutateActive(recordHistory: true) { f in
                    if let i = f.lanes.firstIndex(where: { $0.id == laneID }) {
                        f.lanes[i].sample = String(val.prefix(120))
                    }
                }
            }
        )
    }

    // MARK: Export Card

    private func exportCard(frame: WBFrame) -> some View {
        WorkspaceCard("保存与导出") {
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    CapsuleAction("保存副本", systemImage: "doc.on.doc") {
                        state.saveCopy()
                    }
                    CapsuleAction("保存项目", systemImage: "square.and.arrow.down") {
                        state.saveProject()
                    }
                }
                CapsuleAction("导出单图 / 格式转换…", systemImage: "arrow.down.doc") {
                    state.presentExportSheet(isMerge: false)
                }
                CapsuleAction("导出 Merge 合并图…", systemImage: "square.and.arrow.up", primary: true) {
                    state.presentExportSheet(isMerge: true)
                }
                .controlSize(.large)
            }
        }
    }
}

// MARK: - 128-bin Logarithmic Grayscale Histogram

private struct HistogramView: View {
    let bins: [UInt32]
    let lo: Int
    let hi: Int
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.primary.opacity(colorScheme == .dark ? 0.06 : 0.04)))
            let maxCount = Double(bins.max() ?? 1)
            let top = log1p(max(1.0, maxCount))
            let barW = w / CGFloat(max(1, bins.count))
            let barColor = Color.primary.opacity(colorScheme == .dark ? 0.45 : 0.35)

            for (i, n) in bins.enumerated() {
                let bh = CGFloat(log1p(Double(n)) / top) * (h - 6)
                let rect = CGRect(x: CGFloat(i) * barW, y: h - bh, width: barW + 0.5, height: bh)
                ctx.fill(Path(rect), with: .color(barColor))
            }

            let loX = w * CGFloat(lo) / 65535.0
            let hiX = w * CGFloat(hi) / 65535.0
            let maskColor = Color.black.opacity(colorScheme == .dark ? 0.38 : 0.14)
            ctx.fill(Path(CGRect(x: 0, y: 0, width: loX, height: h)), with: .color(maskColor))
            ctx.fill(Path(CGRect(x: hiX, y: 0, width: max(0, w - hiX), height: h)), with: .color(maskColor))

            ctx.fill(Path(CGRect(x: max(0, min(w - 2, loX)), y: 0, width: 2, height: h)), with: .color(.accentColor))
            ctx.fill(Path(CGRect(x: max(0, min(w - 2, hiX - 1)), y: 0, width: 2, height: h)), with: .color(.accentColor))
        }
        .accessibilityLabel("灰度直方图，黑场 \(lo)，白场 \(hi)")
    }
}

// MARK: - Export Sheet

struct ExportSheet: View {
    @ObservedObject var state: AppState

    private var availableFormats: [WBExportFormat] {
        guard let f = state.activeFrame else { return [.png] }
        if state.exportOptions.isMerge {
            return [.png, .tiff8, .tiff16]
        }
        var list: [WBExportFormat] = [.png, .tiff8, .tiff16, .rawTIFF16, .derivedSCN]
        if f.canExportDerivedFCZ {
            list.append(.derivedFCZ)
        }
        return list
    }

    private var scopeFrames: [WBFrame] {
        guard let f = state.activeFrame else { return [] }
        if state.exportOptions.bundleIntoSourceZIP, let zip = f.archive {
            return state.frames.filter { $0.archive?.id == zip.id }
        }
        return [f]
    }

    var body: some View {
        let frame = state.activeFrame
        let isMerge = state.exportOptions.isMerge
        let hasMarker = scopeFrames.contains { $0.marker != nil }
        let hasLanes = scopeFrames.contains { !$0.lanes.isEmpty }
        let allUnmodifiedSensor = !scopeFrames.isEmpty && scopeFrames.allSatisfy(\.isUnmodifiedSensorSource)

        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(isMerge ? "导出合并图" : "导出图像与格式转换")
                    .font(.title2.bold())
                Spacer()
                if let frame {
                    Text("\(frame.width) × \(frame.height) px")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            WorkspaceCard("导出格式") {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    ForEach(availableFormats) { fmt in
                        let title: String = {
                            if fmt == .rawTIFF16 && !allUnmodifiedSensor {
                                return "当前灰度 16 位 TIFF"
                            }
                            return fmt.rawValue
                        }()
                        CapsuleAction(title, primary: state.exportOptions.format == fmt) {
                            state.exportOptions.format = fmt
                        }
                    }
                }

                if state.exportOptions.format == .derivedSCN {
                    Toggle("将当前明暗与反相显示曲线写入 16 位 SCN 像素", isOn: $state.exportOptions.bakeDisplayIntoSCN)
                        .padding(.top, 4)
                }
            }

            if isMerge {
                WorkspaceCard("合并图层") {
                    Toggle("叠加 Marker 对照图", isOn: $state.exportOptions.includeMarker)
                        .disabled(!hasMarker)
                    Toggle("绘制泳道框", isOn: $state.exportOptions.includeLaneBoxes)
                        .disabled(!hasLanes)
                    Toggle("附上泳道编号、条带名称与样本信息", isOn: $state.exportOptions.includeLaneLabels)
                        .disabled(!hasLanes)
                }
            }

            if frame?.archive != nil {
                WorkspaceCard("来源压缩包") {
                    Toggle("打包为新 ZIP（原样保留源压缩包中全部文件）", isOn: $state.exportOptions.bundleIntoSourceZIP)
                        .onChange(of: state.exportOptions.bundleIntoSourceZIP) { _, _ in
                            let scope = scopeFrames
                            if !scope.contains(where: { $0.marker != nil }) {
                                state.exportOptions.includeMarker = false
                            }
                            if !scope.contains(where: { !$0.lanes.isEmpty }) {
                                state.exportOptions.includeLaneBoxes = false
                                state.exportOptions.includeLaneLabels = false
                            }
                        }
                }
            }

            Text(exportExplanation)
                .font(.footnote)
                .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button("取消") {
                    state.showingExportSheet = false
                }
                .keyboardShortcut(.cancelAction)
                Button("选择保存位置…") {
                    state.executeExport()
                }
                .buttonStyle(.borderedProminent)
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
        switch state.exportOptions.format {
        case .png:
            return state.exportOptions.isMerge
                ? "导出带显示效果与勾选标注的 PNG 合并图，并附带 Open WB 派生标记。原文件保持不变。"
                : "按当前全局色阶与反相效果导出 PNG，并附带 Open WB 派生标记。原文件保持不变。"
        case .tiff8:
            return "按当前全局显示范围导出 8 位灰度 TIFF，并附带 Open WB 派生标记。原文件保持不变。"
        case .tiff16:
            return "按当前全局显示范围导出 16 位灰度 TIFF，并附带 Open WB 派生标记。原文件保持不变。"
        case .rawTIFF16:
            return allUnmodifiedSensor
                ? "导出未经显示曲线缩放的原始 16 位灰度 TIFF，不含标注与仪器元数据。"
                : "导出当前 16 位灰度 TIFF（来源于派生副本或非仪器原图，不含未修改原始传感器保证）。"
        case .derivedSCN:
            return state.exportOptions.bakeDisplayIntoSCN
                ? "生成带 Open WB 派生标记的单通道 16 位 SCN，并将当前全局明暗与反相曲线写入像素。"
                : "生成带 Open WB 派生标记的单通道 16 位 SCN，保留当前通道灰度（8 位图按比例扩展），不叠加标注。"
        case .derivedFCZ:
            return "保留原始传感器 PNG 与采集记录 run.xml 逐字节不变，仅更新分析显示参数与预览图生成 FCZ 显示副本。"
        }
    }
}
