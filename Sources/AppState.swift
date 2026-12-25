import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

enum WBToolMode: String, CaseIterable, Identifiable {
    case browse = "浏览"
    case lane = "泳道"
    case marker = "Marker"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .browse: return "hand.draw"
        case .lane: return "rectangle.split.3x1"
        case .marker: return "ruler"
        }
    }

    var hint: String {
        switch self {
        case .browse: return "拖动平移 · 滚轮或双指缩放"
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
                selectedLaneID = nil
                isComparingOriginal = false
                hoverReadout = nil
                activeCGImage = nil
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
                scheduleRender(debounceMs: 0)
            }
        }
    }

    // Viewport
    @Published var zoomScale: CGFloat = 1.0
    @Published var panOffset: CGSize = .zero
    @Published var isFitting: Bool = true
    @Published var hoverReadout: (x: Int, y: Int, raw: UInt16)? = nil

    // Rendered images
    @Published var activeCGImage: CGImage? = nil
    @Published var activeMarkerCGImage: CGImage? = nil
    @Published var thumbnails: [UUID: CGImage] = [:]

    // Activity & sheets
    @Published var isBusy: Bool = false {
        didSet {
            if !isBusy && !pendingOpenURLs.isEmpty {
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
    private var protectedSourcePaths: Set<String> = []
    private var protectedFileResourceIDs: Set<Data> = []

    // Optional user-authorized Copy Folder (App Sandbox security-scoped bookmark)
    @Published var copyFolderPathDisplay: String? = nil
    private static let copyBookmarkKey = "OpenWB.CopyOutputFolderBookmark"

    private var nextStateID = 1
    private var renderTask: Task<Void, Never>?
    private var markerRenderTask: Task<Void, Never>?
    private var renderGeneration = 0
    private var markerGeneration = 0
    private var pendingOpenURLs: [URL] = []
    private var sliderUndoActive = false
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
        frames.contains(where: \.isDirty)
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
        isFitting = false
        zoomScale = min(24.0, zoomScale * 1.25)
    }

    func zoomOut() {
        isFitting = false
        zoomScale = max(0.05, zoomScale * 0.8)
    }

    func zoomAround(factor: CGFloat, anchor: CGPoint, viewportSize: CGSize) {
        guard let frame = activeFrame else { return }
        let oldScale = effectiveDisplayScale(frame: frame, viewport: viewportSize)
        let newZoom: CGFloat
        if isFitting {
            // Convert current fitted display into explicit zoom scale first
            let fitRatio = fitScale(frame: frame, viewport: viewportSize)
            newZoom = min(24.0, max(0.05, fitRatio * factor))
        } else {
            newZoom = min(24.0, max(0.05, zoomScale * factor))
        }
        let ratio = newZoom / max(0.0001, oldScale)
        let cx = viewportSize.width / 2
        let cy = viewportSize.height / 2
        panOffset = CGSize(
            width: (anchor.x - cx) * (1 - ratio) + panOffset.width * ratio,
            height: (anchor.y - cy) * (1 - ratio) + panOffset.height * ratio
        )
        zoomScale = newZoom
        isFitting = false
    }

    func fitScale(frame: WBFrame, viewport: CGSize) -> CGFloat {
        let usableW = max(1, viewport.width - 40)
        let usableH = max(1, viewport.height - 40)
        return max(0.01, min(usableW / CGFloat(frame.width), usableH / CGFloat(frame.height), 8.0))
    }

    func effectiveDisplayScale(frame: WBFrame, viewport: CGSize) -> CGFloat {
        isFitting ? fitScale(frame: frame, viewport: viewport) : zoomScale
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

    func beginSliderEdit() {
        guard canWork, !sliderUndoActive, let idx = activeIndex else { return }
        sliderUndoActive = true
        recordUndo(at: idx)
    }

    func endSliderEdit() {
        sliderUndoActive = false
    }

    func commitPreDragSnapshot(_ before: WBUndoSnapshot) {
        guard canWork, let idx = activeIndex else { return }
        recordUndo(at: idx, before: before)
    }

    func mutateActive(recordHistory: Bool = true, rerender: Bool = false, _ body: (inout WBFrame) -> Void) {
        guard canWork, let idx = activeIndex else { return }
        if recordHistory && !sliderUndoActive {
            recordUndo(at: idx)
        }
        body(&frames[idx])
        if rerender {
            scheduleRender(debounceMs: 12)
        }
    }

    func undo() {
        guard canWork, let idx = activeIndex, let prev = frames[idx].past.popLast() else { return }
        sliderUndoActive = false
        frames[idx].future.append(frames[idx].snapshot())
        frames[idx].restore(prev)
        selectedLaneID = nil
        if frames[idx].marker == nil && activeTool == .marker {
            activeTool = .browse
        }
        scheduleRender(debounceMs: 0)
        scheduleMarkerRender()
    }

    func redo() {
        guard canWork, let idx = activeIndex, let next = frames[idx].future.popLast() else { return }
        sliderUndoActive = false
        frames[idx].past.append(frames[idx].snapshot())
        frames[idx].restore(next)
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
                f.midtone != initD.midtone || f.useCalibration != initD.useCalibration else { return }
        recordUndo(at: idx)
        frames[idx].lo = initD.lo
        frames[idx].hi = initD.hi
        frames[idx].displayInverted = initD.inv
        frames[idx].midtone = initD.midtone
        frames[idx].useCalibration = initD.useCalibration
        scheduleRender(debounceMs: 0)
        refreshThumbnail(for: frames[idx])
        showBanner("已恢复导入时的默认显示参数")
    }

    func toggleInvert() {
        guard canWork else { return }
        mutateActive(recordHistory: true, rerender: true) { f in
            f.displayInverted.toggle()
        }
        if let f = activeFrame { refreshThumbnail(for: f) }
    }

    // MARK: - Marker Controls

    func presentImportMarkerPanel() {
        guard canWork, activeFrame != nil else { return }
        let panel = NSOpenPanel()
        panel.title = "选择 Marker 图像"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = Self.supportedImageContentTypes
        if panel.runModal() == .OK, let url = panel.url {
            importMarker(from: url)
        }
    }

    func importMarker(from url: URL) {
        guard canWork, let targetID = activeFrame?.id, let targetFrame = activeFrame else { return }
        isBusy = true
        busyLabel = "正在读取 Marker \(url.lastPathComponent)…"
        let tw = targetFrame.width
        let th = targetFrame.height
        let budget = max(16 * 1024 * 1024, WBFileLoader.maxSharedDecodedBytes - frames.reduce(0) { $0 + $1.pixelBytes })

        Task.detached(priority: .userInitiated) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
                   size > WBFileLoader.maxSingleFileBytes {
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
                await MainActor.run {
                    self.isBusy = false
                    self.busyLabel = ""
                    guard self.canWork, let idx = self.frames.firstIndex(where: { $0.id == targetID }) else { return }
                    self.recordUndo(at: idx)
                    self.frames[idx].marker = marker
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
        mutateActive(recordHistory: true) { f in
            guard var m = f.marker else { return }
            let scale = Double(f.height) / Double(max(1, m.height))
            m.scale = scale
            m.x = (Double(f.width) - Double(m.width) * scale) / 2.0
            m.y = 0
            m.alpha = 60
            m.show = true
            f.marker = m
        }
    }

    func removeMarker() {
        mutateActive(recordHistory: true) { f in
            f.marker = nil
        }
        activeMarkerCGImage = nil
        if activeTool == .marker { activeTool = .browse }
    }

    func nudgeMarker(dx: Double, dy: Double) {
        guard activeFrame?.marker != nil else { return }
        mutateActive(recordHistory: true) { f in
            guard var m = f.marker else { return }
            m.x = min(1e7, max(-1e7, m.x + dx))
            m.y = min(1e7, max(-1e7, m.y + dy))
            m.show = true
            f.marker = m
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
        let lo = min(Double(f.width), max(0, min(x0, x1).rounded()))
        let hi = min(Double(f.width), max(0, max(x0, x1).rounded()))
        guard hi - lo >= 2 else { return }
        recordUndo(at: idx)
        let lane = WBLane(x: lo, end: hi)
        frames[idx].lanes.append(lane)
        frames[idx].lanes.sort { $0.x < $1.x }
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
        if selectedLaneID == id { selectedLaneID = nil }
    }

    func clearLanes() {
        guard canWork, let idx = activeIndex, !frames[idx].lanes.isEmpty else { return }
        recordUndo(at: idx)
        frames[idx].lanes.removeAll()
        selectedLaneID = nil
    }

    // MARK: - Opening Files & Projects

    static var supportedImageContentTypes: [UTType] {
        var types: [UTType] = [.tiff, .png, .jpeg, .bmp, .webP, .zip]
        for ext in ["fcz", "scn", "mscn", "1sc", "clx", "openwb", "magicwb"] {
            if let t = UTType(filenameExtension: ext) { types.append(t) }
        }
        return types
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
        panel.title = "打开 Open WB 项目 (.openwb / .magicwb)"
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

        // Account for raw pixels + unique embedded containers + undo markers in memory budget
        var uniqueContainers = Set<UUID>()
        var currentBytes = frames.reduce(0) { $0 + $1.pixelBytes }
        for f in frames {
            if let c = f.container, uniqueContainers.insert(c.id).inserted {
                currentBytes += c.bytes.count
            }
            for snap in f.past {
                if let m = snap.marker { currentBytes += m.rawPixels.count * 2 }
            }
        }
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
            var projectCountOpened = 0
            var hasCLX = false
            var newProtectedPaths: [String] = []
            var newProtectedIDs: [Data] = []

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
                    let used = res.frames.reduce(0) { $0 + $1.pixelBytes }
                    remainingBudget = max(0, remainingBudget - used)
                    loadedFrames.append(contentsOf: res.frames)
                    allWarnings.append(contentsOf: res.warnings)
                    if res.mustSaveAsNewProject || ext == "magicwb" { mustSaveNew = true }
                    if res.isExperimentalCLX { hasCLX = true }

                    // Protect every non-project source file, every ZIP, and every legacy project from overwrite
                    let stdPath = url.resolvingSymlinksInPath().standardizedFileURL.path
                    let ridData: Data? = (rv?.fileResourceIdentifier).flatMap {
                        try? NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: true)
                    }
                    if !isProject || res.mustSaveAsNewProject || ext == "magicwb" {
                        newProtectedPaths.append(stdPath)
                        if let ridData { newProtectedIDs.append(ridData) }
                    }
                    if isProject {
                        projectCountOpened += 1
                        if !res.mustSaveAsNewProject && ext == "openwb" {
                            openedProjectURL = url
                        }
                    }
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

                for p in newProtectedPaths { self.protectedSourcePaths.insert(p) }
                for id in newProtectedIDs { self.protectedFileResourceIDs.insert(id) }

                if !loadedFrames.isEmpty {
                    self.frames.append(contentsOf: loadedFrames)
                    for (id, cg) in thumbs { self.thumbnails[id] = cg }
                    // Mixing two projects or loading legacy edits forces Save As so neither project is clobbered
                    if mustSaveNew || projectCountOpened > 1 || (projectCountOpened > 0 && (hadExistingFrames || self.currentProjectURL != nil)) {
                        self.mustSaveAsNewProject = true
                        self.currentProjectURL = nil
                    } else if let openedProjectURL, self.currentProjectURL == nil {
                        self.currentProjectURL = openedProjectURL
                    }
                    self.activeFrameID = loadedFrames[0].id
                    self.scheduleRender(debounceMs: 0)
                    self.scheduleMarkerRender()

                    if !allWarnings.isEmpty {
                        self.errorMessage = allWarnings.joined(separator: "\n")
                    } else if loadedFrames.contains(where: \.isDerived) {
                        self.showBanner("已打开派生副本，图像包含转换或处理记录。")
                    } else if hasCLX {
                        self.showBanner("CLX 为试验性读取，请与仪器软件核对尺寸和灰度。")
                    } else if loadedFrames.count > 1 {
                        self.showBanner("已导入 \(loadedFrames.count) 个图像通道")
                    }
                }

                if !errors.isEmpty {
                    let prefix = loadedFrames.isEmpty ? "" : "部分文件未能打开：\n"
                    self.errorMessage = prefix + errors.prefix(5).joined(separator: "\n")
                }
            }
        }
    }

    private func isProtectedDestination(_ url: URL) -> Bool {
        let stdPath = url.resolvingSymlinksInPath().standardizedFileURL.path
        if protectedSourcePaths.contains(stdPath) { return true }
        if let rv = try? url.resourceValues(forKeys: [.fileResourceIdentifierKey]),
           let rid = rv.fileResourceIdentifier,
           let data = try? NSKeyedArchiver.archivedData(withRootObject: rid, requiringSecureCoding: true),
           protectedFileResourceIDs.contains(data) {
            return true
        }
        return false
    }

    /// Prompts user before discarding unsaved edits. Returns `true` if caller may proceed.
    func confirmDiscardIfNeeded(for targets: [WBFrame], actionLabel: String) -> Bool {
        guard targets.contains(where: \.isDirty) else { return true }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "当前有尚未保存的更改"
        alert.informativeText = "\(actionLabel)将放弃未保存的色阶、Marker 或泳道标注。"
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
        activeFrameID = nil
        activeCGImage = nil
        activeMarkerCGImage = nil
        selectedLaneID = nil
        isComparingOriginal = false
        hoverReadout = nil
        currentProjectURL = nil
        mustSaveAsNewProject = false
        protectedSourcePaths.removeAll()
        protectedFileResourceIDs.removeAll()
        activeTool = .browse
        resetViewportToFit()
    }

    // MARK: - Off-Main Rendering

    func scheduleRender(debounceMs: Int) {
        renderTask?.cancel()
        guard let frame = activeFrame else {
            activeCGImage = nil
            return
        }
        renderGeneration += 1
        let gen = renderGeneration
        let targetID = frame.id
        let comparing = isComparingOriginal
        let snapshotFrame = frame
        renderTask = Task.detached(priority: .userInitiated) {
            if debounceMs > 0 {
                try? await Task.sleep(for: .milliseconds(debounceMs))
            }
            if Task.isCancelled { return }
            let cg = WBDisplayEngine.renderFrame(snapshotFrame, original: comparing)
            await MainActor.run {
                guard gen == self.renderGeneration, self.activeFrame?.id == targetID else { return }
                self.activeCGImage = cg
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

    /// Exclusively creates a new file in `directory` with auto-numbering (`name (2).ext`), never overwriting.
    private nonisolated static func writeExclusively(data: Data, preferredName: String, in directory: URL) throws -> URL {
        let leaf = WBFileLoader.cleanLeaf(preferredName)
        let ext = (leaf as NSString).pathExtension
        let base = ext.isEmpty ? leaf : String(leaf.dropLast(ext.count + 1))
        let dotExt = ext.isEmpty ? "" : ".\(ext)"

        for i in 1...9999 {
            let candidateName = i == 1 ? leaf : "\(base) (\(i))\(dotExt)"
            let candidateURL = directory.appendingPathComponent(candidateName)
            let fd = open(candidateURL.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
            if fd >= 0 {
                defer { close(fd) }
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                do {
                    try handle.write(contentsOf: data)
                    return candidateURL
                } catch {
                    try? FileManager.default.removeItem(at: candidateURL)
                    throw error
                }
            } else if errno == EEXIST {
                continue
            } else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                    NSLocalizedDescriptionKey: String(cString: strerror(errno)),
                ])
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
            panel.title = mustSaveAsNewProject ? "另存为新 Open WB 项目" : "保存 Open WB 项目"
            let base = frames.count == 1 ? WBFileLoader.stem(frames[0].name) : "Open WB 项目"
            panel.nameFieldStringValue = "\(base).openwb"
            if let projType = UTType(filenameExtension: "openwb") {
                panel.allowedContentTypes = [projType]
            }
            guard panel.runModal() == .OK, let chosen = panel.url else { return }
            if isProtectedDestination(chosen) {
                errorMessage = "禁止覆盖原始文件或包含旧版笔刷/绘图的项目，请另选新文件名保存。"
                return
            }
            targetURL = chosen
        }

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
                await MainActor.run {
                    self.isBusy = false
                    self.busyLabel = ""
                    self.currentProjectURL = targetURL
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

    func executeExport() {
        guard canWork, !isBusy, let frame = activeFrame else { return }
        let opts = exportOptions
        let zipArchive = opts.bundleIntoSourceZIP ? frame.archive : nil
        let targetFrames: [WBFrame] = zipArchive != nil
            ? frames.filter { $0.archive?.id == zipArchive?.id }
            : [frame]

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
                    for item in targetFrames {
                        // Re-verify Store authorization before each batch item
                        let stillAllowed = await MainActor.run { self.canWork }
                        guard stillAllowed else {
                            throw WBError.invalidData("试用已到期或授权已失效，已停止批量导出。")
                        }
                        let (name, bytes) = try WBExporter.encodeSingle(frame: item, options: opts)
                        totalSize += bytes.count
                        guard totalSize <= 320 * 1024 * 1024 else {
                            throw WBError.limitExceeded("压缩包体积过大，请分别导出。")
                        }
                        additions.append(ZipAddition(name: name, bytes: bytes))
                    }
                    outputBytes = try ZipArchive.bundleResults(sourceZip: zipArchive.bytes, additions: additions)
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
