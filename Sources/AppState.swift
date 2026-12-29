import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

enum WBToolMode: String, CaseIterable, Identifiable {
    case browse = "浏览"
    case rotate = "旋转"
    case lane = "泳道"
    case marker = "Marker"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .browse: return "hand.draw"
        case .rotate: return "crop.rotate"
        case .lane: return "rectangle.split.3x1"
        case .marker: return "ruler"
        }
    }

    var hint: String {
        switch self {
        case .browse: return "拖动平移 · 滚轮或双指缩放"
        case .rotate: return "画布任意处拖动或双指自由旋转 · ⇧ 每 15° 吸附 · ←/→ 微调 0.1°"
        case .lane: return "横向拖动画泳道 · 拖动边线可微调 · ⌘⌫ 删除选中泳道"
        case .marker: return "拖动对齐 Marker · 方向键微调（⇧ 10 px）"
        }
    }
}

enum InspectorTab: Int, CaseIterable, Identifiable {
    case displayAndMarker = 0
    case lanesAndExport = 1

    var id: Int { rawValue }
    var title: String {
        switch self {
        case .displayAndMarker: return "显示与 Marker"
        case .lanesAndExport: return "泳道与导出"
        }
    }
}

@MainActor
final class AppState: ObservableObject {
    @Published var frames: [WBFrame] = []
    @Published var activeFrameID: UUID? = nil {
        didSet {
            if activeFrameID != oldValue {
                cancelRotationSession(rerender: false)
                if activeTool == .marker && activeFrame?.marker == nil {
                    activeTool = .browse
                }
                selectedLaneID = nil
                isComparingOriginal = false
                hoverReadout = nil
                activeCGImage = nil
                activeImageSignature = nil
                activeUnrotatedCGImage = nil
                activeUnrotatedSignature = nil
                activeBorderFillByte = 255
                activeMarkerCGImage = nil
                resetViewportToFit()
                scheduleRender(debounceMs: 0)
                scheduleMarkerRender()
            }
        }
    }

    @Published var activeTool: WBToolMode = .browse
    @Published var inspectorTab: InspectorTab = .displayAndMarker
    @Published var selectedLaneID: UUID? = nil
    @Published var showLaneBoxes: Bool = true
    @Published var showLaneLabels: Bool = true
    @Published var isComparingOriginal: Bool = false {
        didSet {
            if isComparingOriginal != oldValue {
                if isComparingOriginal {
                    cancelRotationSession(rerender: false)
                }
                scheduleRender(debounceMs: 0)
            }
        }
    }
    @Published var isAdjustingRotation: Bool = false

    // Viewport
    var viewportSize: CGSize = .zero
    @Published var zoomScale: CGFloat = 1.0
    @Published var panOffset: CGSize = .zero
    @Published var isFitting: Bool = true
    @Published var hoverReadout: (x: Int, y: Int, raw: UInt16)? = nil

    // Rendered images
    @Published var activeCGImage: CGImage? = nil
    @Published var activeImageSignature: String? = nil
    @Published var activeUnrotatedCGImage: CGImage? = nil
    @Published var activeUnrotatedSignature: String? = nil
    @Published var activeBorderFillByte: UInt8 = 255
    @Published var activeMarkerCGImage: CGImage? = nil
    @Published var thumbnails: [UUID: CGImage] = [:]

    var activeBorderFillColor: Color {
        let v = CGFloat(activeBorderFillByte) / 255.0
        if let cs = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2),
           let cg = CGColor(colorSpace: cs, components: [v, 1.0]) {
            return Color(cgColor: cg)
        }
        return Color(white: Double(v))
    }

    func frameDisplayKey(for frame: WBFrame) -> String {
        "\(frame.id.uuidString):\(frame.displaySignature)"
    }

    func frameUnrotatedKey(for frame: WBFrame) -> String {
        "\(frame.id.uuidString):\(frame.unrotatedDisplaySignature)"
    }

    // Activity & sheets
    @Published var isBusy: Bool = false {
        didSet {
            if isBusy {
                cancelRotationSession(rerender: false)
            } else if !pendingOpenURLs.isEmpty {
                Task { @MainActor in
                    guard !self.isBusy, !self.pendingOpenURLs.isEmpty else { return }
                    let next = self.pendingOpenURLs
                    self.pendingOpenURLs.removeAll()
                    self.openURLs(next)
                }
            }
        }
    }
    @Published var busyLabel: String = ""
    @Published var statusBanner: String? = nil
    @Published var errorMessage: String? = nil
    @Published var showingExportSheet: Bool = false
    @Published var exportOptions: WBExportOptions = WBExportOptions()

    // Project persistence & protected source file guard (never overwrite opened originals or legacy projects)
    @Published var currentProjectURL: URL? = nil
    @Published var mustSaveAsNewProject: Bool = false
    private enum SourceKey: Hashable, Sendable {
        case path(String)
        case fileID(Data)
    }
    private var protectedSources: Set<SourceKey> = []

    // Optional user-authorized Copy Folder (App Sandbox security-scoped bookmark)
    @Published var copyFolderPathDisplay: String? = nil
    private static let copyBookmarkKey = "OpenWB.CopyOutputFolderBookmark"

    private var nextStateID = 1
    private var renderTask: Task<Void, Never>?
    private var markerRenderTask: Task<Void, Never>?
    private var renderGeneration = 0
    private var markerGeneration = 0
    private var pendingOpenURLs: [URL] = []
    private var savedFrameIDs: [UUID]?
    private var isEditingContinuously = false
    private var continuousStateID: Int?
    private var rotationSessionToken: Int = 0
    private var bannerClearTask: Task<Void, Never>?

    #if OPENWB_APPSTORE
    let store = StorePurchases()
    private var deferredLaunchURLs: [URL] = []

    func accessChanged(_ access: StoreAccess) {
        if access.allowsWork(at: Date()) {
            let urls = deferredLaunchURLs
            deferredLaunchURLs.removeAll()
            if !urls.isEmpty { openURLs(urls) }
        } else {
            showingExportSheet = false
            pendingOpenURLs.removeAll()
            if access == .revoked || access == .expired {
                deferredLaunchURLs.removeAll()
            }
        }
    }
    #endif

    var canWork: Bool {
        #if OPENWB_APPSTORE
        return store.allowsWork()
        #else
        return true
        #endif
    }

    init() {
        refreshCopyFolderDisplay()
    }

    // MARK: - Active Frame Helpers

    var activeIndex: Int? {
        if let id = activeFrameID, let idx = frames.firstIndex(where: { $0.id == id }) {
            return idx
        }
        return frames.isEmpty ? nil : 0
    }

    var activeFrame: WBFrame? {
        guard let idx = activeIndex else { return nil }
        return frames[idx]
    }

    var hasDirtyFrames: Bool {
        frames.contains(where: \.isDirty) || projectContentsChanged
    }

    private var projectContentsChanged: Bool {
        guard let savedFrameIDs else { return false }
        return savedFrameIDs != frames.map(\.id)
    }

    var canUndo: Bool {
        !(activeFrame?.past.isEmpty ?? true)
    }

    var canRedo: Bool {
        !(activeFrame?.future.isEmpty ?? true)
    }

    func showBanner(_ message: String) {
        statusBanner = message
        bannerClearTask?.cancel()
        bannerClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            if self?.statusBanner == message {
                self?.statusBanner = nil
            }
        }
    }

    // MARK: - Viewport

    func resetViewportToFit() {
        isFitting = true
        panOffset = .zero
        zoomScale = 1.0
    }

    func setZoom100() {
        isFitting = false
        panOffset = .zero
        zoomScale = 1.0
    }

    func zoomIn() {
        zoomFromCenter(factor: 1.25)
    }

    func zoomOut() {
        zoomFromCenter(factor: 0.8)
    }

    private func zoomFromCenter(factor: CGFloat) {
        guard viewportSize.width > 0, viewportSize.height > 0 else { return }
        let center = CGPoint(x: viewportSize.width / 2, y: viewportSize.height / 2)
        zoomAround(factor: factor, anchor: center, viewportSize: viewportSize)
    }

    func zoomAround(factor: CGFloat, anchor: CGPoint, viewportSize: CGSize) {
        guard let frame = activeFrame else { return }
        let oldScale = effectiveDisplayScale(frame: frame, viewport: viewportSize)
        let minimum = min(0.01, fitScale(frame: frame, viewport: viewportSize) / 2)
        let newZoom = min(24.0, max(minimum, oldScale * factor))
        let ratio = newZoom / oldScale
        let cx = viewportSize.width / 2
        let cy = viewportSize.height / 2
        panOffset = CGSize(
            width: (anchor.x - cx) * (1 - ratio) + panOffset.width * ratio,
            height: (anchor.y - cy) * (1 - ratio) + panOffset.height * ratio
        )
        zoomScale = newZoom
        isFitting = false
    }

    func fitScale(frame: WBFrame, viewport: CGSize, original: Bool = false) -> CGFloat {
        let usableW = max(1, viewport.width - 40)
        let usableH = max(1, viewport.height - 40)
        let w = original ? frame.width : frame.displayWidth
        let h = original ? frame.height : frame.displayHeight
        return min(usableW / CGFloat(w), usableH / CGFloat(h), 8.0)
    }

    func effectiveDisplayScale(frame: WBFrame, viewport: CGSize, original: Bool = false) -> CGFloat {
        isFitting ? fitScale(frame: frame, viewport: viewport, original: original) : zoomScale
    }

    // MARK: - Undo / Redo & Mutations

    private func recordUndo(at idx: Int, before: WBUndoSnapshot? = nil) {
        let snap = before ?? frames[idx].snapshot()
        frames[idx].past.append(snap)
        frames[idx].stateID = nextStateID
        nextStateID += 1
        frames[idx].future.removeAll()
        if frames[idx].past.count > 50 {
            frames[idx].past.removeFirst(frames[idx].past.count - 50)
        }
    }

    func beginContinuousEdit() {
        guard canWork, activeIndex != nil else { return }
        isEditingContinuously = true
        continuousStateID = nil
    }

    func endContinuousEdit() {
        isEditingContinuously = false
        continuousStateID = nil
    }

    func mutateActive(continuous: Bool = false, rerender: Bool = false, _ body: (inout WBFrame) -> Void) {
        guard canWork, let idx = activeIndex else { return }
        let before = frames[idx].snapshot()
        body(&frames[idx])
        guard frames[idx].snapshot() != before else { return }
        let grouped = continuous && isEditingContinuously
        if !grouped || continuousStateID != before.stateID {
            recordUndo(at: idx, before: before)
            continuousStateID = grouped ? frames[idx].stateID : nil
        }
        if rerender {
            scheduleRender(debounceMs: 12)
        }
    }

    func undo() {
        guard canWork, let idx = activeIndex, let prev = frames[idx].past.popLast() else { return }
        frames[idx].future.append(frames[idx].snapshot())
        restoreSnapshot(prev, at: idx)
    }

    func redo() {
        guard canWork, let idx = activeIndex, let next = frames[idx].future.popLast() else { return }
        frames[idx].past.append(frames[idx].snapshot())
        restoreSnapshot(next, at: idx)
    }

    private func restoreSnapshot(_ snapshot: WBUndoSnapshot, at idx: Int) {
        cancelRotationSession(rerender: false)
        let previousDisplay = frames[idx].displaySignature
        frames[idx].restore(snapshot)
        if frames[idx].displaySignature != previousDisplay {
            refreshThumbnail(for: frames[idx])
        }
        selectedLaneID = nil
        if frames[idx].marker == nil && activeTool == .marker {
            activeTool = .browse
        }
        scheduleRender(debounceMs: 0)
        scheduleMarkerRender()
    }

    // MARK: - Display Adjustments (Global Non-Destructive Only)

    func applyAutoLevels() {
        guard canWork, let idx = activeIndex else { return }
        let f = frames[idx]
        guard f.lo != f.autoLo || f.hi != f.autoHi || f.midtone != 0 || f.useCalibration else { return }
        recordUndo(at: idx)
        frames[idx].lo = f.autoLo
        frames[idx].hi = f.autoHi
        frames[idx].midtone = 0
        frames[idx].useCalibration = false
        scheduleRender(debounceMs: 0)
        refreshThumbnail(for: frames[idx])
    }

    func resetDisplay() {
        guard canWork, let idx = activeIndex else { return }
        let initD = frames[idx].initialDisplay
        let f = frames[idx]
        guard f.lo != initD.lo || f.hi != initD.hi || f.displayInverted != initD.inv ||
                f.midtone != initD.midtone || f.useCalibration != initD.useCalibration || f.isRotated else { return }
        cancelRotationSession(rerender: false)
        recordUndo(at: idx)
        let oldSize = frames[idx].displaySize
        let oldRotation = frames[idx].rotationDegrees
        frames[idx].lo = initD.lo
        frames[idx].hi = initD.hi
        frames[idx].displayInverted = initD.inv
        frames[idx].midtone = initD.midtone
        frames[idx].useCalibration = initD.useCalibration
        frames[idx].rotationDegrees = 0.0
        reconcileGeometry(at: idx, fallbackSize: oldSize, fallbackRotation: oldRotation)
        scheduleRender(debounceMs: 0)
        refreshThumbnail(for: frames[idx])
        showBanner("已恢复导入时的默认显示参数")
    }

    func toggleInvert() {
        guard canWork else { return }
        mutateActive(rerender: true) { f in
            f.displayInverted.toggle()
        }
        if let f = activeFrame { refreshThumbnail(for: f) }
    }

    // MARK: - Non-Destructive Free Rotation (360° Continuous + Lossless 90° Multiples)

    func isActiveRotationSession(_ token: Int) -> Bool {
        isAdjustingRotation && token == rotationSessionToken
    }

    @discardableResult
    func beginRotationDrag() -> Int {
        guard canWork, activeFrame != nil else { return 0 }
        rotationSessionToken &+= 1
        let token = rotationSessionToken
        isAdjustingRotation = true
        if !isEditingContinuously {
            beginContinuousEdit()
        }
        return token
    }

    func endRotationDrag(sessionToken: Int? = nil) {
        if let token = sessionToken, token != rotationSessionToken {
            return
        }
        let wasAdjusting = isAdjustingRotation
        rotationSessionToken &+= 1
        isAdjustingRotation = false
        endContinuousEdit()
        if wasAdjusting, let f = activeFrame {
            scheduleRender(debounceMs: 0)
            refreshThumbnail(for: f)
        }
    }

    func cancelRotationSession(rerender: Bool = true) {
        let wasAdjusting = isAdjustingRotation
        rotationSessionToken &+= 1
        isAdjustingRotation = false
        endContinuousEdit()
        if wasAdjusting && rerender, let f = activeFrame {
            scheduleRender(debounceMs: 0)
            refreshThumbnail(for: f)
        }
    }

    private func projectGeometry(for f: inout WBFrame, fallbackSize: (width: Int, height: Int), fallbackRotation: Double) {
        let newSize = f.displaySize
        if var m = f.marker {
            let anchor = f.markerAnchor ?? WBMarkerAnchor(width: fallbackSize.width, height: fallbackSize.height, x: m.x, y: m.y)
            if f.markerAnchor == nil { f.markerAnchor = anchor }
            let dx = Double(newSize.width - anchor.width) / 2.0
            let dy = Double(newSize.height - anchor.height) / 2.0
            m.x = min(1e7, max(-1e7, anchor.x + dx))
            m.y = min(1e7, max(-1e7, anchor.y + dy))
            f.marker = m
        }
        if let anchor = f.laneAnchor {
            f.lanes = WBDisplayEngine.projectLanes(
                anchor.lanes,
                fromWidth: anchor.width,
                toWidth: newSize.width,
                fromRotation: anchor.rotationDegrees,
                toRotation: f.rotationDegrees
            )
        } else if !f.lanes.isEmpty {
            let anchor = WBLaneAnchor(width: fallbackSize.width, lanes: f.lanes, rotationDegrees: fallbackRotation)
            f.laneAnchor = anchor
            f.lanes = WBDisplayEngine.projectLanes(
                anchor.lanes,
                fromWidth: anchor.width,
                toWidth: newSize.width,
                fromRotation: anchor.rotationDegrees,
                toRotation: f.rotationDegrees
            )
        }
    }

    private func reconcileGeometry(at idx: Int, fallbackSize: (width: Int, height: Int), fallbackRotation: Double) {
        projectGeometry(for: &frames[idx], fallbackSize: fallbackSize, fallbackRotation: fallbackRotation)
        if let sel = selectedLaneID, !frames[idx].lanes.contains(where: { $0.id == sel }) {
            selectedLaneID = nil
        }
    }

    private func applyRotation(degrees: Double, continuous: Bool, sessionToken: Int? = nil) {
        guard canWork, let idx = activeIndex else { return }
        if continuous, let token = sessionToken, !isActiveRotationSession(token) {
            return
        }
        let nextDeg = WBDisplayEngine.normalizeRotation(degrees)
        guard frames[idx].rotationDegrees != nextDeg else { return }
        guard WBDisplayEngine.validatedRotatedSize(
            width: frames[idx].width,
            height: frames[idx].height,
            rotationDegrees: nextDeg
        ) != nil else {
            showBanner("该图像旋转至此角度时尺寸超过上限，已保留原角度（仍支持 90° 无损转向）")
            return
        }
        let canSkipLiveCPU = continuous && isAdjustingRotation &&
            activeUnrotatedCGImage != nil &&
            activeUnrotatedSignature == frameUnrotatedKey(for: frames[idx])
        mutateActive(continuous: continuous, rerender: !canSkipLiveCPU) { f in
            let prevSize = f.displaySize
            let prevRotation = f.rotationDegrees
            if f.laneAnchor == nil && !f.lanes.isEmpty {
                f.laneAnchor = WBLaneAnchor(width: prevSize.width, lanes: f.lanes, rotationDegrees: prevRotation)
            }
            if f.markerAnchor == nil, let m = f.marker {
                f.markerAnchor = WBMarkerAnchor(width: prevSize.width, height: prevSize.height, x: m.x, y: m.y)
            }
            f.rotationDegrees = nextDeg
            projectGeometry(for: &f, fallbackSize: prevSize, fallbackRotation: prevRotation)
        }
        if let sel = selectedLaneID, let cur = activeFrame, !cur.lanes.contains(where: { $0.id == sel }) {
            selectedLaneID = nil
        }
        if !continuous, let f = activeFrame {
            scheduleRender(debounceMs: 0)
            refreshThumbnail(for: f)
        }
    }

    func setRotation(_ degrees: Double, continuous: Bool, sessionToken: Int? = nil) {
        applyRotation(degrees: degrees, continuous: continuous, sessionToken: sessionToken)
    }

    func rotateBy(_ deltaDegrees: Double) {
        guard let f = activeFrame else { return }
        cancelRotationSession(rerender: false)
        var next = WBDisplayEngine.normalizeRotation(f.rotationDegrees + deltaDegrees)
        if next == -180.0 { next = 180.0 }
        applyRotation(degrees: next, continuous: false)
    }

    func rotateLeft90() {
        rotateBy(-90.0)
    }

    func rotateRight90() {
        rotateBy(90.0)
    }

    func rotate180() {
        rotateBy(180.0)
    }

    func resetRotation() {
        cancelRotationSession(rerender: false)
        applyRotation(degrees: 0.0, continuous: false)
    }

    // MARK: - Marker Controls

    func presentImportMarkerPanel() {
        guard canWork, !isBusy, activeFrame != nil else { return }
        let panel = NSOpenPanel()
        panel.title = "选择 Marker 图像"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = Self.markerContentTypes
        if panel.runModal() == .OK, let url = panel.url {
            importMarker(from: url)
        }
    }

    func importMarker(from url: URL) {
        guard canWork, !isBusy, let targetID = activeFrame?.id, let targetFrame = activeFrame else { return }
        isBusy = true
        busyLabel = "正在读取 Marker \(url.lastPathComponent)…"
        let tw = targetFrame.displayWidth
        let th = targetFrame.displayHeight
        let budget = max(0, WBFileLoader.maxSharedDecodedBytes - WBFileLoader.workspaceBytes(frames))

        Task.detached(priority: .userInitiated) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let rv = try? url.resourceValues(forKeys: [.fileSizeKey, .fileResourceIdentifierKey])
                if let size = rv?.fileSize, size > WBFileLoader.maxSingleFileBytes {
                    throw WBError.limitExceeded("Marker 文件超过 384 MiB 上限。")
                }
                let data = try Data(contentsOf: url)
                let res = try WBFileLoader.load(
                    bytes: data,
                    fileName: url.lastPathComponent,
                    sourceURL: nil,
                    allowArchive: false,
                    remainingDecodedBytes: budget
                )
                guard let first = res.frames.first else {
                    throw WBError.invalidData("未能从该文件中读取 Marker 图像。")
                }
                let marker = WBFileLoader.makeMarker(from: first, targetWidth: tw, targetHeight: th)
                let multiple = res.frames.count > 1
                let keys = Self.sourceKeys(for: url, values: rv)
                await MainActor.run {
                    self.isBusy = false
                    self.busyLabel = ""
                    guard self.canWork, let idx = self.frames.firstIndex(where: { $0.id == targetID }) else { return }
                    let markerBytes = marker.rawPixels.count * 2
                    // Do not subtract the replaced marker because recordUndo retains its immutable buffer in history.
                    let liveUsed = WBFileLoader.workspaceBytes(self.frames) + markerBytes
                    guard liveUsed <= WBFileLoader.maxSharedDecodedBytes else {
                        self.errorMessage = "导入 Marker 失败：工作区内存预算已满，请先关闭部分图像。"
                        return
                    }
                    self.protectedSources.formUnion(keys)
                    self.recordUndo(at: idx)
                    self.frames[idx].marker = marker
                    self.frames[idx].markerAnchor = nil
                    self.activeTool = .marker
                    self.scheduleMarkerRender()
                    if multiple {
                        self.showBanner("已载入第一个通道作为 Marker")
                    } else {
                        self.showBanner("已导入 Marker：\(marker.name)")
                    }
                }
            } catch {
                await MainActor.run {
                    self.isBusy = false
                    self.busyLabel = ""
                    self.errorMessage = "导入 Marker 失败：\(error.localizedDescription)"
                }
            }
        }
    }

    func centerMarker() {
        mutateActive { f in
            guard var m = f.marker else { return }
            let placement = WBMarker.centered(width: m.width, height: m.height, inWidth: f.displayWidth, inHeight: f.displayHeight)
            m.scale = placement.scale
            m.x = placement.x
            m.y = placement.y
            m.alpha = 60
            m.show = true
            f.marker = m
            f.markerAnchor = nil
        }
    }

    func removeMarker() {
        mutateActive { f in
            f.marker = nil
            f.markerAnchor = nil
        }
        activeMarkerCGImage = nil
        if activeTool == .marker { activeTool = .browse }
    }

    func nudgeMarker(dx: Double, dy: Double) {
        guard activeFrame?.marker != nil else { return }
        mutateActive { f in
            guard var m = f.marker else { return }
            m.x = min(1e7, max(-1e7, m.x + dx))
            m.y = min(1e7, max(-1e7, m.y + dy))
            m.show = true
            f.marker = m
            f.markerAnchor = nil
        }
    }

    // MARK: - Lane Controls

    func addLane(x0: Double, x1: Double) {
        guard canWork, let idx = activeIndex else { return }
        let f = frames[idx]
        guard f.lanes.count < 1024 else {
            showBanner("每张图像最多添加 1024 个泳道")
            return
        }
        let lo = min(Double(f.displayWidth), max(0, min(x0, x1).rounded()))
        let hi = min(Double(f.displayWidth), max(0, max(x0, x1).rounded()))
        guard hi - lo >= 2 else { return }
        recordUndo(at: idx)
        let lane = WBLane(x: lo, end: hi)
        frames[idx].lanes.append(lane)
        frames[idx].lanes.sort { $0.x < $1.x }
        frames[idx].laneAnchor = nil
        selectedLaneID = lane.id
        showLaneBoxes = true
    }

    func sortLanesKeepingSelection() {
        guard canWork, let idx = activeIndex else { return }
        frames[idx].lanes.sort { $0.x < $1.x }
    }

    func deleteLane(id: UUID) {
        guard canWork, let idx = activeIndex else { return }
        guard frames[idx].lanes.contains(where: { $0.id == id }) else { return }
        recordUndo(at: idx)
        frames[idx].lanes.removeAll { $0.id == id }
        if let anchor = frames[idx].laneAnchor {
            if anchor.lanes.contains(where: { $0.id == id }) {
                let remaining = anchor.lanes.filter { $0.id != id }
                frames[idx].laneAnchor = remaining.isEmpty
                    ? nil
                    : WBLaneAnchor(width: anchor.width, lanes: remaining, rotationDegrees: anchor.rotationDegrees)
            } else {
                // Legacy anchor could not be reliably matched to edited lane IDs; invalidate to avoid resurrection.
                frames[idx].laneAnchor = nil
            }
        }
        if selectedLaneID == id { selectedLaneID = nil }
    }

    func clearLanes() {
        guard canWork, let idx = activeIndex,
              !frames[idx].lanes.isEmpty || frames[idx].laneAnchor != nil else { return }
        recordUndo(at: idx)
        frames[idx].lanes.removeAll()
        frames[idx].laneAnchor = nil
        selectedLaneID = nil
    }

    // MARK: - Opening Files & Projects

    static var markerContentTypes: [UTType] {
        [.tiff, .png, .jpeg, .bmp, .webP] +
            ["fcz", "scn", "mscn", "1sc", "clx"].compactMap { UTType(filenameExtension: $0) }
    }

    static var supportedImageContentTypes: [UTType] {
        markerContentTypes + [.zip] + ["openwb", "magicwb"].compactMap { UTType(filenameExtension: $0) }
    }

    func presentOpenImagePanel() {
        guard canWork else { return }
        let panel = NSOpenPanel()
        panel.title = "打开 Western Blot 曝光图或项目"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = Self.supportedImageContentTypes
        if panel.runModal() == .OK {
            openURLs(panel.urls)
        }
    }

    func presentOpenProjectPanel() {
        guard canWork else { return }
        let panel = NSOpenPanel()
        panel.title = "打开 OpenWB 项目 (.openwb / .magicwb)"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        var projectTypes: [UTType] = []
        for ext in ["openwb", "magicwb"] {
            if let t = UTType(filenameExtension: ext) { projectTypes.append(t) }
        }
        if !projectTypes.isEmpty {
            panel.allowedContentTypes = projectTypes
        }
        if panel.runModal() == .OK, let url = panel.url {
            openURLs([url])
        }
    }

    func openURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        #if OPENWB_APPSTORE
        guard canWork else {
            if store.access == .checking || store.access == .locked {
                deferredLaunchURLs.append(contentsOf: urls)
            }
            return
        }
        #endif
        if isBusy {
            pendingOpenURLs.append(contentsOf: urls)
            return
        }

        let currentBytes = WBFileLoader.workspaceBytes(frames)
        let currentCount = frames.count
        let hadExistingFrames = !frames.isEmpty
        isBusy = true
        busyLabel = "正在读取 \(urls.first?.lastPathComponent ?? "文件")…"

        Task.detached(priority: .userInitiated) {
            var loadedFrames: [WBFrame] = []
            var allWarnings: [String] = []
            var errors: [String] = []
            var remainingBudget = max(0, WBFileLoader.maxSharedDecodedBytes - currentBytes)
            var mustSaveNew = false
            var openedProjectURL: URL?
            var openedFiles = 0
            var hasCLX = false
            var newProtectedSources = Set<SourceKey>()

            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    let rv = try? url.resourceValues(forKeys: [.fileSizeKey, .fileResourceIdentifierKey])
                    if let sz = rv?.fileSize, sz > WBFileLoader.maxSingleFileBytes {
                        throw WBError.limitExceeded("单个文件不能超过 384 MiB。")
                    }
                    let bytes = try Data(contentsOf: url)
                    let ext = url.pathExtension.lowercased()
                    let isProject = ext == "openwb" || ext == "magicwb"
                    let res = try WBFileLoader.load(
                        bytes: bytes,
                        fileName: url.lastPathComponent,
                        sourceURL: isProject || ext == "zip" ? nil : url,
                        allowArchive: true,
                        remainingDecodedBytes: remainingBudget
                    )
                    if currentCount + loadedFrames.count + res.frames.count > WBFileLoader.maxWorkspaceFrames {
                        throw WBError.limitExceeded("工作区最多同时容纳 512 张图像。")
                    }
                    let used = WBFileLoader.workspaceBytes(res.frames)
                    guard used <= remainingBudget else {
                        throw WBError.limitExceeded("工作区内存预算已满，请分批导入。")
                    }
                    remainingBudget -= used
                    loadedFrames.append(contentsOf: res.frames)
                    allWarnings.append(contentsOf: res.warnings)
                    if res.mustSaveAsNewProject || ext == "magicwb" { mustSaveNew = true }
                    if res.isExperimentalCLX { hasCLX = true }

                    openedFiles += 1
                    newProtectedSources.formUnion(Self.sourceKeys(for: url, values: rv))
                    if isProject { openedProjectURL = url }
                } catch {
                    errors.append("\(url.lastPathComponent)：\(error.localizedDescription)")
                }
            }

            var thumbs: [UUID: CGImage] = [:]
            for f in loadedFrames {
                if let img = WBDisplayEngine.renderThumbnail(f) {
                    thumbs[f.id] = img
                }
            }

            await MainActor.run {
                self.isBusy = false
                self.busyLabel = ""
                guard self.canWork else { return }

                self.protectedSources.formUnion(newProtectedSources)

                if !loadedFrames.isEmpty {
                    self.frames.append(contentsOf: loadedFrames)
                    for (id, cg) in thumbs { self.thumbnails[id] = cg }
                    // Adding files to an existing project and opening a mixed batch both require Save As.
                    let mixedProject = self.currentProjectURL != nil ||
                        (openedProjectURL != nil && (openedFiles > 1 || hadExistingFrames))
                    if mixedProject || mustSaveNew {
                        self.mustSaveAsNewProject = true
                        self.currentProjectURL = nil
                    } else if let openedProjectURL {
                        self.currentProjectURL = openedProjectURL
                    }
                    if openedProjectURL != nil, self.savedFrameIDs == nil {
                        self.savedFrameIDs = mixedProject ? [] : loadedFrames.map(\.id)
                    }
                    self.activeFrameID = loadedFrames[0].id

                    let hasDerived = loadedFrames.contains(where: \.isDerived)
                    if hasCLX {
                        let note = "CLX 为试验性读取，请与仪器软件核对尺寸和灰度。"
                        if !allWarnings.isEmpty || !errors.isEmpty {
                            allWarnings.append(note)
                        } else {
                            self.showBanner(hasDerived ? "含派生副本。\(note)" : note)
                        }
                    } else if hasDerived {
                        self.showBanner("已打开派生副本，图像包含转换或处理记录。")
                    } else if loadedFrames.count > 1 {
                        self.showBanner("已导入 \(loadedFrames.count) 个图像通道")
                    }
                }

                if !errors.isEmpty {
                    let prefix = loadedFrames.isEmpty ? "" : "部分文件未能打开：\n"
                    allWarnings.append(prefix + errors.prefix(5).joined(separator: "\n"))
                }
                if !allWarnings.isEmpty {
                    self.errorMessage = allWarnings.joined(separator: "\n")
                }
            }
        }
    }

    private nonisolated static func sourceKeys(for url: URL, values: URLResourceValues?) -> Set<SourceKey> {
        var keys: Set<SourceKey> = [.path(url.resolvingSymlinksInPath().standardizedFileURL.path)]
        if let rid = values?.fileResourceIdentifier,
           let data = try? NSKeyedArchiver.archivedData(withRootObject: rid, requiringSecureCoding: true) {
            keys.insert(.fileID(data))
        }
        return keys
    }

    private func isProtectedDestination(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.fileResourceIdentifierKey])
        return !protectedSources.isDisjoint(with: Self.sourceKeys(for: url, values: values))
    }

    /// Prompts user before discarding unsaved edits. Returns `true` if caller may proceed.
    func confirmDiscardIfNeeded(for targets: [WBFrame], actionLabel: String) -> Bool {
        let discardingProjectChanges = targets.count == frames.count && projectContentsChanged
        guard discardingProjectChanges || targets.contains(where: \.isDirty) else { return true }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "当前有尚未保存的更改"
        alert.informativeText = "\(actionLabel)将放弃未保存的项目图像变更、色阶、Marker 或泳道标注。"
        alert.addButton(withTitle: "保存项目…")
        alert.addButton(withTitle: "不保存并继续")
        alert.addButton(withTitle: "取消")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            saveProject()
            return false
        case .alertSecondButtonReturn:
            return true
        default:
            return false
        }
    }

    func removeFrame(_ id: UUID) {
        guard let idx = frames.firstIndex(where: { $0.id == id }) else { return }
        guard confirmDiscardIfNeeded(for: [frames[idx]], actionLabel: "关闭「\(frames[idx].name)」") else { return }
        frames.remove(at: idx)
        thumbnails.removeValue(forKey: id)
        if frames.isEmpty {
            clearWorkspace(confirmed: true)
        } else if activeFrameID == id {
            let nextIdx = min(idx, frames.count - 1)
            activeFrameID = frames[nextIdx].id
        }
    }

    func clearWorkspace(confirmed: Bool = false) {
        if !confirmed, !confirmDiscardIfNeeded(for: frames, actionLabel: "清空工作区") { return }
        renderTask?.cancel()
        markerRenderTask?.cancel()
        frames.removeAll()
        thumbnails.removeAll()
        cancelRotationSession(rerender: false)
        activeFrameID = nil
        activeCGImage = nil
        activeImageSignature = nil
        activeUnrotatedCGImage = nil
        activeUnrotatedSignature = nil
        activeBorderFillByte = 255
        activeMarkerCGImage = nil
        selectedLaneID = nil
        isComparingOriginal = false
        hoverReadout = nil
        currentProjectURL = nil
        savedFrameIDs = nil
        mustSaveAsNewProject = false
        protectedSources.removeAll()
        activeTool = .browse
        resetViewportToFit()
    }

    // MARK: - Off-Main Rendering

    func scheduleRender(debounceMs: Int) {
        renderTask?.cancel()
        guard let frame = activeFrame else {
            activeCGImage = nil
            activeImageSignature = nil
            activeUnrotatedCGImage = nil
            activeUnrotatedSignature = nil
            return
        }
        renderGeneration += 1
        let gen = renderGeneration
        let targetID = frame.id
        let comparing = isComparingOriginal
        let snapshotFrame = frame
        let expectedSig = comparing ? "original:\(targetID.uuidString)" : frameDisplayKey(for: frame)
        let expectedUnrotatedSig = frameUnrotatedKey(for: frame)
        let needUnrotated = !comparing && (activeUnrotatedSignature != expectedUnrotatedSig || activeUnrotatedCGImage == nil)
        renderTask = Task.detached(priority: .userInitiated) {
            if debounceMs > 0 {
                try? await Task.sleep(for: .milliseconds(debounceMs))
            }
            if Task.isCancelled { return }
            if comparing {
                let cg = WBDisplayEngine.renderFrame(snapshotFrame, original: true)
                await MainActor.run {
                    guard gen == self.renderGeneration, self.activeFrame?.id == targetID else { return }
                    self.activeCGImage = cg
                    self.activeImageSignature = expectedSig
                }
            } else {
                let bundle = WBDisplayEngine.renderFramePreviewBundle(snapshotFrame, includeUnrotated: needUnrotated)
                await MainActor.run {
                    guard gen == self.renderGeneration, self.activeFrame?.id == targetID else { return }
                    self.activeCGImage = bundle.image
                    self.activeImageSignature = expectedSig
                    self.activeBorderFillByte = bundle.borderFillByte
                    if let base = bundle.unrotated {
                        self.activeUnrotatedCGImage = base
                        self.activeUnrotatedSignature = expectedUnrotatedSig
                    }
                }
            }
        }
    }

    func scheduleMarkerRender() {
        markerRenderTask?.cancel()
        guard let frame = activeFrame, let marker = frame.marker else {
            activeMarkerCGImage = nil
            return
        }
        markerGeneration += 1
        let gen = markerGeneration
        let targetID = frame.id
        markerRenderTask = Task.detached(priority: .userInitiated) {
            let cg = WBDisplayEngine.renderMarker(marker)
            await MainActor.run {
                guard gen == self.markerGeneration, self.activeFrame?.id == targetID else { return }
                self.activeMarkerCGImage = cg
            }
        }
    }

    func refreshThumbnail(for frame: WBFrame) {
        let id = frame.id
        let sig = frame.displaySignature
        let copy = frame
        Task.detached(priority: .utility) {
            guard let cg = WBDisplayEngine.renderThumbnail(copy) else { return }
            await MainActor.run {
                if let current = self.frames.first(where: { $0.id == id }), current.displaySignature == sig {
                    self.thumbnails[id] = cg
                }
            }
        }
    }

    // MARK: - Copy Output Folder Security-Scoped Bookmark (App Sandbox Safe)

    func refreshCopyFolderDisplay() {
        guard let bookmark = UserDefaults.standard.data(forKey: Self.copyBookmarkKey) else {
            copyFolderPathDisplay = nil
            return
        }
        var stale = false
        if let url = try? URL(
            resolvingBookmarkData: bookmark,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        ) {
            copyFolderPathDisplay = url.path
        } else {
            copyFolderPathDisplay = nil
        }
    }

    func chooseCopyOutputFolder() {
        let panel = NSOpenPanel()
        panel.title = "选择「保存副本」默认输出目录"
        panel.prompt = "授权此目录"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try url.bookmarkData(
                    options: [.withSecurityScope],
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
                UserDefaults.standard.set(data, forKey: Self.copyBookmarkKey)
                copyFolderPathDisplay = url.path
                showBanner("已授权副本输出目录：\(url.lastPathComponent)")
            } catch {
                errorMessage = "保存目录授权失败：\(error.localizedDescription)"
            }
        }
    }

    func clearCopyOutputFolder() {
        UserDefaults.standard.removeObject(forKey: Self.copyBookmarkKey)
        copyFolderPathDisplay = nil
    }

    private func resolveCopyFolderURL() -> URL? {
        guard let bookmark = UserDefaults.standard.data(forKey: Self.copyBookmarkKey) else { return nil }
        var stale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmark,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        ) else {
            return nil
        }
        if stale {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let refreshed = try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil) {
                UserDefaults.standard.set(refreshed, forKey: Self.copyBookmarkKey)
            }
        }
        return url
    }

    /// Exclusively creates a new file in `directory` with auto-numbering (`name (2).ext`), never overwriting
    /// and never publishing a partial file on write/close failure.
    private nonisolated static func writeExclusively(data: Data, preferredName: String, in directory: URL) throws -> URL {
        let leaf = WBFileLoader.cleanLeaf(preferredName)
        let ext = (leaf as NSString).pathExtension
        let base = ext.isEmpty ? leaf : String(leaf.dropLast(ext.count + 1))
        let dotExt = ext.isEmpty ? "" : ".\(ext)"

        func writeAllAndClose(_ data: Data, to url: URL) throws -> (dev: dev_t, ino: ino_t)? {
            let fd = url.withUnsafeFileSystemRepresentation { cPath -> Int32 in
                guard let cPath else { errno = EINVAL; return -1 }
                return Darwin.open(cPath, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
            }
            if fd < 0 {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                    NSLocalizedDescriptionKey: String(cString: strerror(errno)),
                ])
            }
            var writeErr: Int32 = 0
            data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var written = 0
                while written < rawBuf.count {
                    let n = Darwin.write(fd, base.advanced(by: written), rawBuf.count - written)
                    if n > 0 {
                        written += n
                    } else if n < 0 && errno == EINTR {
                        continue
                    } else {
                        writeErr = errno == 0 ? EIO : errno
                        break
                    }
                }
            }
            var st = stat()
            let fstatOK = Darwin.fstat(fd, &st) == 0
            let fstatErr: Int32 = fstatOK ? 0 : (errno == 0 ? EIO : errno)
            let closeErr: Int32 = Darwin.close(fd) == 0 ? 0 : (errno == 0 ? EIO : errno)
            if writeErr != 0 || !fstatOK || closeErr != 0 {
                url.withUnsafeFileSystemRepresentation { cPath in
                    guard let cPath else { return }
                    if fstatOK {
                        var cur = stat()
                        if Darwin.lstat(cPath, &cur) == 0, cur.st_dev == st.st_dev, cur.st_ino == st.st_ino {
                            _ = Darwin.unlink(cPath)
                        }
                    } else {
                        _ = Darwin.unlink(cPath)
                    }
                }
                let code = writeErr != 0 ? writeErr : (fstatErr != 0 ? fstatErr : closeErr)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [
                    NSLocalizedDescriptionKey: String(cString: strerror(code)),
                ])
            }
            return (st.st_dev, st.st_ino)
        }

        let tempURL = directory.appendingPathComponent(".openwb-copy-\(UUID().uuidString).tmp")
        var tempIdentity: (dev: dev_t, ino: ino_t)? = nil
        var tempStaged = false
        do {
            tempIdentity = try writeAllAndClose(data, to: tempURL)
            tempStaged = true
        } catch let err as NSError where err.domain == NSPOSIXErrorDomain &&
            [Int(EACCES), Int(EPERM), Int(ENOTSUP), Int(EINVAL)].contains(err.code) {
            tempStaged = false
        }
        defer {
            if tempStaged, let expected = tempIdentity {
                tempURL.withUnsafeFileSystemRepresentation { cPath in
                    guard let cPath else { return }
                    var cur = stat()
                    if Darwin.lstat(cPath, &cur) == 0, cur.st_dev == expected.dev, cur.st_ino == expected.ino {
                        _ = Darwin.unlink(cPath)
                    }
                }
            }
        }

        func verifyTempIdentity() throws {
            guard let expected = tempIdentity else {
                throw WBError.invalidData("临时文件身份不可用，已中止保存。")
            }
            let matched = tempURL.withUnsafeFileSystemRepresentation { cPath -> Bool in
                guard let cPath else { return false }
                var cur = stat()
                return Darwin.lstat(cPath, &cur) == 0 && cur.st_dev == expected.dev && cur.st_ino == expected.ino
            }
            guard matched else {
                tempStaged = false
                throw WBError.invalidData("临时文件已被外部修改，已中止保存。")
            }
        }

        for i in 1...9999 {
            let candidateName = i == 1 ? leaf : "\(base) (\(i))\(dotExt)"
            let candidateURL = directory.appendingPathComponent(candidateName)
            if tempStaged {
                try verifyTempIdentity()
                let renameErr: Int32 = tempURL.withUnsafeFileSystemRepresentation { src in
                    candidateURL.withUnsafeFileSystemRepresentation { dst in
                        guard let src, let dst else { return EINVAL }
                        return Darwin.renamex_np(src, dst, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
                    }
                }
                if renameErr == 0 {
                    tempStaged = false
                    return candidateURL
                }
                if renameErr == EEXIST { continue }
                if renameErr == ENOTSUP || renameErr == EINVAL || renameErr == EXDEV {
                    try verifyTempIdentity()
                    let linkErr: Int32 = tempURL.withUnsafeFileSystemRepresentation { src in
                        candidateURL.withUnsafeFileSystemRepresentation { dst in
                            guard let src, let dst else { return EINVAL }
                            return Darwin.link(src, dst) == 0 ? 0 : errno
                        }
                    }
                    if linkErr == 0 {
                        return candidateURL
                    }
                    if linkErr == EEXIST { continue }
                    if linkErr != ENOTSUP && linkErr != EPERM && linkErr != EINVAL && linkErr != EXDEV {
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(linkErr), userInfo: [
                            NSLocalizedDescriptionKey: String(cString: strerror(linkErr)),
                        ])
                    }
                } else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(renameErr), userInfo: [
                        NSLocalizedDescriptionKey: String(cString: strerror(renameErr)),
                    ])
                }
            }
            do {
                _ = try writeAllAndClose(data, to: candidateURL)
                return candidateURL
            } catch let err as NSError where err.domain == NSPOSIXErrorDomain && err.code == Int(EEXIST) {
                continue
            }
        }
        throw WBError.limitExceeded("同名副本数量过多，请整理输出目录。")
    }

    // MARK: - Save Copy (⇧⌘S), Save Project (⌘S), & Export Sheet (⌘E / ⇧⌘E)

    func saveCopy() {
        guard canWork, !isBusy, let frame = activeFrame else { return }
        let (suggestedName, isTIFF) = WBExporter.suggestedSaveCopyName(for: frame)

        // If the user explicitly authorized a Copy Output Folder bookmark, save directly & exclusively there.
        if let authorizedDir = resolveCopyFolderURL() {
            isBusy = true
            busyLabel = "正在生成并校验显示副本…"
            Task.detached(priority: .userInitiated) {
                do {
                    let data = try WBExporter.encodeSaveCopy(frame: frame)
                    let allowed = await MainActor.run { self.canWork }
                    guard allowed else {
                        await MainActor.run {
                            self.isBusy = false
                            self.busyLabel = ""
                            self.errorMessage = "试用已到期或授权已失效，未写入文件；当前工作区已保留。"
                        }
                        return
                    }
                    let scoped = authorizedDir.startAccessingSecurityScopedResource()
                    defer { if scoped { authorizedDir.stopAccessingSecurityScopedResource() } }
                    guard scoped else {
                        throw WBError.invalidData("已授权目录权限已失效，请在「设置」中重新选择输出目录。")
                    }
                    let writtenURL = try Self.writeExclusively(data: data, preferredName: suggestedName, in: authorizedDir)
                    await MainActor.run {
                        self.isBusy = false
                        self.busyLabel = ""
                        self.showBanner("已保存副本：\(writtenURL.lastPathComponent)")
                    }
                } catch {
                    await MainActor.run {
                        self.isBusy = false
                        self.busyLabel = ""
                        self.errorMessage = "保存副本失败：\(error.localizedDescription)"
                    }
                }
            }
            return
        }

        // Sandbox-compliant NSSavePanel pre-filled with unique non-clobbering name and source parent suggestion.
        let panel = NSSavePanel()
        panel.title = "保存显示副本"
        panel.nameFieldStringValue = suggestedName
        panel.allowedContentTypes = [isTIFF ? .tiff : .png]
        if let srcDir = frame.sourceURL?.deletingLastPathComponent() {
            panel.directoryURL = srcDir
        }
        guard panel.runModal() == .OK, let destURL = panel.url else { return }

        if isProtectedDestination(destURL) {
            errorMessage = "禁止覆盖已打开的原始文件或旧版项目，请选择新的文件名保存副本。"
            return
        }

        isBusy = true
        busyLabel = "正在生成并校验显示副本…"
        Task.detached(priority: .userInitiated) {
            do {
                let data = try WBExporter.encodeSaveCopy(frame: frame)
                let allowed = await MainActor.run { self.canWork }
                guard allowed else {
                    await MainActor.run {
                        self.isBusy = false
                        self.busyLabel = ""
                        self.errorMessage = "试用已到期或授权已失效，未写入文件；当前工作区已保留。"
                    }
                    return
                }
                let scoped = destURL.startAccessingSecurityScopedResource()
                defer { if scoped { destURL.stopAccessingSecurityScopedResource() } }
                try data.write(to: destURL, options: .atomic)
                await MainActor.run {
                    self.isBusy = false
                    self.busyLabel = ""
                    self.showBanner("已保存副本：\(destURL.lastPathComponent)")
                }
            } catch {
                await MainActor.run {
                    self.isBusy = false
                    self.busyLabel = ""
                    self.errorMessage = "保存副本失败：\(error.localizedDescription)"
                }
            }
        }
    }

    func saveProject(forceSaveAs: Bool = false) {
        guard canWork, !isBusy, !frames.isEmpty else { return }
        let targetURL: URL
        if !forceSaveAs, !mustSaveAsNewProject, let existing = currentProjectURL {
            targetURL = existing
        } else {
            let panel = NSSavePanel()
            panel.title = mustSaveAsNewProject ? "另存为新 OpenWB 项目" : "保存 OpenWB 项目"
            let base = frames.count == 1 ? WBFileLoader.stem(frames[0].name) : "OpenWB 项目"
            panel.nameFieldStringValue = "\(base).openwb"
            if let projType = UTType(filenameExtension: "openwb") {
                panel.allowedContentTypes = [projType]
            }
            guard panel.runModal() == .OK, let chosen = panel.url else { return }
            if chosen != currentProjectURL && isProtectedDestination(chosen) {
                errorMessage = "禁止覆盖已导入的原件或来源项目，请另选新文件名保存。"
                return
            }
            targetURL = chosen
        }

        // The next slider or drag update must not share the revision being written.
        continuousStateID = nil
        let snapshotFrames = frames
        let savedIDs = Dictionary(uniqueKeysWithValues: snapshotFrames.map { ($0.id, $0.stateID) })
        isBusy = true
        busyLabel = "正在保存项目…"

        Task.detached(priority: .userInitiated) {
            do {
                let data = try WBProjectCodec.pack(frames: snapshotFrames)
                let allowed = await MainActor.run { self.canWork }
                guard allowed else {
                    await MainActor.run {
                        self.isBusy = false
                        self.busyLabel = ""
                        self.errorMessage = "试用已到期或授权已失效，项目未写入；当前工作区已保留。"
                    }
                    return
                }
                let scoped = targetURL.startAccessingSecurityScopedResource()
                defer { if scoped { targetURL.stopAccessingSecurityScopedResource() } }
                try data.write(to: targetURL, options: .atomic)
                let values = try? targetURL.resourceValues(forKeys: [.fileResourceIdentifierKey])
                let savedKeys = Self.sourceKeys(for: targetURL, values: values)
                await MainActor.run {
                    self.isBusy = false
                    self.busyLabel = ""
                    self.currentProjectURL = targetURL
                    self.protectedSources.formUnion(savedKeys)
                    self.savedFrameIDs = snapshotFrames.map(\.id)
                    self.mustSaveAsNewProject = false
                    for i in self.frames.indices {
                        if let sid = savedIDs[self.frames[i].id] {
                            self.frames[i].savedStateID = sid
                        }
                    }
                    self.showBanner("已保存项目：\(targetURL.lastPathComponent)")
                }
            } catch {
                await MainActor.run {
                    self.isBusy = false
                    self.busyLabel = ""
                    self.errorMessage = "保存项目失败：\(error.localizedDescription)"
                }
            }
        }
    }

    func presentExportSheet(isMerge: Bool) {
        guard canWork, let frame = activeFrame else { return }
        var opts = WBExportOptions()
        opts.isMerge = isMerge
        opts.format = .png
        opts.includeMarker = isMerge && (frame.marker?.show ?? false)
        opts.includeLaneBoxes = isMerge && !frame.lanes.isEmpty
        opts.includeLaneLabels = isMerge && !frame.lanes.isEmpty
        opts.bundleIntoSourceZIP = false
        exportOptions = opts
        showingExportSheet = true
    }

    func setExportBundling(_ bundled: Bool) {
        guard let frame = activeFrame, let zip = frame.archive else { return }
        var options = exportOptions
        options.bundleIntoSourceZIP = bundled
        // Only change defaults for layers unavailable on the active frame.
        // Keep explicit choices on layers the user could already configure.
        if frame.marker?.show != true {
            options.includeMarker = options.isMerge && bundled && frames.contains {
                $0.archive?.id == zip.id && $0.marker?.show == true
            }
        }
        if frame.lanes.isEmpty {
            let includeLanes = options.isMerge && bundled && frames.contains {
                $0.archive?.id == zip.id && !$0.lanes.isEmpty
            }
            options.includeLaneBoxes = includeLanes
            options.includeLaneLabels = includeLanes
        }
        exportOptions = options
    }

    func executeExport() {
        guard canWork, !isBusy, let frame = activeFrame else { return }
        let opts = exportOptions
        let zipArchive = opts.bundleIntoSourceZIP ? frame.archive : nil
        let targetFrames: [WBFrame] = zipArchive != nil
            ? frames.filter { $0.archive?.id == zipArchive?.id }
            : [frame]
        if let zipArchive, let message = zipArchive.bundleLimitMessage(results: targetFrames.count) {
            showingExportSheet = false
            errorMessage = message
            return
        }

        let panel = NSSavePanel()
        panel.title = opts.isMerge ? "导出合并图" : "导出图像"
        if let zipArchive {
            panel.nameFieldStringValue = "\(WBFileLoader.stem(zipArchive.name))_OpenWB.zip"
            panel.allowedContentTypes = [.zip]
        } else {
            let previewName: String
            switch opts.format {
            case .rawTIFF16:
                previewName = "\(WBFileLoader.stem(frame.name))_灰度.tif"
            case .derivedSCN:
                previewName = WBExporter.derivedFileName(stemName: frame.name, ext: "scn")
            case .derivedFCZ:
                previewName = WBExporter.derivedFileName(stemName: frame.container?.name ?? frame.name, ext: "fcz")
            case .png, .tiff8, .tiff16:
                let suffix = opts.isMerge ? "_合并" : "_显示"
                previewName = "\(WBFileLoader.stem(frame.name))\(suffix).\(opts.format.fileExtension)"
            }
            panel.nameFieldStringValue = previewName
            if let ut = UTType(filenameExtension: opts.format.fileExtension) {
                panel.allowedContentTypes = [ut]
            }
        }
        if let srcDir = frame.sourceURL?.deletingLastPathComponent() {
            panel.directoryURL = srcDir
        }

        showingExportSheet = false
        guard panel.runModal() == .OK, let destURL = panel.url else { return }

        if isProtectedDestination(destURL) {
            errorMessage = "禁止覆盖已打开的原始文件、源压缩包或旧版项目，请选择新的文件名。"
            return
        }

        isBusy = true
        busyLabel = zipArchive != nil ? "正在批量导出并打包 ZIP…" : "正在导出图像…"

        Task.detached(priority: .userInitiated) {
            do {
                let outputBytes: Data
                if let zipArchive {
                    var additions: [ZipAddition] = []
                    var totalSize = zipArchive.bytes.count
                    var expandedSize = zipArchive.expandedBytes
                    for item in targetFrames {
                        // Re-verify Store authorization before each batch item
                        let stillAllowed = await MainActor.run { self.canWork }
                        guard stillAllowed else {
                            throw WBError.invalidData("试用已到期或授权已失效，已停止批量导出。")
                        }
                        let (name, bytes) = try WBExporter.encodeSingle(frame: item, options: opts)
                        totalSize += bytes.count
                        expandedSize += bytes.count
                        guard bytes.count <= ZipArchive.maxEntryExpandedBytes,
                              expandedSize <= ZipArchive.maxTotalExpandedBytes,
                              totalSize <= 320 * 1024 * 1024 else {
                            throw WBError.limitExceeded("压缩包体积过大，请分别导出。")
                        }
                        additions.append(ZipAddition(name: name, bytes: bytes))
                    }
                    outputBytes = try ZipArchive.bundleResults(sourceZip: zipArchive.bytes, additions: additions, importedSource: zipArchive)
                } else {
                    let (_, bytes) = try WBExporter.encodeSingle(frame: frame, options: opts)
                    outputBytes = bytes
                }

                // Final authorization check right before writing to disk
                let allowed = await MainActor.run { self.canWork }
                guard allowed else {
                    await MainActor.run {
                        self.isBusy = false
                        self.busyLabel = ""
                        self.errorMessage = "试用已到期或授权已失效，未写入文件；当前工作区已保留。"
                    }
                    return
                }

                let scoped = destURL.startAccessingSecurityScopedResource()
                defer { if scoped { destURL.stopAccessingSecurityScopedResource() } }
                try outputBytes.write(to: destURL, options: .atomic)

                await MainActor.run {
                    self.isBusy = false
                    self.busyLabel = ""
                    self.showBanner("已导出：\(destURL.lastPathComponent)")
                }
            } catch {
                await MainActor.run {
                    self.isBusy = false
                    self.busyLabel = ""
                    self.errorMessage = "导出失败：\(error.localizedDescription)"
                }
            }
        }
    }
}
