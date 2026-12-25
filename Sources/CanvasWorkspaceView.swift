import AppKit
import SwiftUI

/// Center stage combining tool bar, rounded blot viewport with scroll-wheel/pinch zoom,
/// Marker & Lane interactive overlays, floating capsule HUD, and status footer.
struct CanvasWorkspaceView: View {
    @ObservedObject var state: AppState
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            topControlBar
            if let frame = state.activeFrame {
                BlotStageView(state: state, frame: frame)
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(.primary.opacity(colorScheme == .dark ? 0.10 : 0.06))
                            .allowsHitTesting(false)
                    )
                    .overlay(alignment: .bottom) {
                        floatingHUD(frame: frame)
                            .padding(.bottom, 14)
                    }
            }
            statusFooter
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
        .background(.background)
    }

    private var topControlBar: some View {
        HStack(spacing: 12) {
            Picker("工具模式", selection: Binding(
                get: { state.activeTool },
                set: { next in
                    if next == .marker && state.activeFrame?.marker == nil {
                        state.presentImportMarkerPanel()
                    } else {
                        state.activeTool = next
                    }
                }
            )) {
                ForEach(WBToolMode.allCases) { tool in
                    Text(tool.rawValue).tag(tool)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.large)
            .frame(width: 248)

            Spacer(minLength: 8)

            Button {
                state.toggleInvert()
            } label: {
                Label("反相", systemImage: "circle.lefthalf.filled")
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .tint(state.activeFrame?.displayInverted == true ? .accentColor : nil)
            .help("反相显示 (⇧⌘I)")

            CompareOriginalButton(isComparing: $state.isComparingOriginal)
        }
        .frame(minHeight: 52)
    }

    private func floatingHUD(frame: WBFrame) -> some View {
        HStack(spacing: 10) {
            Toggle(isOn: $state.showLaneBoxes) {
                Label("泳道框", systemImage: "rectangle.split.3x1")
            }
            .toggleStyle(.button)
            .help("显示或隐藏泳道框")

            Toggle(isOn: $state.showLaneLabels) {
                Label("编号", systemImage: "number")
            }
            .toggleStyle(.button)
            .help("显示或隐藏泳道编号")

            if frame.marker != nil {
                Toggle(isOn: Binding(
                    get: { frame.marker?.show ?? false },
                    set: { show in
                        state.mutateActive(recordHistory: true) { $0.marker?.show = show }
                    }
                )) {
                    Label("Marker", systemImage: "ruler")
                }
                .toggleStyle(.button)
                .help("显示或隐藏 Marker")
            }

            Divider().frame(height: 16)

            Button {
                state.zoomOut()
            } label: {
                Label("缩小", systemImage: "minus.magnifyingglass")
            }
            .help("缩小 (⌘−)")

            Button {
                if state.isFitting {
                    state.setZoom100()
                } else {
                    state.resetViewportToFit()
                }
            } label: {
                Text(state.isFitting ? "适应" : "\(Int((state.zoomScale * 100).rounded()))%")
                    .monospacedDigit()
                    .frame(minWidth: 42)
            }
            .help("在适应窗口 (⌘0) 与 100% (⌘1) 之间切换")

            Button {
                state.zoomIn()
            } label: {
                Label("放大", systemImage: "plus.magnifyingglass")
            }
            .help("放大 (⌘+)")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .workspaceHUD()
    }

    private var statusFooter: some View {
        HStack(spacing: 10) {
            if let frame = state.activeFrame {
                if frame.isDerived {
                    Text("派生副本")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.16), in: Capsule())
                        .foregroundStyle(.orange)
                }
                Text("\(frame.formatLabel) · \(frame.width) × \(frame.height) px · \(frame.bits) 位灰度")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if let banner = state.statusBanner {
                Text(banner)
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1)
            } else {
                Text(state.activeTool.hint)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            if let hover = state.hoverReadout {
                Text("(\(hover.x), \(hover.y)) 灰度 \(hover.raw)")
                    .foregroundStyle(.primary)
                    .fixedSize()
            }
        }
        .font(.footnote.monospacedDigit())
        .padding(.top, 8)
    }
}

/// Press-and-hold compare button that releases cleanly on pointer up or window focus loss.
private struct CompareOriginalButton: View {
    @Binding var isComparing: Bool

    var body: some View {
        Label("按住原图", systemImage: "eye")
            .font(.callout.weight(.medium))
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(
                Capsule().fill(isComparing ? Color.accentColor : Color.secondary.opacity(0.14))
            )
            .foregroundStyle(isComparing ? .white : .primary)
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        if !isComparing { isComparing = true }
                    }
                    .onEnded { _ in
                        isComparing = false
                    }
            )
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
                isComparing = false
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                isComparing = false
            }
            .accessibilityLabel("按住对比原图")
            .accessibilityAddTraits(.isButton)
            .help("按住查看导入时的原始显示效果，松开恢复")
    }
}

// MARK: - Interactive Blot Stage

private struct BlotStageView: View {
    @ObservedObject var state: AppState
    let frame: WBFrame
    @Environment(\.colorScheme) private var colorScheme

    private enum DragKind {
        case pan(startOffset: CGSize)
        case marker(startX: Double, startY: Double, before: WBUndoSnapshot)
        case newLane(startImgX: Double, currentImgX: Double)
        case resizeLaneLeft(laneID: UUID, origX: Double, origEnd: Double, before: WBUndoSnapshot)
        case resizeLaneRight(laneID: UUID, origX: Double, origEnd: Double, before: WBUndoSnapshot)
        case moveLane(laneID: UUID, origX: Double, origEnd: Double, before: WBUndoSnapshot)
    }

    @State private var activeDrag: DragKind? = nil

    var body: some View {
        GeometryReader { geo in
            let viewport = geo.size
            let scale = state.effectiveDisplayScale(frame: frame, viewport: viewport)
            let imgW = CGFloat(frame.width) * scale
            let imgH = CGFloat(frame.height) * scale
            let originX = (viewport.width - imgW) / 2 + state.panOffset.width
            let originY = (viewport.height - imgH) / 2 + state.panOffset.height
            let imageRect = CGRect(x: originX, y: originY, width: imgW, height: imgH)

            ZStack(alignment: .topLeading) {
                // Neutral scientific canvas surface adapting cleanly to Light/Dark appearance
                Color(white: colorScheme == .dark ? 0.11 : 0.94)

                // Blot paper shadow & rendered image
                if let cg = state.activeCGImage {
                    Image(decorative: cg, scale: 1.0)
                        .resizable()
                        .interpolation(scale >= 3.0 ? .none : .high)
                        .frame(width: imgW, height: imgH)
                        .background(Color.white)
                        .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.12), radius: 10, y: 2)
                        .position(x: imageRect.midX, y: imageRect.midY)
                }

                // Marker overlay + Lane overlays (hidden while comparing original)
                if !state.isComparingOriginal {
                    ZStack(alignment: .topLeading) {
                        if let m = frame.marker, m.show, let markerCG = state.activeMarkerCGImage {
                            let mw = CGFloat(m.width) * CGFloat(m.scale) * scale
                            let mh = CGFloat(m.height) * CGFloat(m.scale) * scale
                            let mx = CGFloat(m.x) * scale
                            let my = CGFloat(m.y) * scale
                            Image(decorative: markerCG, scale: 1.0)
                                .resizable()
                                .interpolation(.high)
                                .frame(width: mw, height: mh)
                                .opacity(min(1.0, max(0.0, m.alpha / 100.0)))
                                .offset(x: mx, y: my)
                        }

                        // Lane overlays (capture plain values for Swift 6 Canvas @Sendable safety)
                        let showBoxes = state.showLaneBoxes
                        let showLabels = state.showLaneLabels
                        let selectedLane = state.selectedLaneID
                        let lanes = frame.lanes
                        let pendingNewLane: (Double, Double)? = {
                            if case .newLane(let sx, let cx) = activeDrag { return (min(sx, cx), max(sx, cx)) }
                            return nil
                        }()
                        Canvas { ctx, _ in
                            func drawLane(x: Double, end: Double, index: Int?, selected: Bool) {
                                let lx = CGFloat(x) * scale
                                let lw = CGFloat(end - x) * scale
                                let boxRect = CGRect(x: lx, y: 1, width: lw, height: max(1, imgH - 2))
                                if showBoxes || index == nil {
                                    let fill = Color.accentColor.opacity(selected ? 0.14 : 0.04)
                                    ctx.fill(Path(boxRect), with: .color(fill))
                                    let stroke = selected ? Color.accentColor : Color.accentColor.opacity(0.65)
                                    ctx.stroke(Path(boxRect), with: .color(stroke), lineWidth: selected ? 2.0 : 1.2)
                                }
                                if showLabels, let index {
                                    let midX = lx + lw / 2
                                    let pill = CGRect(x: midX - 11, y: 5, width: 22, height: 18)
                                    let badgePath = Path(roundedRect: pill, cornerRadius: 5)
                                    ctx.fill(badgePath, with: .color(selected ? Color.accentColor : Color(white: 0.2)))
                                    let label = Text("\(index + 1)")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(.white)
                                    ctx.draw(label, at: CGPoint(x: pill.midX, y: pill.midY), anchor: .center)
                                }
                            }

                            for (i, lane) in lanes.enumerated() {
                                drawLane(x: lane.x, end: lane.end, index: i, selected: selectedLane == lane.id)
                            }
                            if let (lx0, lx1) = pendingNewLane {
                                drawLane(x: lx0, end: lx1, index: nil, selected: true)
                            }
                        }
                        .frame(width: imgW, height: imgH)
                        .allowsHitTesting(false)
                    }
                    .frame(width: imgW, height: imgH, alignment: .topLeading)
                    .clipped()
                    .offset(x: originX, y: originY)
                    .allowsHitTesting(false)
                }

                // Native scroll-wheel & pinch-to-zoom event layer
                StageInputCapture(
                    onScrollZoom: { deltaY, point in
                        let clamped = min(120, max(-120, deltaY))
                        let factor = CGFloat(exp(-clamped * 0.003))
                        state.zoomAround(factor: factor, anchor: point, viewportSize: viewport)
                    },
                    onMagnify: { magnification, point in
                        let factor = max(0.5, min(2.0, 1.0 + magnification))
                        state.zoomAround(factor: factor, anchor: point, viewportSize: viewport)
                    }
                )
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let pt):
                    let ix = Int(floor((pt.x - originX) / max(0.0001, scale)))
                    let iy = Int(floor((pt.y - originY) / max(0.0001, scale)))
                    if ix >= 0, ix < frame.width, iy >= 0, iy < frame.height {
                        state.hoverReadout = (ix, iy, frame.rawPixels[iy * frame.width + ix])
                    } else {
                        state.hoverReadout = nil
                    }
                case .ended:
                    state.hoverReadout = nil
                }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .local)
                    .onChanged { value in
                        guard !state.isComparingOriginal else { return }
                        if activeDrag == nil {
                            startDrag(at: value.startLocation, imageRect: imageRect, scale: scale)
                        }
                        continueDrag(value: value, imageRect: imageRect, scale: scale)
                    }
                    .onEnded { value in
                        finishDrag(value: value, imageRect: imageRect, scale: scale)
                    }
            )
            .focusable()
            .focusEffectDisabled()
            .onKeyPress(phases: .down) { press in
                guard state.activeTool == .marker, frame.marker != nil else { return .ignored }
                let step: Double = press.modifiers.contains(.shift) ? 10.0 : 1.0
                switch press.key {
                case .leftArrow: state.nudgeMarker(dx: -step, dy: 0); return .handled
                case .rightArrow: state.nudgeMarker(dx: step, dy: 0); return .handled
                case .upArrow: state.nudgeMarker(dx: 0, dy: -step); return .handled
                case .downArrow: state.nudgeMarker(dx: 0, dy: step); return .handled
                default: return .ignored
                }
            }
        }
    }

    private func startDrag(at pt: CGPoint, imageRect: CGRect, scale: CGFloat) {
        let imgX = Double((pt.x - imageRect.minX) / max(0.0001, scale))
        switch state.activeTool {
        case .browse:
            if state.isFitting {
                state.zoomScale = scale
                state.isFitting = false
            }
            activeDrag = .pan(startOffset: state.panOffset)
        case .marker:
            guard let m = frame.marker else {
                if state.isFitting {
                    state.zoomScale = scale
                    state.isFitting = false
                }
                activeDrag = .pan(startOffset: state.panOffset)
                return
            }
            activeDrag = .marker(startX: m.x, startY: m.y, before: frame.snapshot())
        case .lane:
            guard imgX >= 0 && imgX <= Double(frame.width) else { return }
            let tol = Double(6.0 / max(0.0001, scale))
            for lane in frame.lanes {
                if abs(lane.x - imgX) <= tol {
                    state.selectedLaneID = lane.id
                    activeDrag = .resizeLaneLeft(laneID: lane.id, origX: lane.x, origEnd: lane.end, before: frame.snapshot())
                    return
                }
                if abs(lane.end - imgX) <= tol {
                    state.selectedLaneID = lane.id
                    activeDrag = .resizeLaneRight(laneID: lane.id, origX: lane.x, origEnd: lane.end, before: frame.snapshot())
                    return
                }
            }
            if let hit = frame.lanes.first(where: { imgX >= $0.x && imgX <= $0.end }) {
                state.selectedLaneID = hit.id
                activeDrag = .moveLane(laneID: hit.id, origX: hit.x, origEnd: hit.end, before: frame.snapshot())
                return
            }
            state.selectedLaneID = nil
            activeDrag = .newLane(startImgX: imgX, currentImgX: imgX)
        }
    }

    private func continueDrag(value: DragGesture.Value, imageRect: CGRect, scale: CGFloat) {
        guard let drag = activeDrag else { return }
        let dxImg = Double(value.translation.width / max(0.0001, scale))
        let dyImg = Double(value.translation.height / max(0.0001, scale))

        switch drag {
        case .pan(let startOffset):
            state.isFitting = false
            state.panOffset = CGSize(
                width: startOffset.width + value.translation.width,
                height: startOffset.height + value.translation.height
            )
        case .marker(let sx, let sy, _):
            state.mutateActive(recordHistory: false) { f in
                guard var m = f.marker else { return }
                m.x = min(1e7, max(-1e7, sx + dxImg))
                m.y = min(1e7, max(-1e7, sy + dyImg))
                m.show = true
                f.marker = m
            }
        case .newLane(let startX, _):
            let curX = Double((value.location.x - imageRect.minX) / max(0.0001, scale))
            let clamped = min(Double(frame.width), max(0, curX))
            activeDrag = .newLane(startImgX: startX, currentImgX: clamped)
        case .resizeLaneLeft(let laneID, let origX, let origEnd, _):
            state.mutateActive(recordHistory: false) { f in
                if let idx = f.lanes.firstIndex(where: { $0.id == laneID }) {
                    f.lanes[idx].x = min(origEnd - 2, max(0, (origX + dxImg).rounded()))
                }
            }
        case .resizeLaneRight(let laneID, let origX, let origEnd, _):
            state.mutateActive(recordHistory: false) { f in
                if let idx = f.lanes.firstIndex(where: { $0.id == laneID }) {
                    f.lanes[idx].end = min(Double(f.width), max(origX + 2, (origEnd + dxImg).rounded()))
                }
            }
        case .moveLane(let laneID, let origX, let origEnd, _):
            let width = origEnd - origX
            state.mutateActive(recordHistory: false) { f in
                if let idx = f.lanes.firstIndex(where: { $0.id == laneID }) {
                    let nx = min(Double(f.width) - width, max(0, (origX + dxImg).rounded()))
                    f.lanes[idx].x = nx
                    f.lanes[idx].end = nx + width
                }
            }
        }
    }

    private func finishDrag(value: DragGesture.Value, imageRect: CGRect, scale: CGFloat) {
        guard let drag = activeDrag else { return }
        activeDrag = nil
        switch drag {
        case .pan:
            break
        case .marker(let sx, let sy, let before):
            if let m = state.activeFrame?.marker, (m.x != sx || m.y != sy) {
                commitPreDragSnapshot(before)
            }
        case .newLane(let startX, let curX):
            state.addLane(x0: startX, x1: curX)
        case .resizeLaneLeft(let laneID, let origX, let origEnd, let before),
             .resizeLaneRight(let laneID, let origX, let origEnd, let before),
             .moveLane(let laneID, let origX, let origEnd, let before):
            if let l = state.activeFrame?.lanes.first(where: { $0.id == laneID }),
               (l.x != origX || l.end != origEnd) {
                commitPreDragSnapshot(before)
                state.sortLanesKeepingSelection()
            }
        }
    }

    private func commitPreDragSnapshot(_ before: WBUndoSnapshot) {
        state.commitPreDragSnapshot(before)
    }
}

/// Captures macOS scroll-wheel zoom and trackpad pinch gestures cleanly via a window-scoped local monitor.
private struct StageInputCapture: NSViewRepresentable {
    let onScrollZoom: (Double, CGPoint) -> Void
    let onMagnify: (CGFloat, CGPoint) -> Void

    func makeNSView(context: Context) -> CaptureNSView {
        let v = CaptureNSView()
        v.onScrollZoom = onScrollZoom
        v.onMagnify = onMagnify
        return v
    }

    func updateNSView(_ nsView: CaptureNSView, context: Context) {
        nsView.onScrollZoom = onScrollZoom
        nsView.onMagnify = onMagnify
    }

    static func dismantleNSView(_ nsView: CaptureNSView, coordinator: ()) {
        nsView.removeMonitor()
    }

    final class CaptureNSView: NSView {
        var onScrollZoom: ((Double, CGPoint) -> Void)?
        var onMagnify: ((CGFloat, CGPoint) -> Void)?
        private nonisolated(unsafe) var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil // Let SwiftUI DragGesture and hover handle pointer events seamlessly
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { [weak self] event in
                guard let self, let win = self.window, event.window === win else { return event }
                let local = self.convert(event.locationInWindow, from: nil)
                guard self.bounds.contains(local) else { return event }
                let pt = CGPoint(x: local.x, y: self.bounds.height - local.y)
                if event.type == .scrollWheel {
                    let dy = event.hasPreciseScrollingDeltas ? Double(event.scrollingDeltaY) : Double(event.deltaY) * 18.0
                    if abs(dy) > 0.01 {
                        self.onScrollZoom?(-dy, pt)
                        return nil
                    }
                } else if event.type == .magnify {
                    self.onMagnify?(event.magnification, pt)
                    return nil
                }
                return event
            }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil { removeMonitor() }
            super.viewWillMove(toWindow: newWindow)
        }

        func removeMonitor() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        deinit {
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
        }
    }
}
