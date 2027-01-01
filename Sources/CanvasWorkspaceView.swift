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
                    .id(frame.id)
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(.primary.opacity(colorScheme == .dark ? 0.10 : 0.06))
                            .allowsHitTesting(false)
                    )
                    .overlay(alignment: .top) {
                        if !state.isComparingOriginal && (state.activeTool == .rotate || state.isAdjustingRotation) {
                            rotationHUD(frame: frame)
                                .padding(.top, 14)
                        }
                    }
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
        ViewThatFits(in: .horizontal) {
            topControlBarRow(compactActions: false)
            topControlBarRow(compactActions: true)
        }
        .frame(maxWidth: .infinity, minHeight: 52)
    }

    @ViewBuilder
    private func topControlBarRow(compactActions: Bool) -> some View {
        HStack(spacing: 8) {
            Picker(L10n.tr("工具模式"), selection: Binding(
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
                    Text(tool.localizedTitle).tag(tool)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.large)
            .fixedSize()

            Spacer(minLength: 4)

            HStack(spacing: 4) {
                Button {
                    state.rotateLeft90()
                } label: {
                    Label(L10n.tr("左转 90°"), systemImage: "rotate.left")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .help(L10n.tr("向左旋转 90° (⌘L)"))

                Button {
                    state.rotateRight90()
                } label: {
                    Label(L10n.tr("右转 90°"), systemImage: "rotate.right")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .help(L10n.tr("向右旋转 90° (⌘R)"))
            }

            Button {
                state.toggleInvert()
            } label: {
                if compactActions {
                    Label(L10n.tr("反相"), systemImage: "circle.lefthalf.filled")
                        .labelStyle(.iconOnly)
                } else {
                    Label(L10n.tr("反相"), systemImage: "circle.lefthalf.filled")
                }
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .tint(state.activeFrame?.displayInverted == true ? .accentColor : nil)
            .fixedSize()
            .help(L10n.tr("反相显示 (⇧⌘I)"))

            CompareOriginalButton(isComparing: $state.isComparingOriginal, compact: compactActions)
                .fixedSize()
        }
    }

    private func rotationHUD(frame: WBFrame) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "crop.rotate")
                .foregroundStyle(Color.accentColor)
            Text(frame.formattedTotalRotation)
                .font(.callout.weight(.semibold).monospacedDigit())
                .frame(minWidth: 48, alignment: .center)
            if frame.isRotated && !state.isAdjustingRotation {
                Divider().frame(height: 14)
                Button(L10n.tr("归零")) {
                    state.resetRotation()
                }
                .buttonStyle(.borderless)
                .font(.callout)
                .foregroundStyle(Color.accentColor)
            }
            if state.activeTool == .rotate && !state.isAdjustingRotation {
                Divider().frame(height: 14)
                Text(L10n.tr("拖动任意位置自由旋转 · ⇧ 15° 吸附"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .workspaceHUD()
    }

    private func floatingHUD(frame: WBFrame) -> some View {
        HStack(spacing: 10) {
            Toggle(isOn: $state.showLaneBoxes) {
                Label(L10n.tr("泳道框"), systemImage: "rectangle.split.3x1")
            }
            .toggleStyle(.button)
            .help(L10n.tr("显示或隐藏泳道框"))

            Toggle(isOn: $state.showLaneLabels) {
                Label(L10n.tr("编号"), systemImage: "number")
            }
            .toggleStyle(.button)
            .help(L10n.tr("显示或隐藏泳道编号"))

            if frame.marker != nil {
                Toggle(isOn: Binding(
                    get: { frame.marker?.show ?? false },
                    set: { show in
                        state.mutateActive { $0.marker?.show = show }
                    }
                )) {
                    Label(L10n.tr("Marker"), systemImage: "ruler")
                }
                .toggleStyle(.button)
                .help(L10n.tr("显示或隐藏 Marker"))
            }

            Divider().frame(height: 16)

            Button {
                state.zoomOut()
            } label: {
                Label(L10n.tr("缩小"), systemImage: "minus.magnifyingglass")
            }
            .help(L10n.tr("缩小 (⌘−)"))

            Button {
                if state.isFitting {
                    state.setZoom100()
                } else {
                    state.resetViewportToFit()
                }
            } label: {
                Text(
                    state.isFitting
                        ? L10n.tr("适应")
                        : Double(state.zoomScale).formatted(
                            .percent.precision(.fractionLength(state.zoomScale < 0.01 ? 2 : 0)).locale(state.effectiveLocale)
                        )
                )
                    .monospacedDigit()
                    .frame(minWidth: 42)
            }
            .help(L10n.tr("在适应窗口 (⌘0) 与 100% (⌘1) 之间切换"))

            Button {
                state.zoomIn()
            } label: {
                Label(L10n.tr("放大"), systemImage: "plus.magnifyingglass")
            }
            .help(L10n.tr("放大 (⌘+)"))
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
                    Text(L10n.tr("派生副本"))
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.16), in: Capsule())
                        .foregroundStyle(.orange)
                }
                Text(
                    frame.isRotated
                        ? L10n.fmt(
                            "%@ · %lld × %lld px · %lld 位灰度 · 旋转 %@",
                            frame.formatLabel,
                            frame.displayWidth,
                            frame.displayHeight,
                            frame.bits,
                            frame.formattedTotalRotation
                        )
                        : L10n.fmt(
                            "%@ · %lld × %lld px · %lld 位灰度",
                            frame.formatLabel,
                            frame.displayWidth,
                            frame.displayHeight,
                            frame.bits
                        )
                )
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

            HoverReadoutFooterView(hoverStore: state.hoverStore)
        }
        .font(.footnote.monospacedDigit())
        .padding(.top, 8)
    }
}

private struct HoverReadoutFooterView: View {
    @ObservedObject var hoverStore: HoverReadoutStore

    var body: some View {
        if let hover = hoverStore.readout {
            Text(L10n.fmt("(%lld, %lld) 灰度 %lld", hover.x, hover.y, Int(hover.raw)))
                .foregroundStyle(.primary)
                .fixedSize()
        }
    }
}

/// Press-and-hold compare button that releases cleanly on pointer up or window focus loss,
/// with an accessibility toggle action for VoiceOver and keyboard users.
private struct CompareOriginalButton: View {
    @Binding var isComparing: Bool
    var compact: Bool = false

    var body: some View {
        Group {
            if compact {
                Image(systemName: "eye")
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
            } else {
                Label(L10n.tr("按住原图"), systemImage: "eye")
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
            }
        }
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
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.tr("对比原图"))
        .accessibilityValue(isComparing ? L10n.tr("正在显示原图") : L10n.tr("当前显示调整后图像"))
        .accessibilityHint(L10n.tr("激活可切换显示导入时的原始图像或当前调整后图像"))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            isComparing.toggle()
        }
        .help(L10n.tr("按住查看导入时的原始显示效果，松开恢复"))
    }
}

// MARK: - Interactive Blot Stage

private struct BlotStageView: View {
    @ObservedObject var state: AppState
    let frame: WBFrame
    @Environment(\.colorScheme) private var colorScheme

    private enum DragKind {
        case pan(startOffset: CGSize)
        case freeRotate(center: CGPoint, lastPointerAngle: Double?, accumulatedDegrees: Double)
        case marker(startX: Double, startY: Double)
        case newLane(startImgX: Double, currentImgX: Double)
        case resizeLaneLeft(laneID: UUID, origX: Double, origEnd: Double)
        case resizeLaneRight(laneID: UUID, origX: Double, origEnd: Double)
        case moveLane(laneID: UUID, origX: Double, origEnd: Double)
        case cancelled
    }

    private enum TrackpadRotationState {
        case idle
        case active(token: Int, accum: Double)
        case cancelled
    }

    @State private var activeDrag: DragKind? = nil
    @State private var dragRotationToken: Int? = nil
    @GestureState private var isDragGestureActive: Bool = false
    @State private var trackpadRotation: TrackpadRotationState = .idle
    @FocusState private var stageFocused: Bool

    var body: some View {
        GeometryReader { geo in
            let viewport = geo.size
            let comparing = state.isComparingOriginal
            let stageW = comparing ? frame.width : frame.displayWidth
            let stageH = comparing ? frame.height : frame.displayHeight
            let scale = state.effectiveDisplayScale(frame: frame, viewport: viewport, original: comparing)
            let imgW = CGFloat(stageW) * scale
            let imgH = CGFloat(stageH) * scale
            let originX = (viewport.width - imgW) / 2 + state.panOffset.width
            let originY = (viewport.height - imgH) / 2 + state.panOffset.height
            let imageRect = CGRect(x: originX, y: originY, width: imgW, height: imgH)
            let exactImageReady = !comparing &&
                !state.isAdjustingRotation &&
                state.activeImageSignature == state.frameDisplayKey(for: frame) &&
                state.activeCGImage != nil
            let livePreviewReady = !comparing &&
                state.activeUnrotatedSignature == state.frameUnrotatedKey(for: frame) &&
                state.activeUnrotatedCGImage != nil

            ZStack(alignment: .topLeading) {
                // Neutral scientific canvas surface adapting cleanly to Light/Dark appearance
                Color(white: colorScheme == .dark ? 0.11 : 0.94)

                // Blot paper shadow & rendered image (exact 16-bit resampled at rest; 120 FPS GPU preview while rotating)
                if comparing {
                    if state.activeImageSignature == "original:\(frame.id.uuidString)", let cg = state.activeCGImage {
                        Image(decorative: cg, scale: 1.0)
                            .resizable()
                            .interpolation(scale >= 3.0 ? .none : .high)
                            .aspectRatio(contentMode: .fit)
                            .frame(width: imgW, height: imgH)
                            .background(Color.white)
                            .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.12), radius: 10, y: 2)
                            .position(x: imageRect.midX, y: imageRect.midY)
                    }
                } else if exactImageReady, let cg = state.activeCGImage {
                    Image(decorative: cg, scale: 1.0)
                        .resizable()
                        .interpolation(scale >= 3.0 ? .none : .high)
                        .frame(width: imgW, height: imgH)
                        .background(state.activeBorderFillColor)
                        .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.12), radius: 10, y: 2)
                        .position(x: imageRect.midX, y: imageRect.midY)
                } else if livePreviewReady, let baseCG = state.activeUnrotatedCGImage {
                    ZStack {
                        state.activeBorderFillColor
                        Image(decorative: baseCG, scale: 1.0)
                            .resizable()
                            .interpolation(scale >= 3.0 ? .none : .high)
                            .frame(width: CGFloat(frame.width) * scale, height: CGFloat(frame.height) * scale)
                            .rotationEffect(.degrees(frame.rotationDegrees))
                    }
                    .frame(width: imgW, height: imgH)
                    .clipped()
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.12), radius: 10, y: 2)
                    .position(x: imageRect.midX, y: imageRect.midY)
                } else if let cg = state.activeCGImage {
                    Image(decorative: cg, scale: 1.0)
                        .resizable()
                        .interpolation(scale >= 3.0 ? .none : .high)
                        .aspectRatio(contentMode: .fit)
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

                        // Straightening alignment guide grid shown in Rotate mode or while dragging rotation controls
                        if state.isAdjustingRotation || state.activeTool == .rotate {
                            let strength: Double = state.isAdjustingRotation ? 1.0 : 0.45
                            Canvas { ctx, size in
                                let divisions = 8
                                var regular = Path()
                                for i in 1..<divisions where i != divisions / 2 {
                                    let x = size.width * CGFloat(i) / CGFloat(divisions)
                                    let y = size.height * CGFloat(i) / CGFloat(divisions)
                                    regular.move(to: CGPoint(x: x, y: 0))
                                    regular.addLine(to: CGPoint(x: x, y: size.height))
                                    regular.move(to: CGPoint(x: 0, y: y))
                                    regular.addLine(to: CGPoint(x: size.width, y: y))
                                }
                                var center = Path()
                                center.move(to: CGPoint(x: size.width / 2, y: 0))
                                center.addLine(to: CGPoint(x: size.width / 2, y: size.height))
                                center.move(to: CGPoint(x: 0, y: size.height / 2))
                                center.addLine(to: CGPoint(x: size.width, y: size.height / 2))

                                ctx.stroke(regular, with: .color(.black.opacity(0.28 * strength)), lineWidth: 2.0)
                                ctx.stroke(regular, with: .color(.white.opacity(0.65 * strength)), lineWidth: 0.8)
                                ctx.stroke(center, with: .color(.black.opacity(0.35 * strength)), lineWidth: 2.4)
                                ctx.stroke(center, with: .color(.accentColor.opacity(0.9 * strength)), lineWidth: 1.2)
                            }
                            .frame(width: imgW, height: imgH)
                            .allowsHitTesting(false)
                        }
                    }
                    .frame(width: imgW, height: imgH, alignment: .topLeading)
                    .clipped()
                    .offset(x: originX, y: originY)
                    .allowsHitTesting(false)

                    // Interactive protractor compass overlay in Rotate mode (unclipped so narrow blots stay easy to steer)
                    if state.activeTool == .rotate {
                        let center = CGPoint(x: imageRect.midX, y: imageRect.midY)
                        let radius = min(max(54, min(imgW, imgH) * 0.42), min(viewport.width, viewport.height) * 0.36)
                        let deg = frame.rotationDegrees
                        let active = state.isAdjustingRotation
                        Canvas { ctx, _ in
                            let circleRect = CGRect(
                                x: center.x - radius,
                                y: center.y - radius,
                                width: radius * 2,
                                height: radius * 2
                            )
                            let ring = Path(ellipseIn: circleRect)
                            ctx.stroke(ring, with: .color(.black.opacity(active ? 0.36 : 0.24)), lineWidth: 3.0)
                            ctx.stroke(ring, with: .color(.white.opacity(active ? 0.85 : 0.65)), lineWidth: 1.2)

                            // 15° tick marks around the perimeter (major ticks at 0°/90°/180°/-90°)
                            var minorTicks = Path()
                            var majorTicks = Path()
                            for step in 0..<24 {
                                let a = (Double(step) * 15.0 - 90.0) * .pi / 180.0
                                let isMajor = (step % 6 == 0)
                                let inner = radius - (isMajor ? 9.0 : 5.0)
                                let p0 = CGPoint(x: center.x + CGFloat(cos(a)) * inner, y: center.y + CGFloat(sin(a)) * inner)
                                let p1 = CGPoint(x: center.x + CGFloat(cos(a)) * radius, y: center.y + CGFloat(sin(a)) * radius)
                                if isMajor {
                                    majorTicks.move(to: p0)
                                    majorTicks.addLine(to: p1)
                                } else {
                                    minorTicks.move(to: p0)
                                    minorTicks.addLine(to: p1)
                                }
                            }
                            ctx.stroke(minorTicks, with: .color(.black.opacity(0.32)), lineWidth: 2.0)
                            ctx.stroke(minorTicks, with: .color(.white.opacity(0.70)), lineWidth: 1.0)
                            ctx.stroke(majorTicks, with: .color(.black.opacity(0.45)), lineWidth: 2.6)
                            ctx.stroke(majorTicks, with: .color(.white.opacity(0.95)), lineWidth: 1.4)

                            // Accent arc from 0° (12 o'clock) to current rotation angle
                            if abs(deg) > 0.05 {
                                var arc = Path()
                                arc.addArc(
                                    center: center,
                                    radius: radius,
                                    startAngle: .degrees(-90),
                                    endAngle: .degrees(deg - 90),
                                    clockwise: deg < 0
                                )
                                ctx.stroke(arc, with: .color(.accentColor.opacity(0.95)), lineWidth: 2.5)
                            }

                            // Center pivot marker
                            let pivot = Path(ellipseIn: CGRect(x: center.x - 4, y: center.y - 4, width: 8, height: 8))
                            ctx.fill(pivot, with: .color(.accentColor))
                            ctx.stroke(pivot, with: .color(.white), lineWidth: 1.5)

                            // Draggable angle indicator knob on the ring (0° at 12 o'clock)
                            let rad = (deg - 90.0) * .pi / 180.0
                            let knobPt = CGPoint(x: center.x + CGFloat(cos(rad)) * radius, y: center.y + CGFloat(sin(rad)) * radius)
                            var ray = Path()
                            ray.move(to: center)
                            ray.addLine(to: knobPt)
                            ctx.stroke(ray, with: .color(.accentColor.opacity(active ? 0.85 : 0.45)), style: StrokeStyle(lineWidth: 1.4, dash: [4, 4]))

                            let knobR: CGFloat = active ? 8.5 : 7.0
                            let knobRect = CGRect(x: knobPt.x - knobR, y: knobPt.y - knobR, width: knobR * 2, height: knobR * 2)
                            let knobPath = Path(ellipseIn: knobRect)
                            ctx.fill(knobPath, with: .color(.accentColor))
                            ctx.stroke(knobPath, with: .color(.white), lineWidth: 2.0)
                        }
                        .frame(width: viewport.width, height: viewport.height)
                        .allowsHitTesting(false)
                    }
                }

                // Native scroll-wheel, pinch-to-zoom, and two-finger trackpad rotation event layer
                StageInputCapture(
                    isRotateToolActive: state.activeTool == .rotate && !state.isComparingOriginal && !state.isBusy,
                    onScrollZoom: { deltaY, point in
                        guard !state.isBusy else { return }
                        let clamped = min(120, max(-120, deltaY))
                        let factor = CGFloat(exp(-clamped * 0.003))
                        state.zoomAround(factor: factor, anchor: point, viewportSize: viewport)
                    },
                    onMagnify: { magnification, point in
                        guard !state.isBusy else { return }
                        let factor = max(0.5, min(2.0, 1.0 + magnification))
                        state.zoomAround(factor: factor, anchor: point, viewportSize: viewport)
                    },
                    onRotateGesture: { deltaCW, phase in
                        guard state.activeTool == .rotate, !state.isComparingOriginal, !state.isBusy else {
                            if case .active(let tok, _) = trackpadRotation {
                                state.endRotationDrag(sessionToken: tok)
                            }
                            switch phase {
                            case .ended, .cancelled:
                                trackpadRotation = .idle
                            default:
                                if case .active = trackpadRotation {
                                    trackpadRotation = .cancelled
                                }
                            }
                            return false
                        }
                        switch phase {
                        case .began:
                            let token = state.beginRotationDrag()
                            guard token != 0 else {
                                trackpadRotation = .cancelled
                                return false
                            }
                            let next = frame.rotationDegrees + deltaCW
                            trackpadRotation = .active(token: token, accum: next)
                            let shift = NSEvent.modifierFlags.contains(.shift)
                            let target = shift ? (next / 15.0).rounded() * 15.0 : next
                            state.setRotation(target, continuous: true, sessionToken: token)
                        case .changed:
                            switch trackpadRotation {
                            case .cancelled:
                                // Session was invalidated mid-gesture (Undo/Busy/mode switch); ignore until gesture ends.
                                return false
                            case .active(let tok, let curAccum):
                                guard state.isActiveRotationSession(tok) else {
                                    trackpadRotation = .cancelled
                                    return false
                                }
                                let next = curAccum + deltaCW
                                trackpadRotation = .active(token: tok, accum: next)
                                let shift = NSEvent.modifierFlags.contains(.shift)
                                let target = shift ? (next / 15.0).rounded() * 15.0 : next
                                state.setRotation(target, continuous: true, sessionToken: tok)
                            case .idle:
                                let token = state.beginRotationDrag()
                                guard token != 0 else {
                                    trackpadRotation = .cancelled
                                    return false
                                }
                                let next = frame.rotationDegrees + deltaCW
                                trackpadRotation = .active(token: token, accum: next)
                                let shift = NSEvent.modifierFlags.contains(.shift)
                                let target = shift ? (next / 15.0).rounded() * 15.0 : next
                                state.setRotation(target, continuous: true, sessionToken: token)
                            }
                        case .ended, .cancelled:
                            let previous = trackpadRotation
                            trackpadRotation = .idle
                            guard case .active(let tok, let accum) = previous,
                                  state.isActiveRotationSession(tok) else { return false }
                            if abs(deltaCW) > 1e-6 {
                                let next = accum + deltaCW
                                let shift = NSEvent.modifierFlags.contains(.shift)
                                let target = shift ? (next / 15.0).rounded() * 15.0 : next
                                state.setRotation(target, continuous: true, sessionToken: tok)
                            }
                            state.endRotationDrag(sessionToken: tok)
                        default:
                            break
                        }
                        return true
                    }
                )
            }
            .contentShape(Rectangle())
            .onChange(of: viewport, initial: true) { _, size in
                state.viewportSize = size
            }
            .onChange(of: state.isBusy) { _, busy in
                if busy { cancelActiveInteraction() }
            }
            .onChange(of: state.activeTool, initial: true) { _, tool in
                if tool != .rotate { cancelRotationInteractionIfNeeded(resetTrackpadToIdle: false) }
                if tool == .rotate || tool == .marker {
                    stageFocused = true
                }
            }
            .onChange(of: state.isComparingOriginal) { _, comparing in
                if comparing { cancelRotationInteractionIfNeeded(resetTrackpadToIdle: false) }
            }
            .onChange(of: state.isAdjustingRotation) { _, adjusting in
                if !adjusting {
                    // Mark in-flight gestures cancelled instead of resetting to nil/idle so trailing events cannot mint a new session.
                    if case .freeRotate = activeDrag {
                        activeDrag = isDragGestureActive ? .cancelled : nil
                    }
                    if case .active = trackpadRotation {
                        trackpadRotation = .cancelled
                    }
                }
            }
            .onChange(of: isDragGestureActive) { _, active in
                if !active {
                    finishDrag()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
                cancelRotationInteractionIfNeeded(resetTrackpadToIdle: true)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                cancelRotationInteractionIfNeeded(resetTrackpadToIdle: true)
            }
            .onContinuousHover { phase in
                switch phase {
                case .active(let pt):
                    let ix = Int(floor((pt.x - originX) / scale))
                    let iy = Int(floor((pt.y - originY) / scale))
                    if comparing {
                        if ix >= 0, ix < frame.width, iy >= 0, iy < frame.height {
                            state.hoverStore.update(x: ix, y: iy, raw: frame.rawPixels[iy * frame.width + ix])
                        } else {
                            state.hoverStore.clear()
                        }
                    } else if let src = WBDisplayEngine.sourceCoordinate(
                        displayX: ix,
                        displayY: iy,
                        width: frame.width,
                        height: frame.height,
                        rotationDegrees: frame.rotationDegrees
                    ) {
                        state.hoverStore.update(x: ix, y: iy, raw: frame.rawPixels[src.y * frame.width + src.x])
                    } else {
                        state.hoverStore.clear()
                    }
                case .ended:
                    state.hoverStore.clear()
                }
            }
            .simultaneousGesture(
                TapGesture().onEnded {
                    stageFocused = true
                }
            )
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .local)
                    .updating($isDragGestureActive) { _, active, _ in
                        active = true
                    }
                    .onChanged { value in
                        guard !state.isComparingOriginal && !state.isBusy else { return }
                        if activeDrag == nil {
                            stageFocused = true
                            startDrag(at: value.startLocation, imageRect: imageRect, scale: scale)
                            if let drag = activeDrag {
                                if case .freeRotate = drag {
                                    let tok = state.beginRotationDrag()
                                    if tok != 0 {
                                        dragRotationToken = tok
                                    } else {
                                        activeDrag = .cancelled
                                    }
                                } else {
                                    state.beginContinuousEdit()
                                }
                            }
                        }
                        continueDrag(value: value, imageRect: imageRect, scale: scale)
                    }
                    .onEnded { _ in
                        finishDrag()
                    }
            )
            .focusable()
            .focused($stageFocused)
            .focusEffectDisabled()
            .onKeyPress(phases: .down) { press in
                guard !state.isComparingOriginal && !state.isBusy else { return .ignored }
                if state.activeTool == .rotate {
                    let step: Double = press.modifiers.contains(.option)
                        ? 5.0
                        : (press.modifiers.contains(.shift) ? 1.0 : 0.1)
                    switch press.key {
                    case .leftArrow: state.rotateBy(-step); return .handled
                    case .rightArrow: state.rotateBy(step); return .handled
                    default: return .ignored
                    }
                }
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

    private func cancelActiveInteraction() {
        let trackpadToken: Int? = {
            if case .active(let tok, _) = trackpadRotation { return tok }
            return nil
        }()
        let rotToken = dragRotationToken ?? trackpadToken
        if activeDrag != nil {
            activeDrag = isDragGestureActive ? .cancelled : nil
        }
        if !isDragGestureActive {
            dragRotationToken = nil
        }
        if case .active = trackpadRotation {
            trackpadRotation = .cancelled
        }
        if let rotToken {
            state.endRotationDrag(sessionToken: rotToken)
        } else {
            state.endContinuousEdit()
        }
    }

    private func cancelRotationInteractionIfNeeded(resetTrackpadToIdle: Bool) {
        let trackpadToken: Int? = {
            if case .active(let tok, _) = trackpadRotation { return tok }
            return nil
        }()
        let rotToken = dragRotationToken ?? trackpadToken
        if case .freeRotate = activeDrag {
            activeDrag = isDragGestureActive ? .cancelled : nil
        }
        if !isDragGestureActive {
            dragRotationToken = nil
        }
        if resetTrackpadToIdle {
            trackpadRotation = .idle
        } else if case .active = trackpadRotation {
            trackpadRotation = .cancelled
        }
        if let rotToken {
            state.endRotationDrag(sessionToken: rotToken)
        }
    }

    private func startDrag(at pt: CGPoint, imageRect: CGRect, scale: CGFloat) {
        let imgX = Double((pt.x - imageRect.minX) / scale)
        switch state.activeTool {
        case .browse:
            if state.isFitting {
                state.zoomScale = scale
                state.isFitting = false
            }
            activeDrag = .pan(startOffset: state.panOffset)
        case .rotate:
            let center = CGPoint(x: imageRect.midX, y: imageRect.midY)
            let dx = Double(pt.x - center.x)
            let dy = Double(pt.y - center.y)
            let initAngle: Double? = hypot(dx, dy) >= 12.0 ? atan2(dy, dx) : nil
            activeDrag = .freeRotate(center: center, lastPointerAngle: initAngle, accumulatedDegrees: frame.rotationDegrees)
        case .marker:
            guard let m = frame.marker else {
                if state.isFitting {
                    state.zoomScale = scale
                    state.isFitting = false
                }
                activeDrag = .pan(startOffset: state.panOffset)
                return
            }
            activeDrag = .marker(startX: m.x, startY: m.y)
        case .lane:
            guard imgX >= 0 && imgX <= Double(frame.displayWidth) else { return }
            let tol = Double(6.0 / scale)
            for lane in frame.lanes {
                if abs(lane.x - imgX) <= tol {
                    state.selectedLaneID = lane.id
                    activeDrag = .resizeLaneLeft(laneID: lane.id, origX: lane.x, origEnd: lane.end)
                    return
                }
                if abs(lane.end - imgX) <= tol {
                    state.selectedLaneID = lane.id
                    activeDrag = .resizeLaneRight(laneID: lane.id, origX: lane.x, origEnd: lane.end)
                    return
                }
            }
            if let hit = frame.lanes.first(where: { imgX >= $0.x && imgX <= $0.end }) {
                state.selectedLaneID = hit.id
                activeDrag = .moveLane(laneID: hit.id, origX: hit.x, origEnd: hit.end)
                return
            }
            state.selectedLaneID = nil
            activeDrag = .newLane(startImgX: imgX, currentImgX: imgX)
        }
    }

    private func continueDrag(value: DragGesture.Value, imageRect: CGRect, scale: CGFloat) {
        guard let drag = activeDrag else { return }
        let dxImg = Double(value.translation.width / scale)
        let dyImg = Double(value.translation.height / scale)

        switch drag {
        case .pan(let startOffset):
            state.isFitting = false
            state.panOffset = CGSize(
                width: startOffset.width + value.translation.width,
                height: startOffset.height + value.translation.height
            )
        case .freeRotate(let center, let lastPointerAngle, let accumulatedDegrees):
            guard let tok = dragRotationToken, state.isActiveRotationSession(tok) else {
                activeDrag = isDragGestureActive ? .cancelled : nil
                return
            }
            let dx = Double(value.location.x - center.x)
            let dy = Double(value.location.y - center.y)
            guard hypot(dx, dy) >= 10.0 else { return }
            let curAngle = atan2(dy, dx)
            guard let prevAngle = lastPointerAngle else {
                activeDrag = .freeRotate(center: center, lastPointerAngle: curAngle, accumulatedDegrees: accumulatedDegrees)
                return
            }
            var deltaRad = curAngle - prevAngle
            if deltaRad > .pi { deltaRad -= 2.0 * .pi }
            if deltaRad < -.pi { deltaRad += 2.0 * .pi }
            let nextAccum = accumulatedDegrees + deltaRad * 180.0 / .pi
            activeDrag = .freeRotate(center: center, lastPointerAngle: curAngle, accumulatedDegrees: nextAccum)
            let shiftDown = NSEvent.modifierFlags.contains(.shift)
            let target = shiftDown ? (nextAccum / 15.0).rounded() * 15.0 : nextAccum
            state.setRotation(target, continuous: true, sessionToken: tok)
        case .marker(let sx, let sy):
            state.mutateActive(continuous: true) { f in
                guard var m = f.marker else { return }
                m.x = min(1e7, max(-1e7, sx + dxImg))
                m.y = min(1e7, max(-1e7, sy + dyImg))
                m.show = true
                f.marker = m
                f.markerAnchor = nil
            }
        case .newLane(let startX, _):
            let curX = Double((value.location.x - imageRect.minX) / scale)
            let clamped = min(Double(frame.displayWidth), max(0, curX))
            activeDrag = .newLane(startImgX: startX, currentImgX: clamped)
        case .resizeLaneLeft(let laneID, let origX, let origEnd):
            state.mutateActive(continuous: true) { f in
                if let idx = f.lanes.firstIndex(where: { $0.id == laneID }) {
                    f.lanes[idx].x = max(0, min(origEnd - 2, (origX + dxImg).rounded()))
                    f.laneAnchor = nil
                }
            }
        case .resizeLaneRight(let laneID, let origX, let origEnd):
            state.mutateActive(continuous: true) { f in
                if let idx = f.lanes.firstIndex(where: { $0.id == laneID }) {
                    f.lanes[idx].end = min(Double(f.displayWidth), max(origX + 2, (origEnd + dxImg).rounded()))
                    f.laneAnchor = nil
                }
            }
        case .moveLane(let laneID, let origX, let origEnd):
            let width = origEnd - origX
            state.mutateActive(continuous: true) { f in
                if let idx = f.lanes.firstIndex(where: { $0.id == laneID }) {
                    let nx = min(Double(f.displayWidth) - width, max(0, (origX + dxImg).rounded()))
                    f.lanes[idx].x = nx
                    f.lanes[idx].end = nx + width
                    f.laneAnchor = nil
                }
            }
        case .cancelled:
            return
        }
    }

    private func finishDrag() {
        guard let drag = activeDrag else {
            dragRotationToken = nil
            return
        }
        activeDrag = nil
        switch drag {
        case .freeRotate:
            let tok = dragRotationToken
            dragRotationToken = nil
            state.endRotationDrag(sessionToken: tok)
        case .cancelled:
            let tok = dragRotationToken
            dragRotationToken = nil
            if let tok {
                state.endRotationDrag(sessionToken: tok)
            }
        case .pan, .marker:
            state.endContinuousEdit()
        case .newLane(let startX, let curX):
            state.endContinuousEdit()
            state.addLane(x0: startX, x1: curX)
        case .resizeLaneLeft, .resizeLaneRight, .moveLane:
            state.endContinuousEdit()
            state.sortLanesKeepingSelection()
        }
    }
}

/// Captures macOS scroll-wheel zoom, trackpad pinch, and two-finger trackpad rotation cleanly via a window-scoped monitor.
private struct StageInputCapture: NSViewRepresentable {
    let isRotateToolActive: Bool
    let onScrollZoom: (Double, CGPoint) -> Void
    let onMagnify: (CGFloat, CGPoint) -> Void
    let onRotateGesture: (Double, NSEvent.Phase) -> Bool

    func makeNSView(context: Context) -> CaptureNSView {
        let v = CaptureNSView()
        v.setRotateModeActive(isRotateToolActive)
        v.onScrollZoom = onScrollZoom
        v.onMagnify = onMagnify
        v.onRotateGesture = onRotateGesture
        return v
    }

    func updateNSView(_ nsView: CaptureNSView, context: Context) {
        nsView.setRotateModeActive(isRotateToolActive)
        nsView.onScrollZoom = onScrollZoom
        nsView.onMagnify = onMagnify
        nsView.onRotateGesture = onRotateGesture
    }

    static func dismantleNSView(_ nsView: CaptureNSView, coordinator: ()) {
        nsView.removeMonitor()
    }

    final class CaptureNSView: NSView {
        var onScrollZoom: ((Double, CGPoint) -> Void)?
        var onMagnify: ((CGFloat, CGPoint) -> Void)?
        var onRotateGesture: ((Double, NSEvent.Phase) -> Bool)?
        private var isTrackpadRotating = false
        private nonisolated(unsafe) var monitor: Any?
        private nonisolated(unsafe) var observers: [NSObjectProtocol] = []

        func setRotateModeActive(_ active: Bool) {
            if !active {
                isTrackpadRotating = false
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil // Let SwiftUI DragGesture and hover handle pointer events seamlessly
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard let win = window else { return }
            let nc = NotificationCenter.default
            let winToken = nc.addObserver(forName: NSWindow.didResignKeyNotification, object: win, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isTrackpadRotating = false
                }
            }
            let appToken = nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isTrackpadRotating = false
                }
            }
            observers = [winToken, appToken]
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify, .rotate]) { [weak self] event in
                guard let self, let win = self.window, event.window === win else { return event }
                let local = self.convert(event.locationInWindow, from: nil)
                let inside = self.bounds.contains(local)
                if event.type == .rotate {
                    let isEnding = event.phase == .ended || event.phase == .cancelled
                    guard inside || self.isTrackpadRotating || isEnding else { return event }
                    // AppKit NSEvent.rotation is positive counterclockwise; negate for clockwise degrees.
                    let handled = self.onRotateGesture?(-Double(event.rotation), event.phase) == true
                    if !handled || event.phase == .ended || event.phase == .cancelled {
                        self.isTrackpadRotating = false
                    } else {
                        self.isTrackpadRotating = true
                    }
                    return handled ? nil : event
                }
                guard inside else { return event }
                if self.isTrackpadRotating {
                    return nil // Prevent incidental zoom while an active trackpad rotation is in progress
                }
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
            isTrackpadRotating = false
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            if !observers.isEmpty {
                let nc = NotificationCenter.default
                for obs in observers {
                    nc.removeObserver(obs)
                }
                observers.removeAll()
            }
        }

        deinit {
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
            let nc = NotificationCenter.default
            for obs in observers {
                nc.removeObserver(obs)
            }
        }
    }
}
