#if VERIFY_APP_STATE
import Combine
#endif
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

#if VERIFY_APP_STATE
private final class VerifyChangeCounter: @unchecked Sendable {
    var count = 0
}
#endif

@main
struct VerifyCore {
    static func main() async throws {
        try testTIFFRoundTripAndVariants()
        try testPNGRoundTripAndSimulationReject()
        try testSCNAndMSCN()
        try test1SCAndCLX()
        try testFCZReadCalibrateAndDerive()
        try testZipSecurityAndBundling()
        try testDisplayPipelineOrder()
        try testLegacyProjectsAndMergeExport()
        try testSourceClassification()
        try testDisplayCopiesAndOrientation()
        try testMarkerHistoryBudget()
        try testProjectSourceNames()
        try testFCZIndexSelection()
        try testBakedDisplayAndHiddenMarkers()
        try testBundleLimits()
        try testFCZProjectIdentity()
        try testFCZPresentationPaths()
        try testMarkerPersistence()
        try testAdaptiveLevelScaleAndHistogram()
        try testNonDestructiveRotationAndExports()
        try testDualModelAuditRegressions()
        print("PASS: all 21 core format, security, LUT, level-scale, rotation, project, audit, and export regression suites")
        #if VERIFY_APP_STATE
        try await testWorkspace()
        #endif
    }

    // Include Sources/AppState.swift and -D VERIFY_APP_STATE for the headless app regression.
    #if VERIFY_APP_STATE
    @MainActor static func testWorkspace() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appendingPathComponent("test.openwb")
        let extra = folder.appendingPathComponent("extra.png")
        let png = try RasterCodec.writePNG(width: 2, height: 1, pixels: [100, 200], markDerived: false)
        try png.write(to: extra)
        let frames = try ["first.png", "second.png"].map { try WBFileLoader.load(bytes: png, fileName: $0).frames[0] }
        try WBProjectCodec.pack(frames: frames).write(to: project)
        let state = AppState()
        func idle() async throws {
            while state.isBusy { try await Task.sleep(for: .milliseconds(10)) }
            precondition(state.errorMessage == nil)
        }
        state.openURLs([project])
        try await idle()
        precondition(!state.hasDirtyFrames)
        state.removeFrame(state.frames[1].id)
        precondition(state.hasDirtyFrames && state.currentProjectURL == project && !state.mustSaveAsNewProject)
        state.saveProject()
        try await idle()
        precondition(!state.hasDirtyFrames)

        state.beginContinuousEdit()
        state.mutateActive(continuous: true) { $0.midtone = 10 }
        state.saveProject()
        state.mutateActive(continuous: true) { $0.midtone = 20 }
        state.endContinuousEdit()
        try await idle()
        let disk = try Data(contentsOf: project)
        let reopened = try WBFileLoader.load(bytes: disk, fileName: "test.openwb").frames
        precondition(reopened.count == 1 && reopened[0].midtone == 10)
        precondition(state.hasDirtyFrames && state.activeFrame?.midtone == 20)
        state.undo()
        state.beginContinuousEdit()
        state.mutateActive(continuous: true) { $0.midtone = 10 }
        state.endContinuousEdit()
        precondition(!state.hasDirtyFrames && state.canRedo)

        state.openURLs([extra])
        try await idle()
        precondition(state.hasDirtyFrames && state.mustSaveAsNewProject && state.currentProjectURL == nil)
        state.importMarker(from: extra)
        try await idle()
        precondition(state.activeTool == .marker)
        state.activeFrameID = state.frames[0].id
        precondition(state.activeTool == .browse)
        state.removeFrame(state.frames[0].id)
        precondition(state.mustSaveAsNewProject && state.currentProjectURL == nil)
        let original = try Data(contentsOf: project)
        precondition(original == disk)
        state.clearWorkspace(confirmed: true)
        precondition(!state.hasDirtyFrames)
        let zip = buildSimpleZip([("a.png", png), ("b.png", png)])
        state.frames = try WBFileLoader.load(bytes: zip, fileName: "batch.zip").frames
        state.frames[1].lanes = [WBLane(x: 0, end: 1, name: "A")]
        state.activeFrameID = state.frames[0].id
        state.presentExportSheet(isMerge: true)
        precondition(!state.exportOptions.includeLaneLabels)
        state.setExportBundling(true)
        precondition(state.exportOptions.includeLaneLabels && state.exportOptions.includeLaneBoxes)
        state.setExportBundling(false)
        precondition(!state.exportOptions.includeLaneLabels && !state.exportOptions.includeLaneBoxes)
        state.presentExportSheet(isMerge: false)
        state.setExportBundling(true)
        precondition(!state.exportOptions.includeLaneLabels && !state.exportOptions.includeLaneBoxes)
        state.activeFrameID = state.frames[1].id
        state.presentExportSheet(isMerge: true)
        state.exportOptions.includeLaneBoxes = false
        state.setExportBundling(true)
        precondition(state.exportOptions.includeLaneLabels && !state.exportOptions.includeLaneBoxes)
        state.frames = [try wideMarkerFrame()]
        state.activeFrameID = state.frames[0].id
        let centered = state.frames[0].marker
        state.frames[0].marker?.x = 10
        state.centerMarker()
        precondition(state.frames[0].marker == centered)
        _ = try WBProjectCodec.pack(frames: state.frames)

        // Free Rotation Undo/Redo, drift-free discrete & continuous round-trips, session token guard, and large-image limit
        let rotPng = try RasterCodec.writePNG(width: 20, height: 10, pixels: Array(repeating: 40_000, count: 200), bits: 16, markDerived: false)
        state.frames = try WBFileLoader.load(bytes: rotPng, fileName: "blot.png").frames
        state.activeFrameID = state.frames[0].id
        state.activeTool = .rotate
        state.addLane(x0: 12, x1: 18)
        state.frames[0].lanes[0].name = "p-AKT"
        state.frames[0].lanes[0].sample = "KO"
        let origLane = state.activeFrame!.lanes[0]

        // P0-2: Discrete round-trips (+90°/-90° and +0.1°/-0.1°) must restore exact lane coordinates
        state.rotateRight90()
        precondition(state.activeFrame?.displayWidth == 10 && state.activeFrame?.displayHeight == 20)
        state.rotateLeft90()
        precondition(state.activeFrame?.rotationDegrees == 0.0)
        precondition(state.activeFrame?.lanes[0].x == origLane.x && state.activeFrame?.lanes[0].end == origLane.end, "Discrete 90° round-trip drifted lane")
        state.rotateBy(0.1)
        state.rotateBy(-0.1)
        precondition(state.activeFrame?.lanes[0].x == origLane.x && state.activeFrame?.lanes[0].end == origLane.end, "Discrete 0.1° round-trip drifted lane")

        // P0-2: 20x1 image rotated 90° (displayWidth=1) must NOT permanently delete lane metadata when rotated back
        let stripPng = try RasterCodec.writePNG(width: 20, height: 1, pixels: Array(repeating: 40_000, count: 20), bits: 16, markDerived: false)
        state.frames = try WBFileLoader.load(bytes: stripPng, fileName: "strip.png").frames
        state.activeFrameID = state.frames[0].id
        state.addLane(x0: 4, x1: 16)
        state.frames[0].lanes[0].name = "Actin"
        state.frames[0].lanes[0].sample = "WT"
        state.rotateRight90()
        precondition(state.activeFrame?.displayWidth == 1 && state.activeFrame?.lanes.isEmpty == true)
        state.rotateLeft90()
        precondition(state.activeFrame?.lanes.count == 1 && state.activeFrame?.lanes[0].x == 4 && state.activeFrame?.lanes[0].end == 16)
        precondition(state.activeFrame?.lanes[0].name == "Actin" && state.activeFrame?.lanes[0].sample == "WT", "Lane metadata lost after narrow rotation")

        // Restore 20x10 frame for continuous drag, stale-token Undo guard, and large-image guard
        state.frames = try WBFileLoader.load(bytes: rotPng, fileName: "blot.png").frames
        state.activeFrameID = state.frames[0].id
        state.addLane(x0: 12, x1: 18)
        let tok1 = state.beginRotationDrag()
        state.setRotation(45.0, continuous: true, sessionToken: tok1)
        state.setRotation(127.6, continuous: true, sessionToken: tok1)
        state.setRotation(-142.3, continuous: true, sessionToken: tok1)
        state.setRotation(0.0, continuous: true, sessionToken: tok1)
        state.endRotationDrag(sessionToken: tok1)
        precondition(state.activeFrame?.rotationDegrees == 0.0)
        precondition(state.activeFrame?.lanes[0].x == 12 && state.activeFrame?.lanes[0].end == 18)

        // P1-3: Undo mid-rotation invalidates token so trailing gesture events (stale or nil) cannot overwrite Undo or clear Redo
        let tok2 = state.beginRotationDrag()
        state.setRotation(15.0, continuous: true, sessionToken: tok2)
        state.undo()
        precondition(state.activeFrame?.rotationDegrees == 0.0 && !state.isAdjustingRotation && state.canRedo)
        state.setRotation(15.0, continuous: true, sessionToken: tok2)
        state.setRotation(25.0, continuous: true, sessionToken: nil)
        state.setRotation(25.0, continuous: true, sessionToken: 0)
        state.endRotationDrag(sessionToken: tok2)
        precondition(state.activeFrame?.rotationDegrees == 0.0 && state.canRedo, "Stale or nil rotation gesture overwrote Undo")

        // P1-4: Busy state immediately terminates active rotation preview session; nil/mismatched tokens rejected even while active
        let tok3 = state.beginRotationDrag()
        state.setRotation(33.4, continuous: true, sessionToken: tok3)
        state.setRotation(77.0, continuous: true, sessionToken: nil)
        state.setRotation(77.0, continuous: true, sessionToken: tok3 &+ 99)
        precondition(state.activeFrame?.rotationDegrees == 33.4, "nil or mismatched token mutated active rotation session")
        state.isBusy = true
        precondition(!state.isAdjustingRotation)
        state.isBusy = false
        state.setRotation(99.0, continuous: true, sessionToken: tok3)
        state.setRotation(99.0, continuous: true, sessionToken: nil)
        precondition(state.activeFrame?.rotationDegrees == 33.4)

        // Quick lossless 90° turns, Undo/Redo, and resetDisplay
        state.resetRotation()
        state.rotateRight90()
        precondition(state.activeFrame?.rotationDegrees == 90.0 && state.activeFrame?.isLosslessRotation == true)
        state.setRotation(93.5, continuous: false)
        state.undo()
        precondition(state.activeFrame?.rotationDegrees == 90.0)
        state.undo()
        precondition(state.activeFrame?.rotationDegrees == 0.0 && state.activeFrame?.lanes.first?.x == 12 && state.activeFrame?.lanes.first?.end == 18)
        state.redo()
        precondition(state.activeFrame?.rotationDegrees == 90.0)
        state.resetDisplay()
        precondition(state.activeFrame?.isRotated == false && state.activeFrame?.lanes.first?.x == 12 && state.activeFrame?.lanes.first?.end == 18)

        // P3-1: resetDisplay() on an unrotated frame with lanes & marker must not create anchors or bump .openwb version past v2
        state.frames = try WBFileLoader.load(bytes: rotPng, fileName: "unrotated.png").frames
        state.activeFrameID = state.frames[0].id
        state.addLane(x0: 2, x1: 8)
        state.frames[0].marker = WBFileLoader.makeMarker(from: state.frames[0], targetWidth: 20, targetHeight: 10)
        state.mutateActive { f in
            f.midtone = 35
            f.displayInverted.toggle()
        }
        precondition(state.activeFrame?.isRotated == false && state.activeFrame?.laneAnchor == nil && state.activeFrame?.markerAnchor == nil)
        state.resetDisplay()
        precondition(state.activeFrame?.isRotated == false && state.activeFrame?.midtone == state.activeFrame?.initialDisplay.midtone)
        precondition(state.activeFrame?.laneAnchor == nil && state.activeFrame?.markerAnchor == nil, "resetDisplay created anchors on unrotated frame")
        let unrotatedPacked = try WBProjectCodec.pack(frames: state.frames)
        let unrotatedJSON = try JSONSerialization.jsonObject(with: unrotatedPacked) as! [String: Any]
        precondition((unrotatedJSON["version"] as? Int) == 2, "Unrotated resetDisplay project unexpectedly bumped to v4")

        // P2-2: Lane TextField Undo coalescing + TextUndoObserver suppression without resurrecting undone text
        let laneID = state.frames[0].lanes[0].id
        state.mutateActive { $0.midtone = 12 }
        let pastBeforeTyping = state.frames[0].past.count
        state.beginLaneTextEdit(laneID: laneID, field: .name)
        let targetName = "p-ERK1/2 (42/44 kDa) lane"
        var typed = ""
        for ch in targetName {
            typed.append(ch)
            state.updateLaneText(laneID: laneID, field: .name, value: typed)
        }
        state.endLaneTextEdit()
        precondition(state.activeFrame?.lanes[0].name == targetName)
        precondition(state.frames[0].past.count == pastBeforeTyping + 1, "Lane typing pushed per-keystroke Undo snapshots")
        state.undo()
        precondition(state.activeFrame?.lanes[0].name == "" && state.frames[0].past.count == pastBeforeTyping && state.canRedo)
        state.redo()
        precondition(state.activeFrame?.lanes[0].name == targetName)

        // Simulate TextUndoObserver reverting NSTextView mid-edit: partial undo keeps 1 snapshot, full undo pops it & preserves Redo
        state.mutateActive { $0.midtone = 24 }
        state.mutateActive { $0.midtone = 28 }
        state.undo()
        precondition(state.activeFrame?.midtone == 24 && state.canRedo)
        let pastBeforeTextUndo = state.frames[0].past.count
        state.beginLaneTextEdit(laneID: laneID, field: .sample)
        state.updateLaneText(laneID: laneID, field: .sample, value: "WT")
        state.updateLaneText(laneID: laneID, field: .sample, value: "WT-KO")
        precondition(state.frames[0].past.count == pastBeforeTextUndo + 1)
        state.isPerformingTextFieldUndoRedo = true
        state.updateLaneText(laneID: laneID, field: .sample, value: "WT")
        precondition(state.frames[0].past.count == pastBeforeTextUndo + 1, "Partial text-field undo pushed redundant snapshot")
        state.updateLaneText(laneID: laneID, field: .sample, value: "")
        state.isPerformingTextFieldUndoRedo = false
        precondition(state.activeFrame?.lanes[0].sample == "" && state.frames[0].past.count == pastBeforeTextUndo && state.canRedo)
        state.endLaneTextEdit()
        state.undo()
        precondition(state.activeFrame?.midtone == 12 && state.activeFrame?.lanes[0].sample == "", "Undone lane text was resurrected by workspace Undo")

        // Text-field Undo followed by text-field Redo before unfocusing remains Undoable once unfocused
        state.beginLaneTextEdit(laneID: laneID, field: .sample)
        state.updateLaneText(laneID: laneID, field: .sample, value: "Control")
        state.isPerformingTextFieldUndoRedo = true
        state.updateLaneText(laneID: laneID, field: .sample, value: "")
        state.updateLaneText(laneID: laneID, field: .sample, value: "Control")
        state.isPerformingTextFieldUndoRedo = false
        state.endLaneTextEdit()
        precondition(state.activeFrame?.lanes[0].sample == "Control")
        state.undo()
        precondition(state.activeFrame?.lanes[0].sample == "")

        // P2-4: HoverReadoutStore deduplicates updates and never invalidates root AppState
        let appChanges = VerifyChangeCounter()
        let hoverChanges = VerifyChangeCounter()
        let appSub = state.objectWillChange.sink { _ in appChanges.count += 1 }
        let hoverSub = state.hoverStore.objectWillChange.sink { _ in hoverChanges.count += 1 }
        state.hoverStore.update(x: 3, y: 4, raw: 1234)
        state.hoverStore.update(x: 3, y: 4, raw: 1234)
        state.hoverStore.update(x: 4, y: 4, raw: 1234)
        state.hoverStore.clear()
        state.hoverStore.clear()
        appSub.cancel()
        hoverSub.cancel()
        precondition(appChanges.count == 0, "Hover updates invalidated root AppState")
        precondition(hoverChanges.count == 3, "HoverReadoutStore failed to deduplicate identical updates")

        // P0-1: Oversized rotated bounding box (16384x512 @ 30°) is rejected without silent cropping, while 90° lossless works
        let widePage = DecodedRasterPage(width: 16_384, height: 512, pixels: [UInt16](repeating: 30_000, count: 16_384 * 512), bits: 16, label: "")
        let wideFrame = WBFileLoader.makeFrame(
            page: widePage, displayName: "wide.tif", sourceName: "wide.tif",
            sourceURL: nil, sourceHash: nil, container: nil, archive: nil, channelIndex: 0
        )
        state.frames = [wideFrame]
        state.activeFrameID = wideFrame.id
        state.setRotation(30.0, continuous: false)
        precondition(state.activeFrame?.rotationDegrees == 0.0, "Oversized arbitrary rotation should be rejected")
        state.rotateRight90()
        precondition(state.activeFrame?.rotationDegrees == 90.0 && state.activeFrame?.displayWidth == 512 && state.activeFrame?.displayHeight == 16_384)

        // Codex #6 (P1): Stale async save / open / marker callbacks must not write back into a cleared workspace.
        state.clearWorkspace(confirmed: true)
        state.openURLs([project])
        try await idle()
        precondition(state.currentProjectURL == project && !state.frames.isEmpty)
        state.mutateActive { $0.midtone = 15 }
        state.statusBanner = nil
        state.saveProject()
        precondition(state.isBusy, "Expected saveProject() to start async work")
        state.clearWorkspace(confirmed: true)
        try await idle()
        precondition(state.frames.isEmpty, "Cleared workspace was unexpectedly repopulated after stale save")
        precondition(state.currentProjectURL == nil, "Stale save wrote back currentProjectURL into cleared workspace")
        precondition(!state.hasDirtyFrames, "Stale save wrote back savedFrameIDs making cleared workspace dirty")
        precondition(!state.mustSaveAsNewProject)
        precondition(state.statusBanner == nil, "Stale save posted statusBanner into cleared workspace")

        // Stale openURLs completion after clearWorkspace must also be dropped.
        state.openURLs([project])
        precondition(state.isBusy)
        state.clearWorkspace(confirmed: true)
        try await idle()
        precondition(state.frames.isEmpty && state.thumbnails.isEmpty && state.currentProjectURL == nil && !state.hasDirtyFrames,
                     "Stale openURLs callback wrote frames into cleared workspace")

        // Stale importMarker completion after clearWorkspace must also be dropped.
        state.openURLs([extra])
        try await idle()
        state.statusBanner = nil
        state.importMarker(from: extra)
        precondition(state.isBusy)
        state.clearWorkspace(confirmed: true)
        try await idle()
        precondition(state.frames.isEmpty && state.activeTool == .browse && state.statusBanner == nil,
                     "Stale importMarker callback mutated cleared workspace")

        // P1-2: Expired/locked discard dialog omits Save Project button and offers Return to Unlock + Discard
        let unlockedCfg = AppState.discardAlertConfiguration(canWork: true, action: .quitApp)
        precondition(unlockedCfg.allowsSave && unlockedCfg.buttons == ["保存项目…", "不保存并继续", "取消"])
        let lockedQuitCfg = AppState.discardAlertConfiguration(canWork: false, action: .quitApp)
        precondition(!lockedQuitCfg.allowsSave && !lockedQuitCfg.buttons.contains("保存项目…"))
        precondition(lockedQuitCfg.buttons == ["返回解锁", "不保存并继续"])
        let lockedCloseCfg = AppState.discardAlertConfiguration(canWork: false, action: .closeWindow)
        precondition(!lockedCloseCfg.allowsSave && lockedCloseCfg.buttons == ["返回解锁", "不保存并继续"])

        // P2-1: Reference-counted busy counter & busy guards on deleteLane / clearLanes
        state.frames = try WBFileLoader.load(bytes: rotPng, fileName: "busy.png").frames
        state.activeFrameID = state.frames[0].id
        state.addLane(x0: 2, x1: 8)
        state.addLane(x0: 10, x1: 16)
        precondition(state.frames[0].lanes.count == 2)
        let firstLaneID = state.frames[0].lanes[0].id
        let b1 = state.beginBusy(label: "Task 1")
        let b2 = state.beginBusy(label: "Task 2")
        precondition(state.busyCount == 2 && state.isBusy && state.busyLabel == "Task 2")
        state.deleteLane(id: firstLaneID)
        state.clearLanes()
        precondition(state.frames[0].lanes.count == 2, "deleteLane/clearLanes mutated lanes while busy")
        state.endBusy(token: b2)
        precondition(state.busyCount == 1 && state.isBusy && state.busyLabel == "Task 1")
        state.endBusy(token: b2) // duplicate endBusy must not underflow
        precondition(state.busyCount == 1 && state.isBusy)
        state.endBusy(token: b1)
        precondition(state.busyCount == 0 && !state.isBusy && state.busyLabel.isEmpty)
        state.deleteLane(id: firstLaneID)
        precondition(state.frames[0].lanes.count == 1)
        state.clearLanes()
        precondition(state.frames[0].lanes.isEmpty)

        // P2-5: zoomAround uses original: isComparingOriginal so rotated fit-scale matches displayed original image
        let rectPng = try RasterCodec.writePNG(width: 40, height: 10, pixels: Array(repeating: 30_000, count: 400), bits: 16, markDerived: false)
        state.frames = try WBFileLoader.load(bytes: rectPng, fileName: "rect.png").frames
        state.activeFrameID = state.frames[0].id
        state.rotateRight90()
        precondition(state.activeFrame?.displayWidth == 10 && state.activeFrame?.displayHeight == 40)
        let nonSquareVP = CGSize(width: 440, height: 240)
        state.viewportSize = nonSquareVP
        state.resetViewportToFit()
        state.isComparingOriginal = true
        let origFit = state.fitScale(frame: state.frames[0], viewport: nonSquareVP, original: true)
        let rotFit = state.fitScale(frame: state.frames[0], viewport: nonSquareVP, original: false)
        precondition(abs(origFit - rotFit) > 1.0, "Expected distinct original vs rotated fitScale")
        state.zoomAround(factor: 1.5, anchor: CGPoint(x: 220, y: 120), viewportSize: nonSquareVP)
        precondition(abs(state.zoomScale - origFit * 1.5) < 1e-4, "zoomAround ignored isComparingOriginal")
        state.isComparingOriginal = false

        // P1-3 & P2-5: Non-text image actions, Undo/Redo, and saveProject resign main-window text focus
        var resignCount = 0
        state.endMainWindowTextEditing = { resignCount += 1 }
        state.toggleInvert()
        state.rotateRight90()
        state.resetRotation()
        state.applyAutoLevels()
        state.undo()
        state.redo()
        let beforeSaveResign = resignCount
        state.currentProjectURL = project
        state.mustSaveAsNewProject = false
        state.saveProject()
        try await idle()
        precondition(beforeSaveResign >= 6 && resignCount == beforeSaveResign + 1, "Text focus resignation missed an action")
        state.endMainWindowTextEditing = nil

        print("PASS: project binding, unsaved changes, mid-edit save, stale generation guard, redo, Marker reset, 360° free rotation, busy counter, compare-original zoom & batch export defaults")
    }
    #endif

    // MARK: - 1. TIFF (16-bit full range, 8-bit, WhiteIsZero, BE, Orientation, Deflate, PackBits, Predictor)

    static func testTIFFRoundTripAndVariants() throws {
        // Full 65,536 adjacent 16-bit grayscale values (256x256)
        var full16 = [UInt16](repeating: 0, count: 65_536)
        for i in 0..<65_536 { full16[i] = UInt16(i) }
        let tiff16Raw = try RasterCodec.writeTIFF(width: 256, height: 256, pixels: full16, bits: 16, markDerived: false)
        let decoded16Raw = try RasterCodec.decodeTIFF(tiff16Raw)
        precondition(decoded16Raw.count == 1 && !decoded16Raw[0].isDerived)
        precondition(decoded16Raw[0].width == 256 && decoded16Raw[0].height == 256 && decoded16Raw[0].bits == 16)
        precondition(decoded16Raw[0].pixels == full16)

        // Derived TIFF Tag 270 round-trip
        let tiff16Derived = try RasterCodec.writeTIFF(width: 256, height: 256, pixels: full16, bits: 16, markDerived: true)
        let decoded16Derived = try RasterCodec.decodeTIFF(tiff16Derived)
        precondition(decoded16Derived[0].isDerived == true, "Derived TIFF must preserve Magic WB DERIVED tag")
        precondition(decoded16Derived[0].pixels == full16)

        // 8-bit TIFF round-trip
        let gray8: [UInt16] = (0..<256).map { UInt16($0 * 257) }
        let tiff8 = try RasterCodec.writeTIFF(width: 16, height: 16, pixels: gray8, bits: 8)
        let decoded8 = try RasterCodec.decodeTIFF(tiff8)
        precondition(decoded8[0].bits == 8 && decoded8[0].pixels == gray8)

        // Big-endian, WhiteIsZero, Deflate + Horizontal Predictor 2, Orientation 6 (90° CW)
        // Original 2x3 image (rows): [10, 40], [70, 100], [130, 160] (8-bit WhiteIsZero -> BlackIsZero: 255 - v)
        var rawRows = Data()
        let srcVals: [[UInt8]] = [[10, 40], [70, 100], [130, 160]]
        for row in srcVals {
            // Predictor 2 delta per row
            rawRows.append(row[0])
            rawRows.append(row[1] &- row[0])
        }
        let deflated = try ZlibCodec.deflate(rawRows, rawDeflate: false)
        let beTiff = buildSyntheticBETIFF(
            w: 2, h: 3, bits: 8, compression: 8, photo: 0, predictor: 2, orientation: 6, strip: deflated
        )
        let decodedBE = try RasterCodec.decodeTIFF(beTiff)
        precondition(decodedBE[0].width == 3 && decodedBE[0].height == 2)
        // Orientation 6: swap(x,y) + flipX -> (x=0,y=0)->(u=0,v=0)->dx=2,dy=0
        let expected00 = UInt16((255 - 10) * 257)
        precondition(decodedBE[0].pixels[0 * 3 + 2] == expected00)

        // PackBits compressed TIFF
        let packStrip = Data([0xFE, 0x2A, 0x01, 0x10, 0x20]) // 3x 0x2A, then literal 0x10, 0x20 -> 5 bytes? wait 2x2=4 bytes: 0xFF 0x2A (2x), 0x01 0x10 0x20 (2x)
        _ = packStrip
        let pb4 = Data([0xFF, 0x2A, 0x01, 0x10, 0x20]) // 2x 0x2A + 2 literals = 4 pixels
        let pbTiff = buildSyntheticBETIFF(
            w: 2, h: 2, bits: 8, compression: 32773, photo: 1, predictor: 1, orientation: 1, strip: pb4
        )
        let decPB = try RasterCodec.decodeTIFF(pbTiff)
        let expectedPB: [UInt16] = [UInt16(0x2A * 257), UInt16(0x2A * 257), UInt16(0x10 * 257), UInt16(0x20 * 257)]
        precondition(decPB[0].pixels == expectedPB)
    }

    static func buildSyntheticBETIFF(
        w: Int, h: Int, bits: Int, compression: Int, photo: Int, predictor: Int, orientation: Int, strip: Data,
        samples: Int = 1
    ) -> Data {
        let tags: [(UInt16, UInt16, UInt32)] = [
            (256, 4, UInt32(w)),
            (257, 4, UInt32(h)),
            (258, 3, UInt32(bits)),
            (259, 3, UInt32(compression)),
            (262, 3, UInt32(photo)),
            (273, 4, UInt32(8 + 2 + 12 * 12 + 4)),
            (274, 3, UInt32(orientation)),
            (277, 3, UInt32(samples)),
            (278, 4, UInt32(h)),
            (279, 4, UInt32(strip.count)),
            (317, 3, UInt32(predictor)),
            (339, 3, 1),
        ]
        var out = Data([77, 77, 0, 42, 0, 0, 0, 8])
        func put16BE(_ v: UInt16) { out.append(UInt8(v >> 8)); out.append(UInt8(v & 0xFF)) }
        put16BE(UInt16(tags.count))
        for (id, type, val) in tags {
            put16BE(id)
            put16BE(type)
            out.appendUInt32BE(1)
            if type == 3 {
                put16BE(UInt16(val))
                put16BE(0)
            } else {
                out.appendUInt32BE(val)
            }
        }
        out.appendUInt32BE(0)
        out.append(strip)
        return out
    }

    // MARK: - 2. PNG (16-bit full precision, Window tEXt, DERIVED badge, SIMULATION reject)

    static func testPNGRoundTripAndSimulationReject() throws {
        var pixels = [UInt16](repeating: 0, count: 65_536)
        for i in 0..<65_536 { pixels[i] = UInt16(i) }
        let png16 = try RasterCodec.writePNG(width: 256, height: 256, pixels: pixels, bits: 16, windowRange: (1200, 48000))
        let dec = try RasterCodec.decodePNG(png16)
        precondition(dec.width == 256 && dec.height == 256 && dec.bits == 16)
        precondition(dec.pixels == pixels)
        precondition(dec.isDerived == true)
        precondition(dec.windowRange?.lo == 1200 && dec.windowRange?.hi == 48000)

        // Inject Magic WB SIMULATION and assert rejection
        let simPayload = Data("Description\0Magic WB SIMULATION".utf8)
        let typeData = Data("tEXt".utf8)
        var crcIn = Data()
        crcIn.append(typeData)
        crcIn.append(simPayload)
        var badPNG = Data()
        badPNG.append(png16.subdata(in: 0..<33))
        badPNG.appendUInt32BE(UInt32(simPayload.count))
        badPNG.append(crcIn)
        badPNG.appendUInt32BE(ZlibCodec.crc32(crcIn))
        badPNG.append(png16.subdata(in: 33..<png16.count))
        var rejected = false
        do { _ = try RasterCodec.decodePNG(badPNG) } catch { rejected = true }
        precondition(rejected, "Magic WB SIMULATION PNG must be rejected")
    }

    // MARK: - 3. Bio-Rad SCN / MSCN

    static func testSCNAndMSCN() throws {
        let w = 16, h = 12
        let pix: [UInt16] = (0..<(w * h)).map { UInt16($0 * 300) }
        let scn = try ExposureCodec.createDerivedSCN(
            width: w,
            height: h,
            pixels: pix,
            sourceName: "trypsin_digest_gel.tif",
            sourceHash: nil,
            sourceDerived: false,
            inverted: true,
            displayParameters: nil
        )
        let pages = try ExposureCodec.read(bytes: scn, fileName: "derived.scn")
        precondition(pages.count == 1)
        precondition(pages[0].isDerived == true)
        precondition(pages[0].displayInverted == true)
        precondition(pages[0].pixels == pix)

        // Test Bio-Rad quirk: missing trailing "--" on inner boundary & dual-channel MSCN
        let raw1 = Data([1, 0, 2, 0, 3, 0, 4, 0])
        let raw2 = Data([10, 0, 20, 0, 30, 0, 40, 0])
        let itemXML = Data("<root><channel_count>2</channel_count></root>".utf8)
        let imgXML1 = Data(#"<root><!-- <size_pix width="4" height="1"/><image zero_is="white"/> --><size_pix width="2" height="2"/><image zero_is="black"/><application value="Chemi"/></root>"#.utf8)
        let imgXML2 = Data(#"<root><size_pix width="2" height="2"/><image zero_is="white"/><application value="Colorimetric"/></root>"#.utf8)
        var mscn = Data()
        mscn.append(Data("MIME-Version: 1.0\r\nContent-Type: multipart/mixed; boundary=\"OUT\"\r\n\r\n".utf8))
        mscn.append(Data("--OUT\r\nContent-Type: text/xml\r\nContent-Description: ItemHeaderTag\r\nContent-Length: \(itemXML.count)\r\n\r\n".utf8))
        mscn.append(itemXML)
        mscn.append(Data("--OUT\r\nContent-Type: multipart/mixed; boundary=\"IN1\"\r\nContent-Description: ScanImageTag0\r\n\r\n".utf8))
        mscn.append(Data("--IN1\r\nContent-Type: application/octet-stream\r\nContent-Description: ImageData\r\nContent-Length: \(raw1.count)\r\n\r\n".utf8))
        mscn.append(raw1) // binary touches next delimiter directly!
        mscn.append(Data("--IN1\r\nContent-Type: text/xml\r\nContent-Description: ImageHeader\r\nContent-Length: \(imgXML1.count)\r\n\r\n".utf8))
        mscn.append(imgXML1)
        // Intentionally omit --IN1-- and jump straight to --OUT!
        mscn.append(Data("--OUT\r\nContent-Type: multipart/mixed; boundary=\"IN2\"\r\nContent-Description: ScanImageTag1\r\n\r\n".utf8))
        mscn.append(Data("--IN2\r\nContent-Type: application/octet-stream\r\nContent-Description: ImageData\r\nContent-Length: \(raw2.count)\r\n\r\n".utf8))
        mscn.append(raw2)
        mscn.append(Data("--IN2\r\nContent-Type: text/xml\r\nContent-Description: ImageHeader\r\nContent-Length: \(imgXML2.count)\r\n\r\n".utf8))
        mscn.append(imgXML2)
        mscn.append(Data("--IN2--\r\n--OUT--\r\n".utf8))
        let multi = try ExposureCodec.read(bytes: mscn, fileName: "dual.mscn")
        precondition(multi.count == 2)
        precondition(multi[0].label == "Chemi" && multi[0].pixels == [1, 2, 3, 4] && multi[0].displayInverted == false)
        precondition(multi[1].label == "Colorimetric" && multi[1].pixels == [10, 20, 30, 40] && multi[1].displayInverted == true)
        precondition(multi.allSatisfy { !$0.isDerived })
        let untagged = try ExposureCodec.read(bytes: Data("X-Open-WB-Derived: false\r\n".utf8) + mscn, fileName: "plain.mscn")
        precondition(untagged.allSatisfy { !$0.isDerived })
        for header in ["X-Open-WB-Derived: true", "X-Magic-WB-Derived: true", "Comment: Magic WB DERIVED"] {
            let tagged = try ExposureCodec.read(bytes: Data("\(header)\r\n".utf8) + mscn, fileName: "tagged.mscn")
            precondition(tagged.allSatisfy(\.isDerived), "Missed SCN header: \(header)")
        }
    }

    // MARK: - 4. Legacy 1SC & CLX

    static func test1SCAndCLX() throws {
        // Synthetic CLX: 36-byte header + 4x2 16-bit pixels
        var clx = Data(count: 16) // arbitrary prefix
        clx.append(Data(count: 12))
        clx.appendUInt32LE(4) // w
        clx.appendUInt32LE(2) // h
        clx.appendUInt32LE(16) // bits
        clx.append(Data(count: 8))
        clx.appendUInt32LE(16) // byte len
        let expected: [UInt16] = [100, 200, 300, 400, 500, 600, 700, 800]
        for v in expected { clx.appendUInt16LE(v) }
        let decCLX = try ExposureCodec.read(bytes: clx, fileName: "test.clx")
        precondition(decCLX.count == 1 && decCLX[0].width == 4 && decCLX[0].height == 2 && decCLX[0].pixels == expected)
        let zipped = try WBFileLoader.load(bytes: buildSimpleZip([("image.clx", clx)]), fileName: "blot.zip")
        precondition(zipped.isExperimentalCLX, "ZIP import lost the CLX warning")
        let restored = try WBFileLoader.load(bytes: WBProjectCodec.pack(frames: zipped.frames), fileName: "blot.openwb")
        precondition(restored.isExperimentalCLX && restored.frames[0].isUnmodifiedSensorSource)
        try checkTruncatedName(zipped.frames[0], ext: "clx")

        // Synthetic 1SC (2x2 16-bit bottom-up flip)
        var fsc = Data(count: 380)
        fsc[0] = 175; fsc[1] = 175
        let intel = Data("Intel Format".utf8)
        fsc.replaceSubrange(32..<(32 + intel.count), with: intel)

        // Build Block 128 (schema names + key + item)
        var b128 = Data(count: 8)
        func appendNameField(id: UInt32, str: String) {
            let bytes = Data((str + "\0").utf8)
            b128.appendUInt16LE(16)
            b128.appendUInt16LE(UInt16(8 + bytes.count))
            b128.appendUInt32LE(id)
            b128.append(bytes)
        }
        appendNameField(id: 1, str: "SCN")
        appendNameField(id: 2, str: "nxpix")
        appendNameField(id: 3, str: "nypix")
        appendNameField(id: 4, str: "bytes_per_pix")
        appendNameField(id: 5, str: "endian")

        // Key field (type 100, id 50): 4 descriptors * 36 bytes
        var keyBody = Data()
        func appendDesc(dataType: UInt16, offset: UInt32, nameID: UInt32, size: UInt32) {
            keyBody.appendUInt16LE(dataType)
            keyBody.appendUInt16LE(0)
            keyBody.appendUInt32LE(1) // count = 1
            keyBody.appendUInt32LE(offset)
            keyBody.appendUInt32LE(nameID)
            keyBody.appendUInt32LE(0)
            keyBody.appendUInt32LE(size)
            keyBody.append(Data(count: 12))
        }
        appendDesc(dataType: 4, offset: 0, nameID: 2, size: 2) // nxpix
        appendDesc(dataType: 4, offset: 2, nameID: 3, size: 2) // nypix
        appendDesc(dataType: 2, offset: 4, nameID: 4, size: 1) // bytes_per_pix
        appendDesc(dataType: 2, offset: 5, nameID: 5, size: 1) // endian
        b128.appendUInt16LE(100)
        b128.appendUInt16LE(UInt16(8 + keyBody.count))
        b128.appendUInt32LE(50)
        b128.append(keyBody)

        // Item field (type 101): 20 bytes
        var itemBody = Data(count: 20)
        itemBody.writeUInt16LE(77, at: 0) // scan payload field type
        itemBody.writeUInt32LE(50, at: 8) // key id
        itemBody.writeUInt32LE(1, at: 16) // name id "SCN"
        b128.appendUInt16LE(101)
        b128.appendUInt16LE(UInt16(8 + itemBody.count))
        b128.appendUInt32LE(60)
        b128.append(itemBody)
        b128.append(Data(count: 8)) // terminator type 0

        // Block 129 (payload)
        var b129 = Data(count: 8)
        b129.appendUInt16LE(77)
        b129.appendUInt16LE(8 + 6)
        b129.appendUInt32LE(0)
        b129.appendUInt16LE(2) // nxpix = 2
        b129.appendUInt16LE(2) // nypix = 2
        b129.append(2) // bytes_per_pix = 2
        b129.append(0) // endian = 0
        b129.append(Data(count: 8)) // terminator

        // Block 130 (pixels bottom-up: row0=[30,40], row1=[10,20] -> top-down [10,20,30,40])
        var b130 = Data()
        for v: UInt16 in [30, 40, 10, 20] { b130.appendUInt16LE(v) }

        let off128 = fsc.count
        fsc.append(b128)
        let off129 = fsc.count
        fsc.append(b129)
        let off130 = fsc.count
        fsc.append(b130)

        func writeBlockDir(slot: Int, type: UInt16, start: Int, len: Int) {
            let p = 160 + slot * 20
            fsc.writeUInt16LE(type, at: p)
            fsc.writeUInt32LE(UInt32(start), at: p + 8)
            fsc.writeUInt32LE(UInt32(len), at: p + 12)
        }
        writeBlockDir(slot: 0, type: 128, start: off128, len: b128.count)
        writeBlockDir(slot: 1, type: 129, start: off129, len: b129.count)
        writeBlockDir(slot: 2, type: 130, start: off130, len: b130.count)

        let dec1SC = try ExposureCodec.read(bytes: fsc, fileName: "gel.1sc")
        precondition(dec1SC.count == 1 && dec1SC[0].pixels == [10, 20, 30, 40])
    }

    // MARK: - 5. FCZ Read, Calibration, Derived Copy, & NoFilter Sensor Guard

    static func testFCZReadCalibrateAndDerive() throws {
        let w = 8, h = 8
        let sensorPixels: [UInt16] = (0..<(w * h)).map { UInt16(5000 + $0 * 800) }
        // True unmodified sensor PNG carries NO Magic WB DERIVED tag
        let sensorPNG = try RasterCodec.writePNG(width: w, height: h, pixels: sensorPixels, bits: 16, markDerived: false)
        let dispPixels: [UInt16] = sensorPixels.map { v in
            let t = min(1.0, max(0.0, Double(Int(v) - 5000) / 51000.0))
            let g8 = Int(floor(65535.0 * t)) >> 8
            return UInt16(g8 * 257)
        }
        let dispPNG = try RasterCodec.writePNG(width: w, height: h, pixels: dispPixels, bits: 8, markDerived: false)
        let noFilterPNG = try RasterCodec.writePNG(width: w, height: h, pixels: dispPixels, bits: 8, markDerived: false)
        let analysisXML = Data("""
        <analysis>
          <image_size><x>\(w)</x><y>\(h)</y></image_size>
          <image>
            <file_name>sensor_raw.png</file_name>
            <black>5000</black><white>56000</white><gamma>1</gamma><invert>False</invert>
          </image>
        </analysis>
        """.utf8)
        let runXML = Data("<run><image><file>sensor_raw.png</file></image></run>".utf8)
        let infoXML = Data("<info><name>BlotRun01</name></info>".utf8)

        let fczBytes = buildSimpleZip([
            ("analysis.xml", analysisXML),
            ("run.xml", runXML),
            ("info.xml", infoXML),
            ("sensor_raw.png", sensorPNG),
            ("display.png", dispPNG),
            ("FCE_NoFilter_2026-12-25_09-00-00.png", noFilterPNG),
            ("preview.png", dispPNG),
        ])

        let loaded = try WBFileLoader.load(bytes: fczBytes, fileName: "Chemi.fcz")
        precondition(loaded.frames.count == 1)
        var frame = loaded.frames[0]
        precondition(!frame.isDerived, "True sensor FCZ must not be marked derived")
        precondition(frame.isUnmodifiedSensorSource)
        precondition(frame.rawPixels == sensorPixels)
        precondition(frame.canExportDerivedFCZ)
        let displayCopy = try RasterCodec.decodePNG(WBExporter.encodeSaveCopy(frame: frame))
        let displayLUT = WBDisplayEngine.grayMap(for: frame)
        precondition(displayCopy.pixels == sensorPixels.map { displayLUT[Int($0)] }, "FCZ default window missing from copy")
        let runOnly = buildSimpleZip([("run.xml", runXML), ("sensor_raw.png", sensorPNG)])
        let mixed = buildSimpleZip([("a.fcz", fczBytes), ("b.png", dispPNG), ("c.fcz", runOnly)])
        let batch = try WBFileLoader.load(bytes: mixed, fileName: "mixed.zip").frames
        precondition(batch.map(\.canExportDerivedFCZ) == [true, false, false])
        precondition(batch[0].archive != nil && batch.allSatisfy { $0.archive === batch[0].archive })
        let project = try WBProjectCodec.pack(frames: batch)
        let restored = try WBFileLoader.load(bytes: project, fileName: "mixed.openwb").frames
        precondition(restored.map(\.canExportDerivedFCZ) == [true, false, false])
        precondition(restored.allSatisfy { $0.archive == nil })

        // First derivation: lo=8000, hi=45000, inv=true
        frame.lo = 8000
        frame.hi = 45000
        frame.displayInverted = true
        let derivedFCZ1 = try FCZCodec.deriveDisplayCopy(frame: frame)

        // Second derivation from derivedFCZ1: lo=12000, hi=40000, inv=false (tests derived.json vs derived (2).json ordering!)
        let loaded2 = try WBFileLoader.load(bytes: derivedFCZ1, fileName: "Chemi_MagicWB_DERIVED.fcz")
        var frame2 = loaded2.frames[0]
        precondition(frame2.isDerived == true)
        precondition(!frame2.isUnmodifiedSensorSource)
        precondition(frame2.lo == 8000 && frame2.hi == 45000 && frame2.displayInverted == true)
        frame2.lo = 12000
        frame2.hi = 40000
        frame2.displayInverted = false
        let derivedFCZ2 = try FCZCodec.deriveDisplayCopy(frame: frame2)

        let reloaded2 = try FCZCodec.read(bytes: derivedFCZ2)
        precondition(reloaded2.count == 1 && reloaded2[0].isDerived == true)
        precondition(reloaded2[0].pixels == sensorPixels)
        precondition(reloaded2[0].calibration?.lo == 12000 && reloaded2[0].calibration?.hi == 40000 && reloaded2[0].calibration?.inv == false,
                     "Second-generation FCZ derivation must take precedence over first generation")

        let entries = try ZipArchive.unzip(derivedFCZ2, mode: .fcz)
        let origSensor = entries.first { $0.name == "sensor_raw.png" }
        let origNoFilter = entries.first { $0.name == "FCE_NoFilter_2026-12-25_09-00-00.png" }
        precondition(origSensor?.bytes == sensorPNG, "Original sensor PNG must remain byte-for-byte untouched")
        precondition(origNoFilter?.bytes == noFilterPNG, "NoFilter sensor PNG must remain byte-for-byte untouched")

        // Derived PNG packaged as FCZ sensor must preserve isDerived == true
        let derivedSensorPNG = try RasterCodec.writePNG(width: w, height: h, pixels: sensorPixels, bits: 16, markDerived: true)
        let fczWithDerivedPNG = buildSimpleZip([
            ("analysis.xml", analysisXML),
            ("run.xml", runXML),
            ("sensor_raw.png", derivedSensorPNG),
        ])
        let decDerivedSensor = try FCZCodec.read(bytes: fczWithDerivedPNG)
        precondition(decDerivedSensor[0].isDerived == true, "FCZ containing a Magic WB DERIVED PNG must stay isDerived == true")
    }

    // MARK: - 6. ZIP Security & Lossless Bundling

    static func testZipSecurityAndBundling() throws {
        let png = try RasterCodec.writePNG(width: 4, height: 4, pixels: [UInt16](repeating: 12345, count: 16), bits: 16)
        // Windows backslash + ./ prefix must unpack and bundle cleanly
        let winZip = buildSimpleZip([(".\\sub\\blot.png", png)])
        let res = try WBFileLoader.load(bytes: winZip, fileName: "win.zip")
        precondition(res.frames.count == 1)
        let bundled = try ZipArchive.bundleResults(sourceZip: winZip, additions: [ZipAddition(name: "out.png", bytes: png)])
        let entries = try ZipArchive.unzip(bundled, mode: .general)
        precondition(entries.count == 2)

        // Traversal path must be skipped / rejected when bundling
        let evilZip = buildSimpleZip([("../evil.png", png)])
        var threw = false
        do { _ = try ZipArchive.bundleResults(sourceZip: evilZip, additions: [ZipAddition(name: "a.png", bytes: png)]) } catch { threw = true }
        precondition(threw, "Traversal path must be rejected during bundling")

        // Corrupted CRC must be rejected on unzip
        var corruptZip = winZip
        corruptZip[14] ^= 0xFF // corrupt CRC in local header
        var crcFailed = false
        do { _ = try ZipArchive.unzip(corruptZip, mode: .general) } catch { crcFailed = true }
        precondition(crcFailed, "CRC corruption must be rejected")

        // Empty ZIP, directory-only ZIP, and text-only ZIP must NEVER crash (0 entries -> clean empty / error)
        let emptyZip = buildSimpleZip([])
        let emptyEntries = try ZipArchive.unzip(emptyZip, mode: .general)
        precondition(emptyEntries.isEmpty)
        var emptyRejected = false
        do { _ = try WBFileLoader.load(bytes: emptyZip, fileName: "empty.zip") } catch { emptyRejected = true }
        precondition(emptyRejected, "Empty ZIP must throw user-facing error instead of crashing")

        let textOnlyZip = buildSimpleZip([("notes.txt", Data("hello".utf8)), ("folder/", Data())])
        let textEntries = try ZipArchive.unzip(textOnlyZip, mode: .general)
        precondition(textEntries.isEmpty)
        var textRejected = false
        do { _ = try WBFileLoader.load(bytes: textOnlyZip, fileName: "notes.zip") } catch { textRejected = true }
        precondition(textRejected, "Non-image ZIP must throw user-facing error instead of crashing")
    }

    // MARK: - 7. Display LUT Pipeline Exact Order

    static func testDisplayPipelineOrder() throws {
        let cal = WBDisplayCalibration(lo: 0, hi: 65535, gamma: 2.0, inv: false, bg: 0, round: false, rounding: nil)
        let lut = WBDisplayEngine.grayMap(lo: 0, hi: 65535, inv: true, midtone: 35, calibration: cal, useCalibration: true)
        // For i = 32768 (~0.5):
        // 1. normalize = 0.5000076
        // 2. instrument gamma^2 = 0.2500076
        // 3. invert = 0.7499924
        // 4. midtone gamma 2^(-35/70) = 2^(-0.5) = 0.7071068 -> 0.75^0.7071 = 0.8159 -> ~53470
        let v = 32768.0 / 65535.0
        let expected = UInt16((65535.0 * pow(1.0 - pow(v, 2.0), pow(2.0, -35.0 / 70.0))).rounded())
        precondition(lut[32768] == expected, "Display LUT order mismatch: got \(lut[32768]), expected \(expected)")
    }

    // MARK: - 8. Legacy .magicwb v1/v2/v3 Handling & Merge Export

    static func testLegacyProjectsAndMergeExport() throws {
        let w = 8, h = 6
        let raw: [UInt16] = (0..<(w * h)).map { UInt16($0 * 1000) }
        let page = DecodedRasterPage(width: w, height: h, pixels: raw, bits: 16, label: "")
        var frame = WBFileLoader.makeFrame(
            page: page, displayName: "Actin.tif", sourceName: "Actin.tif",
            sourceURL: nil, sourceHash: nil, container: nil, archive: nil, channelIndex: 0
        )
        frame.lanes = [WBLane(x: 1, end: 4, name: "Ctrl", sample: "WT"), WBLane(x: 4, end: 7, name: "Drug", sample: "KO")]
        frame.marker = WBFileLoader.makeMarker(from: frame, targetWidth: w, targetHeight: h)

        // Normal v2 pack & unpack
        let projData = try WBProjectCodec.pack(frames: [frame])
        let loaded = try WBProjectCodec.unpack(bytes: projData, remainingDecodedBytes: 100_000_000)
        precondition(loaded.frames.count == 1)
        precondition(!loaded.mustSaveAsNewProject)
        precondition(loaded.frames[0].lanes.count == 2 && loaded.frames[0].lanes[0].name == "Ctrl")
        precondition(loaded.frames[0].marker != nil)

        // Legacy v2 with non-null local edits must warn + force Save As new project (never silent!)
        var obj = try JSONSerialization.jsonObject(with: projData) as! [String: Any]
        var framesArr = obj["frames"] as! [[String: Any]]
        framesArr[0]["edits"] = "AAAA"
        obj["frames"] = framesArr
        let legacyEditData = try JSONSerialization.data(withJSONObject: obj)
        let resLegacyEdit = try WBProjectCodec.unpack(bytes: legacyEditData, remainingDecodedBytes: 100_000_000)
        precondition(resLegacyEdit.skippedLocalEditsCount == 1)
        precondition(resLegacyEdit.mustSaveAsNewProject == true)
        precondition(!resLegacyEdit.warnings.isEmpty)

        // Legacy v3 mixed with simulation frame
        obj["version"] = 3
        framesArr.append(["kind": "simulation", "name": "OldDraw"])
        obj["frames"] = framesArr
        let legacyV3 = try JSONSerialization.data(withJSONObject: obj)
        let resV3 = try WBProjectCodec.unpack(bytes: legacyV3, remainingDecodedBytes: 100_000_000)
        precondition(resV3.frames.count == 1 && resV3.skippedSimulationCount == 1 && resV3.mustSaveAsNewProject)

        // Pure simulation v3 must reject
        obj["frames"] = [["kind": "simulation", "name": "OnlyDraw"]]
        let pureSim = try JSONSerialization.data(withJSONObject: obj)
        var simRejected = false
        do { _ = try WBProjectCodec.unpack(bytes: pureSim, remainingDecodedBytes: 100_000_000) } catch { simRejected = true }
        precondition(simRejected, "Pure simulation project must be rejected")

        // Legacy v1 project & non-string edits object must trigger non-silent warning + mustSaveAsNewProject
        var objV1 = try JSONSerialization.jsonObject(with: projData) as! [String: Any]
        objV1["version"] = 1
        objV1.removeValue(forKey: "sources")
        var fArrV1 = objV1["frames"] as! [[String: Any]]
        fArrV1[0]["edits"] = ["legacy": true]
        objV1["frames"] = fArrV1
        let v1Data = try JSONSerialization.data(withJSONObject: objV1)
        let resV1 = try WBProjectCodec.unpack(bytes: v1Data, remainingDecodedBytes: 100_000_000)
        precondition(resV1.skippedLocalEditsCount == 1 && resV1.mustSaveAsNewProject)

        // TIFF Marker premultiplied alpha test (0%, 50%, 100% white marker over black blot)
        let blackPage = DecodedRasterPage(width: 4, height: 4, pixels: [UInt16](repeating: 0, count: 16), bits: 16, label: "")
        var blackFrame = WBFileLoader.makeFrame(
            page: blackPage, displayName: "Black.tif", sourceName: "Black.tif",
            sourceURL: nil, sourceHash: nil, container: nil, archive: nil, channelIndex: 0
        )
        blackFrame.lo = 0; blackFrame.hi = 65_535
        let whiteMarkerPixels = [UInt16](repeating: 65_535, count: 16)
        for (alphaPct, expectedRange) in [(0.0, 0...0), (50.0, 30000...35500), (100.0, 65000...65535)] {
            blackFrame.marker = WBMarker(
                name: "White.png", sourceName: "White.png", width: 4, height: 4, bits: 16,
                rawPixels: whiteMarkerPixels, lo: 0, hi: 65_535, inv: false, midtone: 0,
                calibration: nil, useCalibration: false, x: 0, y: 0, scale: 1.0,
                alpha: alphaPct, show: true, isDerived: false, sourceHash: nil
            )
            var tOpts = WBExportOptions()
            tOpts.isMerge = true
            tOpts.format = .tiff16
            tOpts.includeMarker = true
            tOpts.includeLaneBoxes = false
            tOpts.includeLaneLabels = false
            let (_, mergedTIFF) = try WBExporter.encodeSingle(frame: blackFrame, options: tOpts)
            let decM = try RasterCodec.decodeTIFF(mergedTIFF)[0]
            precondition(decM.isDerived == true)
            let centerVal = Int(decM.pixels[5])
            precondition(expectedRange.contains(centerVal), "TIFF marker alpha \(alphaPct)% got \(centerVal), expected \(expectedRange)")
        }

        // Merge PNG + Save Copy verification
        var mergeOpts = WBExportOptions()
        mergeOpts.isMerge = true
        mergeOpts.format = .png
        let (_, mergePNG) = try WBExporter.encodeSingle(frame: frame, options: mergeOpts)
        let decMerge = try RasterCodec.decodePNG(mergePNG)
        precondition(decMerge.isDerived && decMerge.width == w && decMerge.height > h)

        let copyTIFF = try WBExporter.encodeSaveCopy(frame: frame)
        let decCopy = try RasterCodec.decodeTIFF(copyTIFF)
        precondition(decCopy[0].isDerived && decCopy[0].width == w && decCopy[0].height == h && decCopy[0].bits == 16)
    }

    // MARK: - 9. Original grayscale vs converted pixels, including project and TIFF round trips

    static func testSourceClassification() throws {
        let raw = try RasterCodec.writeTIFF(width: 1, height: 1, pixels: [1234], bits: 16, markDerived: false)
        let gray = try RasterCodec.writePNG(width: 1, height: 1, pixels: [1234], bits: 16, markDerived: false)
        let eight = try RasterCodec.writePNG(width: 1, height: 1, pixels: [257], bits: 8, markDerived: false)
        let rgb = buildSyntheticBETIFF(
            w: 1, h: 1, bits: 16, compression: 1, photo: 2, predictor: 1, orientation: 1,
            strip: Data([255, 255, 0, 0, 0, 0]), samples: 3
        )
        let marked = try RasterCodec.writeTIFF(width: 1, height: 1, pixels: [1234], bits: 16)
        let whiteZero = buildSyntheticBETIFF(
            w: 1, h: 1, bits: 16, compression: 1, photo: 0, predictor: 1, orientation: 1, strip: Data([0, 1])
        )
        var transparent = gray
        let chunk = Data("tRNS".utf8) + Data([0x04, 0xD2])
        var trns = Data()
        trns.appendUInt32BE(2)
        trns.append(chunk)
        trns.appendUInt32BE(ZlibCodec.crc32(chunk))
        transparent.insert(contentsOf: trns, at: 33)
        let zip = buildSimpleZip([
            ("raw.tif", raw), ("gray.png", gray), ("eight.png", eight), ("rgb.tif", rgb), ("derived.tif", marked),
            ("inverse.tif", whiteZero), ("transparent.png", transparent)
        ])
        let imported = try WBFileLoader.load(bytes: zip, fileName: "samples.zip").frames
        let project = try WBProjectCodec.pack(frames: imported)
        let reopened = try WBFileLoader.load(bytes: project, fileName: "samples.openwb").frames
        var opts = WBExportOptions()
        opts.format = .rawTIFF16
        for frames in [imported, reopened] {
            precondition(frames.count == 7)
            for f in frames {
                let original = ["raw.tif", "gray.png"].contains(f.name)
                precondition(f.isUnmodifiedSensorSource == original, "Wrong original label for \(f.name)")
                let export = try WBExporter.encodeSingle(frame: f, options: opts)
                let decoded = try WBFileLoader.load(bytes: export.data, fileName: export.fileName).frames[0]
                precondition(decoded.rawPixels == f.rawPixels)
                precondition(decoded.isDerived == !original && decoded.isUnmodifiedSensorSource == original,
                             "Wrong TIFF provenance after exporting \(f.name)")
            }
        }

        var old = try JSONSerialization.jsonObject(with: project) as! [String: Any]
        var oldFrames = old["frames"] as! [[String: Any]]
        for index in oldFrames.indices { oldFrames[index].removeValue(forKey: "nativeGray16") }
        old["frames"] = oldFrames
        let legacy = try WBFileLoader.load(bytes: JSONSerialization.data(withJSONObject: old), fileName: "legacy.openwb")
        precondition(legacy.frames.allSatisfy { !$0.isUnmodifiedSensorSource })
        precondition(legacy.frames.map(\.rawPixels) == imported.map(\.rawPixels))
    }

    // MARK: - 10. Display copies in external viewers and camera orientation

    static func testDisplayCopiesAndOrientation() throws {
        for (bits, pixels) in [(16, [500, 2000, 3500] as [UInt16]), (8, [2570, 5140, 7710])] {
            // Exercise a saved 8-bit display window and a computed 16-bit window.
            let png = try RasterCodec.writePNG(
                width: 3, height: 1, pixels: pixels, bits: bits,
                windowRange: bits == 8 ? (2570, 7710) : nil, markDerived: false
            )
            var f = try WBFileLoader.load(bytes: png, fileName: "dark.png").frames[0]
            let copy = try RasterCodec.decodePNG(WBExporter.encodeSaveCopy(frame: f))
            let expected: [UInt16] = [0, bits == 16 ? 32768 : 32896, 65535]
            precondition(copy.bits == bits && copy.isDerived && copy.pixels == expected, "Display copy missed initial \(bits)-bit window")
            precondition(copy.windowRange?.lo == 0 && copy.windowRange?.hi == 65535, "Copy would be stretched twice")
            precondition(f.rawPixels == pixels)
            f.lo = 0
            f.hi = 65535
            let identity = try RasterCodec.decodePNG(WBExporter.encodeSaveCopy(frame: f))
            precondition(identity.pixels == pixels)
        }

        let image = WBDisplayEngine.renderCGImage(width: 3, height: 2, pixels: [0, 1, 2, 3, 4, 5],
                                                  screen: [0, 50, 100, 150, 200, 250])!
        func jpeg(_ orientation: Int) throws -> DecodedRasterPage {
            let data = NSMutableData()
            let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
            let props: [CFString: Any] = [kCGImagePropertyOrientation: orientation, kCGImageDestinationLossyCompressionQuality: 1.0]
            CGImageDestinationAddImage(dest, image, props as CFDictionary)
            precondition(CGImageDestinationFinalize(dest))
            return try RasterCodec.decodeBitmap(data as Data)
        }
        let storage = try jpeg(1).pixels
        precondition(Set(storage).count == 6)
        let orders = [
            [0, 1, 2, 3, 4, 5], [2, 1, 0, 5, 4, 3], [5, 4, 3, 2, 1, 0], [3, 4, 5, 0, 1, 2],
            [0, 3, 1, 4, 2, 5], [3, 0, 4, 1, 5, 2], [5, 2, 4, 1, 3, 0], [2, 5, 1, 4, 0, 3]
        ]
        for (index, order) in orders.enumerated() {
            let orientation = index + 1
            let page = try jpeg(orientation)
            precondition(page.width == (orientation < 5 ? 3 : 2) && page.height == (orientation < 5 ? 2 : 3),
                         "Incorrect JPEG dimensions for orientation \(orientation)")
            precondition(page.pixels == order.map { storage[$0] }, "Incorrect JPEG pixels for orientation \(orientation)")
            for bits in [8, 16] {
                let values = bits == 8 ? [0, 257, 514, 771, 1028, 1285] as [UInt16] : [1, 43, 279, 512, 4511, 65432]
                var png = try RasterCodec.writePNG(width: 3, height: 2, pixels: values, bits: bits, markDerived: false)
                let o = UInt8(orientation)
                let le: [UInt8] = [73,73,42,0,8,0,0,0,1,0,18,1,3,0,1,0,0,0,o,0,0,0,0,0,0,0]
                let be: [UInt8] = [77,77,0,42,0,0,0,8,0,1,1,18,0,3,0,0,0,1,0,o,0,0,0,0,0,0]
                let body = Data("eXIf".utf8) + Data(bits == 8 ? le : be)
                var chunk = Data()
                chunk.appendUInt32BE(26)
                chunk.append(body)
                chunk.appendUInt32BE(ZlibCodec.crc32(body))
                png.insert(contentsOf: chunk, at: bits == 8 ? 33 : png.count - 12)
                let decoded = try RasterCodec.decodePNG(png)
                precondition(decoded.width == page.width && decoded.height == page.height)
                precondition(decoded.pixels == order.map { values[$0] }, "Incorrect \(bits)-bit PNG orientation \(orientation)")
            }
        }
    }

    // MARK: - 11. Undo/redo snapshots of one Marker share a single immutable pixel buffer

    static func testMarkerHistoryBudget() throws {
        let png = try RasterCodec.writePNG(width: 4, height: 4, pixels: Array(repeating: 1000, count: 16))
        var f = try WBFileLoader.load(bytes: png, fileName: "blot.png").frames[0]
        func newMarker() throws -> WBMarker {
            let source = try WBFileLoader.load(bytes: png, fileName: "marker.png").frames[0]
            return WBFileLoader.makeMarker(from: source, targetWidth: 4, targetHeight: 4)
        }
        f.marker = try newMarker()
        for _ in 0..<50 {
            f.past.append(f.snapshot())
            f.marker?.x += 1
        }
        precondition(WBFileLoader.workspaceBytes([f]) == 64)
        f.marker = nil
        f.future = f.past
        f.past = []
        precondition(WBFileLoader.workspaceBytes([f]) == 64)
        f.marker = try newMarker()
        precondition(WBFileLoader.workspaceBytes([f]) == 96)
    }

    // MARK: - Helper: Minimal Uncompressed ZIP Builder for Synthetic Tests

    static func checkTruncatedName(_ frame: WBFrame, ext: String) throws {
        var root = try JSONSerialization.jsonObject(with: WBProjectCodec.pack(frames: [frame])) as! [String: Any]
        var sources = root["sources"] as! [[String: Any]]
        var rows = root["frames"] as! [[String: Any]]
        rows[0].removeValue(forKey: "fczPath")
        rows[0].removeValue(forKey: "fczGraySHA256")
        for base in (252...255).map({ String(repeating: "a", count: $0) }) + [String(repeating: "a", count: 252) + ".v1"] {
            let name = String((base + "." + ext).prefix(255))
            rows[0]["source"] = name
            root["frames"] = rows
            sources[0]["name"] = name
            root["sources"] = sources
            let old = try WBFileLoader.load(bytes: JSONSerialization.data(withJSONObject: root), fileName: "old.openwb")
            let reopened = try WBFileLoader.load(bytes: WBProjectCodec.pack(frames: old.frames), fileName: "new.openwb")
            precondition(reopened.frames[0].container?.fileExtension == ext && reopened.frames[0].rawPixels == frame.rawPixels)
        }
    }

    static func testProjectSourceNames() throws {
        let scn = try ExposureCodec.createDerivedSCN(
            width: 2, height: 1, pixels: [13, 81], sourceName: "a.tif", sourceHash: nil,
            sourceDerived: false, inverted: false, displayParameters: nil
        )
        let long = String(repeating: "a", count: 252) + ".scn"
        let chinese = String(repeating: "曝光", count: 120) + ".scn"
        let zip = buildSimpleZip([(long, scn), (chinese, scn)])
        let batch = try WBFileLoader.load(bytes: zip, fileName: "long.zip")
        let project = try WBProjectCodec.pack(frames: batch.frames)
        let frames = try WBFileLoader.load(bytes: project, fileName: "long.openwb").frames
        precondition(frames.count == 2)
        for f in frames {
            precondition(f.container?.fileExtension == "scn" && f.sourceName.utf8.count <= 255 && f.rawPixels == [13, 81])
            precondition(WBExporter.suggestedSaveCopyName(for: f).name.utf8.count <= 255)
        }
        var root = try JSONSerialization.jsonObject(with: project) as! [String: Any]
        var sources = root["sources"] as! [[String: Any]]
        sources[0]["name"] = String(long.prefix(255))
        root["sources"] = sources
        let prior = try WBFileLoader.load(bytes: JSONSerialization.data(withJSONObject: root), fileName: "old.openwb")
        precondition(prior.frames[0].container?.fileExtension == "scn" && prior.frames[0].rawPixels == [13, 81])
        precondition(WBFileLoader.cleanLeaf("a." + String(repeating: "z", count: 300)).utf8.count <= 255)
        precondition((try? WBProjectCodec.pack(frames: [frames[0], frames[0]])) == nil)
    }

    static func testFCZIndexSelection() throws {
        let raw = try RasterCodec.writePNG(width: 2, height: 1, pixels: [50000, 4000], bits: 16, markDerived: false)
        let backup = try RasterCodec.writePNG(width: 2, height: 1, pixels: [100, 200], bits: 16, markDerived: false)
        func index(_ name: String) -> Data {
            Data("""
            <analysis><!-- <image_size><x>9</x></image_size><image><file>old.png</file></image> -->
            <Image><!-- <file_name>old.png</file_name><black>10</black> -->
            <File_Name>\(name)</File_Name><black>30</black><white>50000</white><gamma>1</gamma><invert>False</invert>
            </Image></analysis>
            """.utf8)
        }
        let root = [("analysis.xml", index("sensor.png")), ("sensor.png", raw)]
        let other = [("backup/analysis.xml", index("sensor.png")), ("backup/sensor.png", backup)]
        for order in [root + other, other + root] {
            let f = try WBFileLoader.load(bytes: buildSimpleZip(order), fileName: "order.fcz").frames
            precondition(f.count == 1 && f[0].rawPixels == [50000, 4000] && f[0].lo == 30 && f[0].canExportDerivedFCZ)
        }
        let sub = try FCZCodec.read(bytes: buildSimpleZip([
            ("run/analysis.xml", index(#".\raw\A&amp;B.png"#)), ("run/raw/A&B.png", raw)
        ]))
        precondition(sub.count == 1 && sub[0].pixels == [50000, 4000] && !sub[0].canExportDerivedFCZ)
        let invalid = [
            other + [("B/run.xml", index("sensor.png")), ("B/sensor.png", raw)],
            [("analysis.xml", index("raw/sensor.png")), ("backup/sensor.png", backup)],
            [("analysis.xml", Data("<analysis/>".utf8)), ("display.png", raw), ("dark.png", backup)],
            [("analysis.xml", index("Open WB/OWB-view-x.png")), ("Open WB/OWB-view-x.png", raw)],
            [("analysis.xml", index("sensor.png</File_Name><File_Name>old.png")), ("sensor.png", raw), ("old.png", backup)]
        ]
        for entries in invalid {
            precondition((try? FCZCodec.read(bytes: buildSimpleZip(entries))) == nil, "Ambiguous or unindexed exposure accepted")
        }
        var frame = try WBFileLoader.load(bytes: buildSimpleZip(root), fileName: "image.fcz").frames[0]
        frame.lo = 200
        frame.midtone = 10
        let derived = try FCZCodec.deriveDisplayCopy(frame: frame)
        let entries = try ZipArchive.unzip(derived, mode: .fcz)
        let xml = String(decoding: entries.first { $0.name == "analysis.xml" }!.bytes, as: UTF8.self)
        precondition(xml.contains("<black>10</black>") && xml.contains("<black>0</black>") && xml.contains("OWB-view-"))
        let wrapped = buildSimpleZip(entries.map { ("outer/" + $0.path, $0.bytes) })
        let reopened = try FCZCodec.read(bytes: wrapped)
        precondition(reopened.count == 1 && reopened[0].pixels == frame.rawPixels && reopened[0].isDerived)
        precondition(reopened[0].calibration?.lo == 200 && reopened[0].calibration?.bg == 10 && !reopened[0].canExportDerivedFCZ)
    }

    static func testFCZProjectIdentity() throws {
        let a = try RasterCodec.writePNG(width: 2, height: 1, pixels: [100, 200], markDerived: false)
        let b = try RasterCodec.writePNG(width: 2, height: 1, pixels: [50000, 4000], markDerived: false)
        let image = "<image><file_name>sensor.png</file_name></image>"
        let index = Data("<analysis>\(image)</analysis>".utf8)
        let root = [("analysis.xml", index), ("sensor.png", b)]
        let backup = [("backup/analysis.xml", index), ("backup/sensor.png", a)]
        let comment = Data("<analysis><!--<image><file>prior.png</file></image>-->\(image)</analysis>".utf8)
        let commented = [("analysis.xml", comment), ("sensor.png", b), ("prior.png", a)]
        let nested = Data(#"<analysis><image><file_name>.\raw\A&amp;B.png</file_name></image></analysis>"#.utf8)
        let single = [("run/analysis.xml", nested), ("run/raw/A&B.png", b)]
        let verified = try FCZCodec.read(bytes: buildSimpleZip(single), verifyLegacyChannels: true)
        precondition(verified[0].pixels == [50000, 4000])
        let collision = buildSimpleZip(single + [("raw/A&B.png", a)])
        precondition((try? FCZCodec.read(bytes: collision, verifyLegacyChannels: true)) == nil)
        let gamma = Data("""
        <analysis><image><file>sensor.png</file><black>0</black><white>65535</white>
        <!-- <gamma>3</gamma> --><gamma>1</gamma></image></analysis>
        """.utf8)
        let src = buildSimpleZip([("analysis.xml", gamma), ("sensor.png", b)])
        let frames = try WBFileLoader.load(bytes: src, fileName: "gamma.fcz").frames
        let saved = try WBProjectCodec.pack(frames: frames)
        var legacy = try JSONSerialization.jsonObject(with: saved) as! [String: Any]
        var oldRows = legacy["frames"] as! [[String: Any]]
        oldRows[0].removeValue(forKey: "fczPath")
        oldRows[0].removeValue(forKey: "fczGraySHA256")
        legacy["frames"] = oldRows
        let warned = try WBFileLoader.load(bytes: JSONSerialization.data(withJSONObject: legacy), fileName: "gamma.openwb")
        precondition(warned.mustSaveAsNewProject && !warned.warnings.isEmpty && warned.frames[0].calibration?.gamma == 1)
        let current = try WBFileLoader.load(bytes: saved, fileName: "new.openwb")
        precondition(!current.mustSaveAsNewProject && current.warnings.isEmpty)
        for (entries, compatible) in [(root + backup, true), (backup + root, false), (commented, false)] {
            var f = try WBFileLoader.load(bytes: buildSimpleZip(entries), fileName: "gel.fcz").frames[0]
            f.lanes = [WBLane(x: 0, end: 1, name: "control")]
            let project = try WBProjectCodec.pack(frames: [f])
            let reopened = try WBFileLoader.load(bytes: project, fileName: "new.openwb").frames[0]
            precondition(reopened.rawPixels == [50000, 4000] && reopened.lanes.first?.name == "control")
            var obj = try JSONSerialization.jsonObject(with: project) as! [String: Any]
            var rows = obj["frames"] as! [[String: Any]]
            for key in ["fczPath", "fczGraySHA256", "sourceHash"] {
                var changed = rows
                changed[0][key] = "mismatch"
                obj["frames"] = changed
                let altered = try JSONSerialization.data(withJSONObject: obj)
                precondition((try? WBFileLoader.load(bytes: altered, fileName: "bad.openwb")) == nil)
            }
            rows[0].removeValue(forKey: "fczPath")
            rows[0].removeValue(forKey: "fczGraySHA256")
            obj["frames"] = rows
            let old = try JSONSerialization.data(withJSONObject: obj)
            let migrated = try? WBFileLoader.load(bytes: old, fileName: "legacy.openwb")
            precondition((migrated != nil) == compatible, "Legacy FCZ assigned a lane to the wrong exposure")
            if compatible { try checkTruncatedName(f, ext: "fcz") }
        }
    }

    static func testFCZPresentationPaths() throws {
        let sensor = try RasterCodec.writePNG(width: 2, height: 1, pixels: [0, 65535], markDerived: false)
        let preview = try RasterCodec.writePNG(width: 2, height: 1, pixels: [0, 65535], bits: 8, markDerived: false)
        let analysis = Data("""
        <analysis><image><file_name>sensor.png</file_name><black>0</black>
        <white>65535</white><gamma>1</gamma><invert>False</invert></image></analysis>
        """.utf8)
        let run = Data("<run><image><file>sensor.png</file></image></run>".utf8)
        let names = ["preview.png", "preview1.png", "Preview-2.PNG", "preview_3.png"]
        for prefix in ["./", ".\\", "././"] {
            let entries = [("analysis.xml", analysis), ("run.xml", run), ("sensor.png", sensor),
                           ("previewRaw.png", preview)] + names.map { ($0, preview) }
            let src = buildSimpleZip(entries.map { (prefix + $0.0, $0.1) })
            var f = try WBFileLoader.load(bytes: src, fileName: "test.fcz").frames[0]
            precondition(f.canExportDerivedFCZ)
            f.displayInverted = true
            let copy = try FCZCodec.deriveDisplayCopy(frame: f)
            let files = try ZipArchive.unzip(copy, mode: .fcz)
            for name in names {
                let pixels = try RasterCodec.decodePNG(files.first { $0.path == name }!.bytes).pixels
                precondition(pixels == [65535, 0], "Stale FCZ preview \(name)")
            }
            for (name, bytes) in [("run.xml", run), ("sensor.png", sensor), ("previewRaw.png", preview)] {
                precondition(files.first { $0.path == name }?.bytes == bytes)
            }
        }
    }

    static func wideMarkerFrame() throws -> WBFrame {
        let base = try RasterCodec.writePNG(width: 32, height: 6000, pixels: Array(repeating: 100, count: 32 * 6000))
        let wide = try RasterCodec.writePNG(width: 4096, height: 1, pixels: Array(repeating: 200, count: 4096))
        var f = try WBFileLoader.load(bytes: base, fileName: "base.png").frames[0]
        let m = try WBFileLoader.load(bytes: wide, fileName: "wide.png").frames[0]
        f.marker = WBFileLoader.makeMarker(from: m, targetWidth: f.width, targetHeight: f.height)
        return f
    }

    static func testMarkerPersistence() throws {
        var f = try wideMarkerFrame()
        var m = f.marker!
        precondition(abs(m.x) <= 1e7 && abs(2 * m.x + Double(m.width) * m.scale - Double(f.width)) < 0.0001)
        m.calibration = WBDisplayCalibration(lo: 5000, hi: 56000, gamma: 1, inv: false, bg: 0,
                                             round: false, rounding: Array(repeating: 25, count: 65536))
        m.lo = 10000
        m.hi = 20000
        m.useCalibration = true
        f.marker = m
        let reopened = try WBFileLoader.load(bytes: WBProjectCodec.pack(frames: [f]), fileName: "test.openwb").frames[0]
        precondition(reopened.marker?.calibration == m.calibration && reopened.marker?.lo == m.lo && reopened.marker?.hi == m.hi)
        precondition(WBDisplayEngine.renderMarker(m)?.dataProvider?.data as Data? ==
                     WBDisplayEngine.renderMarker(reopened.marker!)?.dataProvider?.data as Data?)
    }

    static func testBakedDisplayAndHiddenMarkers() throws {
        let src = try RasterCodec.writeTIFF(width: 2, height: 2, pixels: [500, 1000, 1500, 2000])
        var f = try WBFileLoader.load(bytes: src, fileName: "dark.tif").frames[0]
        f.lo = 0
        f.hi = 5000
        func screen(_ frame: WBFrame) -> [UInt8] {
            let map = WBDisplayEngine.screenMap(for: frame, grayMap: WBDisplayEngine.grayMap(for: frame))
            return frame.rawPixels.map { map[Int($0)] }
        }
        let expected = screen(f)
        precondition(expected == [26, 51, 77, 102])
        // Only the provenance tag changes length. Preserve the binary payload and MIME framing.
        func magicSCN(_ data: Data) -> Data {
            var old = data
            let tag = Data("OpenWBProvenance".utf8)
            let legacy = Data("MagicWBProvenance".utf8)
            let header = Data("Content-Description: ItemHeaderTag".utf8)
            let end = old.range(of: header)!.lowerBound
            let start = old.range(of: Data("Content-Length: ".utf8), options: .backwards, in: 0..<end)!.upperBound
            let len = Int(String(decoding: old[start..<(end - 2)], as: UTF8.self))!
            while let range = old.range(of: tag) { old.replaceSubrange(range, with: legacy) }
            old.replaceSubrange(start..<(end - 2), with: String(len + 2).utf8)
            return old
        }
        for baked in [false, true] {
            let options = WBExportOptions(format: .derivedSCN, bakeDisplayIntoSCN: baked)
            let legacy = magicSCN(try WBExporter.encodeSingle(frame: f, options: options).data)
            let frame = try WBFileLoader.load(bytes: legacy, fileName: "old.scn").frames[0]
            precondition(baked ? screen(frame) == expected : frame.initialDisplay == f.initialDisplay)
        }
        let copy = try WBFileLoader.load(bytes: WBExporter.encodeSaveCopy(frame: f), fileName: "copy.tif").frames[0]
        precondition(screen(copy) == expected)
        let project = try WBProjectCodec.pack(frames: [copy])
        let restored = try WBFileLoader.load(bytes: project, fileName: "copy.openwb").frames[0]
        precondition(restored.initialDisplay == copy.initialDisplay && screen(restored) == expected)
        for format in [WBExportFormat.tiff8, .tiff16, .derivedSCN, .rawTIFF16] {
            var opts = WBExportOptions(format: format)
            opts.bakeDisplayIntoSCN = format == .derivedSCN
            let out = try WBExporter.encodeSingle(frame: f, options: opts)
            let reopened = try WBFileLoader.load(bytes: out.data, fileName: out.fileName).frames[0]
            if format == .rawTIFF16 {
                precondition(reopened.isDerived && reopened.rawPixels == f.rawPixels && reopened.initialDisplay == f.initialDisplay)
            } else {
                precondition(screen(reopened) == expected && reopened.lo == 0 && reopened.hi == 65535)
            }
        }
        let plain = try WBExporter.encodeSingle(frame: f, options: WBExportOptions(format: .derivedSCN))
        let unbaked = try WBFileLoader.load(bytes: plain.data, fileName: plain.fileName).frames[0]
        precondition(unbaked.initialDisplay == f.initialDisplay && unbaked.rawPixels == f.rawPixels)
        let white = try RasterCodec.writePNG(width: 2, height: 2, pixels: Array(repeating: 65535, count: 4))
        let marker = try WBFileLoader.load(bytes: white, fileName: "marker.png").frames[0]
        f.marker = WBFileLoader.makeMarker(from: marker, targetWidth: 2, targetHeight: 2)
        for format in [WBExportFormat.png, .tiff8, .tiff16] {
            let opts = WBExportOptions(format: format, isMerge: true, bundleIntoSourceZIP: true)
            for visible in [false, true] {
                f.marker?.show = visible
                let out = try WBExporter.encodeSingle(frame: f, options: opts)
                let result = try WBFileLoader.load(bytes: out.data, fileName: out.fileName).frames[0]
                precondition((screen(result) == expected) == !visible)
            }
        }
    }

    static func testBundleLimits() throws {
        let png = try RasterCodec.writePNG(width: 1, height: 1, pixels: [30000])
        let item = ZipAddition(name: "result.png", bytes: png)
        let pair = buildSimpleZip([("a.png", png), ("b.png", png)])
        let partial = try WBFileLoader.load(bytes: pair, fileName: "pair.zip", remainingDecodedBytes: pair.count + 2)
        precondition(partial.frames.count == 1 && partial.frames[0].archive?.needsFullRecount == true)
        let recounted = try ZipArchive.bundleResults(sourceZip: pair, additions: [item], importedSource: partial.frames[0].archive)
        let complete = try WBFileLoader.load(bytes: recounted, fileName: "recounted.zip")
        precondition(complete.frames.count == 3 && complete.warnings.isEmpty)
        precondition(ZipArchive.bundleLimitMessage(sourceFiles: 128, results: 128) == nil)
        precondition(ZipArchive.bundleLimitMessage(sourceFiles: 129, results: 129) != nil)
        let source = buildSimpleZip((0..<511).map { ("\($0).png", png) } + [("readme.txt", Data())])
        let atLimit = try ZipArchive.bundleResults(sourceZip: source, additions: [item])
        let loaded = try ZipArchive.unzip(atLimit)
        precondition(loaded.count == 512)
        precondition((try? ZipArchive.bundleResults(sourceZip: atLimit, additions: [item])) == nil)

        // Four small multi-channel files can already fill the entire workspace.
        func planes(_ count: Int) -> Data {
            var plane = Data(count: 12)
            for n: UInt32 in [1, 1, 16, 0, 0, 2] { plane.appendUInt32LE(n) }
            plane.appendUInt16LE(123)
            return (0..<count).reduce(into: Data()) { data, _ in data.append(plane) }
        }
        let full = planes(128)
        for n in [127, 128] {
            let zip = buildSimpleZip([("1.clx", full), ("2.clx", full), ("3.clx", full), ("4.clx", planes(n))])
            let original = try WBFileLoader.load(bytes: zip, fileName: "many.zip").frames[0].archive!
            precondition(original.entryCount == 4 && original.frameCount == 384 + n)
            precondition((original.bundleLimitMessage(results: 1) != nil) == (n == 128))
            if n == 128 {
                precondition((try? ZipArchive.bundleResults(sourceZip: zip, additions: [item])) == nil)
                precondition((try? ZipArchive.bundleResults(sourceZip: zip, additions: [item], importedSource: original)) == nil)
            } else {
                let output = try ZipArchive.bundleResults(sourceZip: zip, additions: [item], importedSource: original)
                let back = try WBFileLoader.load(bytes: output, fileName: "result.zip")
                precondition(back.warnings.isEmpty && back.frames.count == 512 && back.frames.last?.rawPixels == [30000])
            }
        }
    }

    // MARK: - 19. Distribution-Adaptive Level Scale & Histogram Alignment

    static func testAdaptiveLevelScaleAndHistogram() throws {
        func verifyScaleInvariants(_ scale: WBLevelScale, label: String) {
            precondition(scale.levels.count == WBLevelScale.stepCount + 1, "\(label): wrong knot count")
            precondition(scale.levels.first == 0.0 && scale.levels.last == 65_535.0, "\(label): bad endpoints")
            for i in 0..<WBLevelScale.stepCount {
                precondition(scale.levels[i + 1] > scale.levels[i], "\(label): non-monotonic at \(i)")
            }
            precondition(scale.position(for: 0) == 0.0 && scale.position(for: 65_535) == 1.0, "\(label): bad pos endpoints")
            precondition(scale.level(for: 0.0) == 0 && scale.level(for: 1.0) == 65_535, "\(label): bad level endpoints")
            for v in 0...65_535 {
                let p = scale.position(for: v)
                precondition(p >= 0.0 && p <= 1.0, "\(label): pos out of range at \(v)")
                precondition(scale.level(for: p) == v, "\(label): round-trip drift at \(v) -> \(scale.level(for: p))")
            }
        }

        // 1. Dark low-exposure 16-bit WB concentrated in 0...1160 with sparse bright tail
        var darkPixels: [UInt16] = []
        darkPixels.reserveCapacity(100_000)
        for i in 0..<80_000 { darkPixels.append(UInt16(80 + (i % 180))) } // 80% background in 80...259
        for i in 0..<19_500 { darkPixels.append(UInt16(260 + (i % 901))) } // 19.5% bands in 260...1160
        for i in 0..<490 { darkPixels.append(UInt16(1161 + (i * 5))) } // 0.49% strong peaks in 1161...3606
        for _ in 0..<10 { darkPixels.append(65_535) } // hot pixels
        let darkDist = WBDisplayEngine.computeDistribution(darkPixels, bits: 16)
        verifyScaleInvariants(darkDist.scale, label: "dark-16bit")
        let darkHiPos = darkDist.scale.position(for: 1160)
        // Must give the dense 0...1160 signal majority of slider travel instead of linear 1.77%
        precondition(darkHiPos > 0.55 && darkHiPos < 0.90, "Expected dark 1160 in 55%...90%, got \(darkHiPos)")
        // Empty tail above 5000 must be compressed to the right while remaining reachable
        let tailPos = darkDist.scale.position(for: 5000)
        precondition(tailPos > darkHiPos && tailPos < 0.96, "Expected sparse tail compressed, got \(tailPos)")
        let peakBin = Int(darkDist.scale.position(for: 160) * 128.0)
        let emptyBin = Int(darkDist.scale.position(for: 20_000) * 128.0)
        precondition(darkDist.bins.count == 128 && darkDist.bins[peakBin] > 0 && darkDist.bins[emptyBin] < darkDist.bins[peakBin] * 0.05)

        // 2. Black-bordered WB (40% literally 0) must NOT create a dead zone at 0 -> 1
        var borderPixels = [UInt16](repeating: 0, count: 40_000)
        for i in 0..<50_000 { borderPixels.append(UInt16(180 + (i % 200))) }
        for i in 0..<10_000 { borderPixels.append(UInt16(380 + (i % 1600))) }
        let borderDist = WBDisplayEngine.computeDistribution(borderPixels, bits: 16)
        verifyScaleInvariants(borderDist.scale, label: "black-border")
        precondition(borderDist.scale.position(for: 1) < 0.01, "Black border created dead zone at 0->1")
        precondition(borderDist.scale.position(for: 1160) > 0.50, "Bordered blot signal not expanded")

        // 3. Uniform 8-bit image stays essentially linear
        var uniform8: [UInt16] = []
        uniform8.reserveCapacity(256 * 64)
        for k in 0..<256 {
            for _ in 0..<64 { uniform8.append(UInt16(k * 257)) }
        }
        let u8Dist = WBDisplayEngine.computeDistribution(uniform8, bits: 8)
        verifyScaleInvariants(u8Dist.scale, label: "uniform-8bit")
        precondition(abs(u8Dist.scale.position(for: 32_768) - 0.5) < 0.02, "Uniform 8-bit drifted from linear")

        // 4. Dark 8-bit image (0...30 out of 255) expands smoothly with no barcode gaps in histogram
        var dark8: [UInt16] = []
        for k in 3...12 { dark8.append(contentsOf: repeatElement(UInt16(k * 257), count: 2000)) }
        for k in 13...30 { dark8.append(contentsOf: repeatElement(UInt16(k * 257), count: 300)) }
        let d8Dist = WBDisplayEngine.computeDistribution(dark8, bits: 8)
        verifyScaleInvariants(d8Dist.scale, label: "dark-8bit")
        precondition(d8Dist.scale.position(for: 30 * 257) > 0.70, "Dark 8-bit signal not expanded")
        // Verify contiguous non-zero histogram bars across the occupied range (no 8-bit comb artifacts)
        let occStart = Int(d8Dist.scale.position(for: 3 * 257) * 128.0) + 1
        let occEnd = Int(d8Dist.scale.position(for: 30 * 257) * 128.0) - 1
        precondition(occEnd > occStart + 20)
        for b in occStart...occEnd {
            precondition(d8Dist.bins[b] > 0, "8-bit histogram gap at adaptive bin \(b)")
        }

        // 5. Degenerate distributions: solid single value (no cross-bin double counting), empty, and 2-pixel adjacent image
        let solidDist = WBDisplayEngine.computeDistribution([UInt16](repeating: 511, count: 1000), bits: 16)
        precondition(solidDist.scale == .linear, "Solid image must fall back to linear scale")
        verifyScaleInvariants(solidDist.scale, label: "solid")
        precondition(solidDist.bins[0] > 0 && solidDist.bins[1] == 0, "Solid 511 double-counted into bin 1")

        let emptyDist = WBDisplayEngine.computeDistribution([], bits: 16)
        precondition(emptyDist.scale == .linear, "Empty pixels must fall back to linear scale")
        verifyScaleInvariants(emptyDist.scale, label: "empty")

        let adjDist = WBDisplayEngine.computeDistribution([100, 101], bits: 16)
        verifyScaleInvariants(adjDist.scale, label: "adjacent-2px")
    }

    // MARK: - 20. Non-Destructive 360° Free Rotation (Lossless 90°, Full-Circle Arbitrary Angles, Border Fill, Project & Exports)

    static func testNonDestructiveRotationAndExports() throws {
        // 0. Angle normalization & exact-quarter-turn classification across full 360°
        precondition(WBDisplayEngine.normalizeRotation(0.0) == 0.0)
        precondition(WBDisplayEngine.normalizeRotation(-0.02) == 0.0)
        precondition(WBDisplayEngine.normalizeRotation(0.1) == 0.1, "0.1° must not be snapped away")
        precondition(WBDisplayEngine.normalizeRotation(-0.1) == -0.1, "-0.1° must not be snapped away")
        precondition(WBDisplayEngine.normalizeRotation(360.0) == 0.0)
        precondition(WBDisplayEngine.normalizeRotation(-360.0) == 0.0)
        precondition(WBDisplayEngine.normalizeRotation(270.0) == -90.0)
        precondition(WBDisplayEngine.normalizeRotation(-270.0) == 90.0)
        precondition(WBDisplayEngine.normalizeRotation(185.3) == -174.7)
        precondition(WBDisplayEngine.normalizeRotation(-185.3) == 174.7)
        precondition(WBDisplayEngine.normalizeRotation(180.0) == 180.0)
        precondition(WBDisplayEngine.normalizeRotation(-180.0) == -180.0)
        precondition(WBDisplayEngine.exactQuarterTurns(for: 0.0) == 0)
        precondition(WBDisplayEngine.exactQuarterTurns(for: 90.0) == 1)
        precondition(WBDisplayEngine.exactQuarterTurns(for: 180.0) == 2)
        precondition(WBDisplayEngine.exactQuarterTurns(for: -180.0) == 2)
        precondition(WBDisplayEngine.exactQuarterTurns(for: -90.0) == 3)
        precondition(WBDisplayEngine.exactQuarterTurns(for: 127.6) == nil)
        precondition(WBDisplayEngine.exactQuarterTurns(for: -0.1) == nil)

        // 0b. Oversized rotated bounding box detection (P0-1)
        precondition(WBDisplayEngine.validatedRotatedSize(width: 16_384, height: 512, rotationDegrees: 30.0) == nil)
        let wide90 = WBDisplayEngine.validatedRotatedSize(width: 16_384, height: 512, rotationDegrees: 90.0)
        precondition(wide90?.width == 512 && wide90?.height == 16_384)

        // 1. Exact 90° CW / 180° / -180° / -90° lossless permutation on 3x2 grid:
        // [A=100, B=200, C=300]
        // [D=400, E=500, F=600]
        let src: [UInt16] = [100, 200, 300, 400, 500, 600]
        let r90 = WBDisplayEngine.rotatedRawPixels(width: 3, height: 2, pixels: src, rotationDegrees: 90, borderFill: 0)
        precondition(r90.width == 2 && r90.height == 3 && r90.pixels == [400, 100, 500, 200, 600, 300], "90° CW mismatch: \(r90.pixels)")
        let r180 = WBDisplayEngine.rotatedRawPixels(width: 3, height: 2, pixels: src, rotationDegrees: 180, borderFill: 0)
        let rNeg180 = WBDisplayEngine.rotatedRawPixels(width: 3, height: 2, pixels: src, rotationDegrees: -180, borderFill: 0)
        precondition(r180.width == 3 && r180.height == 2 && r180.pixels == [600, 500, 400, 300, 200, 100], "180° mismatch")
        precondition(rNeg180.pixels == r180.pixels, "-180° and +180° must match")
        let r270 = WBDisplayEngine.rotatedRawPixels(width: 3, height: 2, pixels: src, rotationDegrees: -90, borderFill: 0)
        precondition(r270.width == 2 && r270.height == 3 && r270.pixels == [300, 600, 200, 500, 100, 400], "-90° CW mismatch")

        // Verify sourceCoordinate matches lossless permutation at every pixel
        for dy in 0..<r90.height {
            for dx in 0..<r90.width {
                let sc = WBDisplayEngine.sourceCoordinate(displayX: dx, displayY: dy, width: 3, height: 2, rotationDegrees: 90)!
                precondition(src[sc.y * 3 + sc.x] == r90.pixels[dy * r90.width + dx])
            }
        }

        // 2. Arbitrary full-circle free rotation with border-median fill and wrap-around equivalence
        let w = 24, h = 16
        var blot = [UInt16](repeating: 58_000, count: w * h)
        for y in 7...8 {
            for x in 6..<18 { blot[y * w + x] = 8_000 } // centered 2 px dark protein band symmetric around srcCy = 7.5
        }
        let median = WBDisplayEngine.computeBorderMedian(width: w, height: h, pixels: blot)
        precondition(median == 58_000, "Border median mismatch: \(median)")

        let rot127 = WBDisplayEngine.rotatedRawPixels(width: w, height: h, pixels: blot, rotationDegrees: 127.6, borderFill: median)
        let rotWrap = WBDisplayEngine.rotatedRawPixels(width: w, height: h, pixels: blot, rotationDegrees: -232.4, borderFill: median)
        precondition(rot127.width == rotWrap.width && rot127.height == rotWrap.height)
        precondition(rot127.pixels == rotWrap.pixels, "127.6° and -232.4° must produce identical pixels")
        // Exposed corner must match border median seamlessly (not 0 or 65535)
        precondition(rot127.pixels[0] == 58_000, "Exposed corner did not use border median fill")
        precondition(WBDisplayEngine.sourceCoordinate(displayX: 0, displayY: 0, width: w, height: h, rotationDegrees: 127.6) == nil)
        // Center band pixel must stay dark and map back inside the band via sourceCoordinate
        let cx = rot127.width / 2
        let cy = rot127.height / 2
        precondition(rot127.pixels[cy * rot127.width + cx] < 35_000, "Center band lost after arbitrary rotation")
        let mappedCenter = WBDisplayEngine.sourceCoordinate(displayX: cx, displayY: cy, width: w, height: h, rotationDegrees: 127.6)!
        precondition(blot[mappedCenter.y * w + mappedCenter.x] == 8_000, "sourceCoordinate missed center band at 127.6°")

        // 3. Project persistence (.openwb rotDeg + legacy rot90/rotFine compatibility), Save Copy, TIFF16, PNG Merge, SCN, and untouched Raw TIFF16
        let page = DecodedRasterPage(width: w, height: h, pixels: blot, bits: 16, label: "")
        var frame = WBFileLoader.makeFrame(
            page: page, displayName: "Actin.tif", sourceName: "Actin.tif",
            sourceURL: nil, sourceHash: nil, container: nil, archive: nil, channelIndex: 0
        )
        frame.lo = 0
        frame.hi = 65_535
        frame.rotationDegrees = 127.6
        precondition(frame.totalRotationDegrees == 127.6 && !frame.isLosslessRotation)
        let rotLane = WBLane(x: 2, end: Double(frame.displayWidth - 2), name: "L1", sample: "WT")
        frame.lanes = [rotLane]

        // Pack & unpack project preserves rawPixels untouched + arbitrary free rotation + lanes + v4 version
        frame.laneAnchor = WBLaneAnchor(width: w, lanes: [WBLane(id: rotLane.id, x: 4, end: 20, name: "L1", sample: "WT")])
        let proj = try WBProjectCodec.pack(frames: [frame])
        let projJSON = try JSONSerialization.jsonObject(with: proj) as! [String: Any]
        precondition((projJSON["version"] as? Int) == 4, "Rotated project must use version 4")
        let unpacked = try WBProjectCodec.unpack(bytes: proj, remainingDecodedBytes: 50_000_000).frames[0]
        precondition(unpacked.width == w && unpacked.height == h && unpacked.rawPixels == blot)
        precondition(unpacked.rotationDegrees == 127.6)
        precondition(unpacked.displayWidth == frame.displayWidth && unpacked.displayHeight == frame.displayHeight)
        precondition(unpacked.lanes.count == 1 && unpacked.lanes[0].name == "L1")
        precondition(unpacked.laneAnchor?.width == w && unpacked.laneAnchor?.lanes.first?.x == 4)

        // P2-5: Signed -180° survives project pack/unpack without jumping to +180°
        var neg180Frame = frame
        neg180Frame.rotationDegrees = -180.0
        neg180Frame.lanes = []
        neg180Frame.laneAnchor = nil
        let neg180Unpacked = try WBProjectCodec.unpack(bytes: try WBProjectCodec.pack(frames: [neg180Frame]), remainingDecodedBytes: 50_000_000).frames[0]
        precondition(neg180Unpacked.rotationDegrees == -180.0, "Signed -180° drifted to \(neg180Unpacked.rotationDegrees)")

        // P1-1: Unrotated project stays version 2 for backward compatibility
        var plainFrame = frame
        plainFrame.rotationDegrees = 0.0
        plainFrame.lanes = []
        plainFrame.laneAnchor = nil
        let plainJSON = try JSONSerialization.jsonObject(with: try WBProjectCodec.pack(frames: [plainFrame])) as! [String: Any]
        precondition((plainJSON["version"] as? Int) == 2, "Unrotated project should remain version 2")

        // Backward compatibility: unpack legacy rot90 + rotFine fields, and reject fractional/boolean JSON (P2-6)
        if var root = try JSONSerialization.jsonObject(with: proj) as? [String: Any],
           var rawFrames = root["frames"] as? [[String: Any]], !rawFrames.isEmpty {
            rawFrames[0].removeValue(forKey: "rotDeg")
            rawFrames[0].removeValue(forKey: "laneAnchor")
            rawFrames[0]["rot90"] = 1
            rawFrames[0]["rotFine"] = 5.5
            rawFrames[0]["lanes"] = []
            root["version"] = 2
            root["frames"] = rawFrames
            let legacyProj = try JSONSerialization.data(withJSONObject: root)
            let legacyUnpacked = try WBProjectCodec.unpack(bytes: legacyProj, remainingDecodedBytes: 50_000_000).frames[0]
            precondition(legacyUnpacked.rotationDegrees == 95.5, "Legacy rot90/rotFine failed to unpack: \(legacyUnpacked.rotationDegrees)")

            rawFrames[0]["rot90"] = 1.9
            root["frames"] = rawFrames
            var rejectedFrac = false
            do { _ = try WBProjectCodec.unpack(bytes: try JSONSerialization.data(withJSONObject: root), remainingDecodedBytes: 50_000_000) } catch { rejectedFrac = true }
            precondition(rejectedFrac, "Fractional rot90=1.9 must be rejected")

            rawFrames[0]["rot90"] = 1
            rawFrames[0]["lo"] = true
            root["frames"] = rawFrames
            var rejectedBool = false
            do { _ = try WBProjectCodec.unpack(bytes: try JSONSerialization.data(withJSONObject: root), remainingDecodedBytes: 50_000_000) } catch { rejectedBool = true }
            precondition(rejectedBool, "Boolean numeric field lo=true must be rejected")
        }

        // P2-4: Rotated thumbnail matches rotated aspect ratio (vertical when wide blot rotated 90°)
        let rectPage = DecodedRasterPage(width: 40, height: 10, pixels: [UInt16](repeating: 30_000, count: 400), bits: 16, label: "")
        var rectFrame = WBFileLoader.makeFrame(
            page: rectPage, displayName: "rect.tif", sourceName: "rect.tif",
            sourceURL: nil, sourceHash: nil, container: nil, archive: nil, channelIndex: 0
        )
        rectFrame.rotationDegrees = 90.0
        let thumb90 = WBDisplayEngine.renderThumbnail(rectFrame, maxSide: 96)!
        precondition(thumb90.height > thumb90.width, "Rotated 90° thumbnail kept unrotated landscape ratio")

        // P1-5: ZIP resident archive bytes must be counted in workspaceBytes and enforced against budget
        let tinyPNG = try RasterCodec.writePNG(width: 2, height: 2, pixels: [100, 200, 300, 400], bits: 16, markDerived: false)
        let bigPad = Data(repeating: 0x41, count: 2 * 1024 * 1024)
        let paddedZip = buildSimpleZip([("blot.png", tinyPNG), ("notes.bin", bigPad)])
        let loadedZip = try WBFileLoader.load(bytes: paddedZip, fileName: "padded.zip")
        precondition(WBFileLoader.workspaceBytes(loadedZip.frames) >= paddedZip.count, "ZIP raw bytes omitted from workspaceBytes")
        var rejectedZipBudget = false
        do { _ = try WBFileLoader.load(bytes: paddedZip, fileName: "padded.zip", remainingDecodedBytes: paddedZip.count - 1) } catch { rejectedZipBudget = true }
        precondition(rejectedZipBudget, "Oversized ZIP bypassed remainingDecodedBytes budget")

        // P1-2: Legacy FCZ project with EXIF Orientation 2 must fail closed instead of silently mirroring under old lanes
        let pngOri2 = injectPNGExifOrientation(tinyPNG, orientation: 2)
        let fczRunXML = Data("<run><image><file>raw.png</file></image></run>".utf8)
        let fczAnalysisXML = Data("<analysis><image_size><x>2</x><y>2</y></image_size><image><file_name>raw.png</file_name><black>0</black><white>65535</white><gamma>1</gamma><invert>False</invert></image></analysis>".utf8)
        let fczOri2 = buildSimpleZip([("raw.png", pngOri2), ("run.xml", fczRunXML), ("analysis.xml", fczAnalysisXML)])
        let directFCZ = try FCZCodec.read(bytes: fczOri2, verifyLegacyChannels: false)
        precondition(directFCZ.count == 1 && directFCZ[0].pixels == [200, 100, 400, 300], "Direct FCZ EXIF orientation 2 failed")
        var legacyOriRejected = false
        do { _ = try FCZCodec.read(bytes: fczOri2, verifyLegacyChannels: true) } catch { legacyOriRejected = true }
        precondition(legacyOriRejected, "Legacy FCZ project with EXIF orientation 2 must fail closed")

        // Preview bundle returns rotated image, unrotated base image, and border fill byte
        let bundle = WBDisplayEngine.renderFramePreviewBundle(frame, includeUnrotated: true)
        precondition(bundle.image?.width == frame.displayWidth && bundle.image?.height == frame.displayHeight)
        precondition(bundle.unrotated?.width == w && bundle.unrotated?.height == h)

        // Save Copy exports rotated dimensions
        let copyBytes = try WBExporter.encodeSaveCopy(frame: frame)
        let copyDecoded = try RasterCodec.decodeTIFF(copyBytes)[0]
        precondition(copyDecoded.width == frame.displayWidth && copyDecoded.height == frame.displayHeight)
        precondition(copyDecoded.isDerived)

        // Merge PNG, TIFF8, & TIFF16 export rotated dimensions + footer
        var mergeOpts = WBExportOptions()
        mergeOpts.isMerge = true
        mergeOpts.format = .png
        let (_, mergePNG) = try WBExporter.encodeSingle(frame: frame, options: mergeOpts)
        let decPNG = try RasterCodec.decodePNG(mergePNG)
        precondition(decPNG.width == frame.displayWidth && decPNG.height > frame.displayHeight)

        mergeOpts.format = .tiff8
        let (_, mergeTiff8) = try WBExporter.encodeSingle(frame: frame, options: mergeOpts)
        let decTiff8 = try RasterCodec.decodeTIFF(mergeTiff8)[0]
        precondition(decTiff8.width == frame.displayWidth && decTiff8.height > frame.displayHeight)

        mergeOpts.format = .tiff16
        let (_, mergeTiff) = try WBExporter.encodeSingle(frame: frame, options: mergeOpts)
        let decTiff = try RasterCodec.decodeTIFF(mergeTiff)[0]
        precondition(decTiff.width == frame.displayWidth && decTiff.height > frame.displayHeight)

        // Derived SCN exports rotated dimensions + records rotation & version in provenance
        var scnOpts = WBExportOptions()
        scnOpts.format = .derivedSCN
        let (_, scnBytes) = try WBExporter.encodeSingle(frame: frame, options: scnOpts)
        let decSCN = try ExposureCodec.read(bytes: scnBytes, fileName: "rot.scn")[0]
        precondition(decSCN.width == frame.displayWidth && decSCN.height == frame.displayHeight)
        let scnText = String(decoding: scnBytes, as: UTF8.self)
        precondition(scnText.contains("\"bilinear16\"") && scnText.contains("127.6") && scnText.contains(WBAppVersion.current))

        // Raw 16-bit TIFF keeps original unrotated sensor pixels untouched
        var rawOpts = WBExportOptions()
        rawOpts.format = .rawTIFF16
        let (_, rawTiff) = try WBExporter.encodeSingle(frame: frame, options: rawOpts)
        let decRaw = try RasterCodec.decodeTIFF(rawTiff)[0]
        precondition(decRaw.width == w && decRaw.height == h && decRaw.pixels == blot)

        // renderFrame(original: true) returns original unrotated size; renderFrame(original: false) returns rotated size
        let origCG = WBDisplayEngine.renderFrame(frame, original: true)!
        let rotCG = WBDisplayEngine.renderFrame(frame, original: false)!
        precondition(origCG.width == w && origCG.height == h)
        precondition(rotCG.width == frame.displayWidth && rotCG.height == frame.displayHeight)
    }

    // MARK: - 21. Dual-Model Audit Regressions (WB-01..WB-08)

    static func testDualModelAuditRegressions() throws {
        // WB-01: Lane UUIDs and laneAnchor UUIDs/rotation survive .openwb pack/unpack without detaching.
        let lane1 = WBLane(x: 10, end: 30, name: "Ctrl", sample: "WT")
        let lane2 = WBLane(x: 40, end: 70, name: "KO", sample: "Mut")
        let page = DecodedRasterPage(width: 100, height: 40, pixels: [UInt16](repeating: 20_000, count: 4000), bits: 16, label: "")
        var frame = WBFileLoader.makeFrame(
            page: page, displayName: "lanes.tif", sourceName: "lanes.tif",
            sourceURL: nil, sourceHash: nil, container: nil, archive: nil, channelIndex: 0
        )
        frame.rotationDegrees = 15.0
        frame.laneAnchor = WBLaneAnchor(width: 100, lanes: [lane1, lane2], rotationDegrees: 0.0)
        frame.lanes = WBDisplayEngine.projectLanes([lane1, lane2], fromWidth: 100, toWidth: frame.displayWidth, fromRotation: 0.0, toRotation: 15.0)
        let packed = try WBProjectCodec.pack(frames: [frame])
        let reopened = try WBProjectCodec.unpack(bytes: packed, remainingDecodedBytes: 50_000_000).frames[0]
        precondition(reopened.lanes.map(\.id) == [lane1.id, lane2.id], "WB-01: lane UUIDs did not round-trip")
        precondition(reopened.laneAnchor?.lanes.map(\.id) == [lane1.id, lane2.id], "WB-01: laneAnchor UUIDs did not round-trip")
        precondition(reopened.laneAnchor?.rotationDegrees == 0.0)

        // WB-01 R2: Legacy project where laneAnchor has extra deleted lane must discard stale anchor instead of resurrecting deleted lane.
        do {
            var legacyObj = try JSONSerialization.jsonObject(with: packed) as! [String: Any]
            var legacyFrames = legacyObj["frames"] as! [[String: Any]]
            var lArr = legacyFrames[0]["lanes"] as! [[String: Any]]
            for i in lArr.indices { lArr[i].removeValue(forKey: "id") }
            lArr.removeLast() // Only lane1 remains
            legacyFrames[0]["lanes"] = lArr
            var anchor = legacyFrames[0]["laneAnchor"] as! [String: Any]
            var aLanes = anchor["lanes"] as! [[String: Any]]
            for i in aLanes.indices { aLanes[i].removeValue(forKey: "id") }
            anchor["lanes"] = aLanes // Still has 2 lanes
            legacyFrames[0]["laneAnchor"] = anchor
            legacyObj["frames"] = legacyFrames
            let legacyReopened = try WBProjectCodec.unpack(
                bytes: try JSONSerialization.data(withJSONObject: legacyObj),
                remainingDecodedBytes: 50_000_000
            ).frames[0]
            precondition(legacyReopened.lanes.count == 1 && legacyReopened.laneAnchor == nil,
                         "WB-01 R2: stale legacy laneAnchor could resurrect deleted lane")
        }

        // WB-02: Exact 180° flip and non-90° + 180° (e.g. 5° -> 185°) mirror lane horizontal coordinates & reverse lane order.
        let mirrored = WBDisplayEngine.projectLanes([lane1, lane2], fromWidth: 100, toWidth: 100, fromRotation: 0.0, toRotation: 180.0)
        precondition(mirrored.count == 2)
        precondition(mirrored[0].id == lane2.id && mirrored[0].x == 30 && mirrored[0].end == 60, "WB-02: lane2 mirror mismatch")
        precondition(mirrored[1].id == lane1.id && mirrored[1].x == 70 && mirrored[1].end == 90, "WB-02: lane1 mirror mismatch")
        let flipped185 = WBDisplayEngine.projectLanes([lane1], fromWidth: 100, toWidth: 104, fromRotation: 0.0, toRotation: -175.0)
        precondition(flipped185.count == 1 && flipped185[0].x == 72 && flipped185[0].end == 92,
                     "WB-02 R2: 5° + 180° flip failed to mirror lane (got \(flipped185.first?.x ?? -1))")

        // WB-03: Non-FCZ .openwb rejects mismatched/missing/non-string sourceHash, boolean channel, and swapped channels.
        var clx = Data(count: 16)
        func appendCLXPlane(_ px: UInt16) {
            clx.append(Data(count: 12))
            clx.appendUInt32LE(2); clx.appendUInt32LE(1); clx.appendUInt32LE(16)
            clx.append(Data(count: 8)); clx.appendUInt32LE(4)
            clx.appendUInt16LE(px); clx.appendUInt16LE(px)
        }
        appendCLXPlane(100); appendCLXPlane(500)
        let multiFrames = try WBFileLoader.load(bytes: clx, fileName: "dual.clx").frames
        precondition(multiFrames.count == 2)
        let multiProj = try WBProjectCodec.pack(frames: multiFrames)
        var multiObj = try JSONSerialization.jsonObject(with: multiProj) as! [String: Any]
        var rows = multiObj["frames"] as! [[String: Any]]
        rows[0]["sourceHash"] = "0000000000000000"
        multiObj["frames"] = rows
        precondition((try? WBFileLoader.load(bytes: JSONSerialization.data(withJSONObject: multiObj), fileName: "badhash.openwb")) == nil, "WB-03: mismatched sourceHash accepted")
        rows = (try JSONSerialization.jsonObject(with: multiProj) as! [String: Any])["frames"] as! [[String: Any]]
        rows[0].removeValue(forKey: "sourceHash")
        multiObj["frames"] = rows
        precondition((try? WBFileLoader.load(bytes: JSONSerialization.data(withJSONObject: multiObj), fileName: "missinghash.openwb")) == nil, "WB-03 R2: missing sourceHash accepted")
        rows = (try JSONSerialization.jsonObject(with: multiProj) as! [String: Any])["frames"] as! [[String: Any]]
        rows[0]["sourceHash"] = 12345
        multiObj["frames"] = rows
        precondition((try? WBFileLoader.load(bytes: JSONSerialization.data(withJSONObject: multiObj), fileName: "wrongtypehash.openwb")) == nil, "WB-03 R2: non-string sourceHash accepted")
        rows = (try JSONSerialization.jsonObject(with: multiProj) as! [String: Any])["frames"] as! [[String: Any]]
        rows[0]["channel"] = true
        multiObj["frames"] = rows
        precondition((try? WBFileLoader.load(bytes: JSONSerialization.data(withJSONObject: multiObj), fileName: "boolchan.openwb")) == nil, "WB-03 R2: boolean channel accepted")
        rows = (try JSONSerialization.jsonObject(with: multiProj) as! [String: Any])["frames"] as! [[String: Any]]
        rows[0]["channel"] = 1
        rows[1]["channel"] = 0
        multiObj["frames"] = rows
        precondition((try? WBFileLoader.load(bytes: JSONSerialization.data(withJSONObject: multiObj), fileName: "swapped.openwb")) == nil, "WB-03 R2: swapped equal-size CLX channels accepted")
        rows = (try JSONSerialization.jsonObject(with: multiProj) as! [String: Any])["frames"] as! [[String: Any]]
        rows[0].removeValue(forKey: "channel")
        multiObj["frames"] = rows
        precondition((try? WBFileLoader.load(bytes: JSONSerialization.data(withJSONObject: multiObj), fileName: "nochan.openwb")) == nil, "WB-03: missing channel accepted on multi-channel non-FCZ")

        // WB-04: TIFF strip overlapping IFD table AND overlapping strips within a page are rejected.
        var badTIFF = buildSyntheticBETIFF(w: 2, h: 2, bits: 8, compression: 1, photo: 1, predictor: 1, orientation: 1, strip: Data([1, 2, 3, 4]))
        let stripOffPos = 8 + 2 + 5 * 12 + 8
        badTIFF[stripOffPos] = 0; badTIFF[stripOffPos + 1] = 0; badTIFF[stripOffPos + 2] = 0; badTIFF[stripOffPos + 3] = 12
        precondition((try? RasterCodec.decodeTIFF(badTIFF)) == nil, "WB-04: TIFF strip overlapping IFD table was accepted")
        do {
            // Two strips pointing to the same pixel offset (101, 202 duplicated) must be rejected.
            var dupStrip = Data([0x4D, 0x4D, 0x00, 0x2A, 0x00, 0x00, 0x00, 0x08])
            // 8 tags: 256(w=2), 257(h=2), 258(bits=8), 259(comp=1), 262(photo=1), 273(stripOffsets=2xLONG), 278(rowsPerStrip=1), 279(stripByteCounts=2xLONG)
            let ifdLen = 2 + 8 * 12 + 4
            let offsetsPos = 8 + ifdLen
            let countsPos = offsetsPos + 8
            let pixelPos = countsPos + 8
            func addU16BE(_ v: UInt16) { dupStrip.append(UInt8(v >> 8)); dupStrip.append(UInt8(v & 0xFF)) }
            addU16BE(8)
            func addTag(_ t: UInt16, _ ty: UInt16, _ cnt: UInt32, _ val: UInt32) {
                addU16BE(t); addU16BE(ty); dupStrip.appendUInt32BE(cnt); dupStrip.appendUInt32BE(val)
            }
            addTag(256, 4, 1, 2); addTag(257, 4, 1, 2); addTag(258, 3, 1, 8 << 16); addTag(259, 3, 1, 1 << 16)
            addTag(262, 3, 1, 1 << 16); addTag(273, 4, 2, UInt32(offsetsPos)); addTag(278, 4, 1, 1); addTag(279, 4, 2, UInt32(countsPos))
            dupStrip.appendUInt32BE(0)
            dupStrip.appendUInt32BE(UInt32(pixelPos)); dupStrip.appendUInt32BE(UInt32(pixelPos))
            dupStrip.appendUInt32BE(2); dupStrip.appendUInt32BE(2)
            dupStrip.append(Data([101, 202]))
            precondition((try? RasterCodec.decodeTIFF(dupStrip)) == nil, "WB-04 R2: overlapping TIFF strips were accepted")
        }

        // WB-05: Derived SCN whose pixel data was tampered (even if Content-Description: ItemHeaderTag was renamed) is rejected.
        let scnOrig = try ExposureCodec.createDerivedSCN(
            width: 2, height: 2, pixels: [100, 120, 140, 160], sourceName: "blot.tif",
            sourceHash: nil, sourceDerived: false, inverted: false,
            displayParameters: (black: 0, white: 5000, midtone: 0, inverted: false)
        )
        var tamperedSCN = scnOrig
        let needle = Data([100, 0, 120, 0, 140, 0, 160, 0])
        let range = tamperedSCN.range(of: needle)!
        tamperedSCN.replaceSubrange(range, with: Data([101, 0, 120, 0, 140, 0, 160, 0]))
        precondition((try? ExposureCodec.read(bytes: tamperedSCN, fileName: "tampered.scn")) == nil, "WB-05: tampered derived SCN pixel payload was accepted")
        if let descRange = tamperedSCN.range(of: Data("ItemHeaderTag".utf8)) {
            var renamedDescSCN = tamperedSCN
            renamedDescSCN.replaceSubrange(descRange, with: Data("CustomHeaderX".utf8))
            precondition((try? ExposureCodec.read(bytes: renamedDescSCN, fileName: "renamed.scn")) == nil,
                         "WB-05 R2: renaming ItemHeaderTag bypassed OpenWBProvenance pixel verification")
        }

        // WB-06: Case-insensitive & >4096-byte TIFF derived descriptions stay derived; simulation TIFFs are rejected.
        func makeTIFFWithDescription(_ desc: String) -> Data {
            let descBytes = Data((desc + "\0").utf8)
            var tiff = Data([0x4D, 0x4D, 0x00, 0x2A, 0x00, 0x00, 0x00, 0x08])
            let tagCount: UInt16 = 9
            let ifdEnd = 8 + 2 + Int(tagCount) * 12 + 4
            let descOffset = ifdEnd
            let pixelOffset = descOffset + descBytes.count
            func addU16(_ v: UInt16) { tiff.append(UInt8(v >> 8)); tiff.append(UInt8(v & 0xFF)) }
            func addTag(_ t: UInt16, _ ty: UInt16, _ cnt: UInt32, _ val: UInt32) {
                addU16(t); addU16(ty); tiff.appendUInt32BE(cnt); tiff.appendUInt32BE(val)
            }
            addU16(tagCount)
            addTag(256, 4, 1, 1); addTag(257, 4, 1, 1); addTag(258, 3, 1, 16 << 16); addTag(259, 3, 1, 1 << 16)
            addTag(262, 3, 1, 1 << 16); addTag(270, 2, UInt32(descBytes.count), UInt32(descOffset))
            addTag(273, 4, 1, UInt32(pixelOffset)); addTag(278, 4, 1, 1); addTag(279, 4, 1, 2)
            tiff.appendUInt32BE(0)
            tiff.append(descBytes)
            addU16(42)
            return tiff
        }
        let lowerDerived = try WBFileLoader.load(bytes: makeTIFFWithDescription("Open WB derived"), fileName: "lower.tif").frames[0]
        precondition(lowerDerived.isDerived && !lowerDerived.isUnmodifiedSensorSource, "WB-06: mixed-case derived TIFF lost derived flag")
        let longDesc = String(repeating: "A", count: 65_537) + " Open WB DERIVED"
        let longDerived = try WBFileLoader.load(bytes: makeTIFFWithDescription(longDesc), fileName: "long.tif").frames[0]
        precondition(longDerived.isDerived && !longDerived.isUnmodifiedSensorSource, "WB-06: >4096-byte derived TIFF lost derived flag")
        precondition((try? RasterCodec.decodeTIFF(makeTIFFWithDescription("Magic WB SIMULATION"))) == nil, "WB-06: Magic WB SIMULATION TIFF accepted")
        precondition((try? RasterCodec.decodeTIFF(makeTIFFWithDescription("Open WB SIMULATION"))) == nil, "WB-06: Open WB SIMULATION TIFF accepted")

        // WB-07: Tampered inline .openwb gray pixels fail SHA-256 verification; stripped graySHA256 loses native sensor provenance.
        do {
            let raw16 = try RasterCodec.writeTIFF(width: 2, height: 1, pixels: [42, 84], bits: 16, markDerived: false)
            let rawFrame = try WBFileLoader.load(bytes: raw16, fileName: "sensor.tif").frames[0]
            precondition(rawFrame.isUnmodifiedSensorSource)
            let proj = try WBProjectCodec.pack(frames: [rawFrame])
            var obj = try JSONSerialization.jsonObject(with: proj) as! [String: Any]
            var fArr = obj["frames"] as! [[String: Any]]
            let tamperedBytes = Data([101, 0, 84, 0])
            fArr[0]["gray"] = tamperedBytes.base64EncodedString()
            obj["frames"] = fArr
            precondition((try? WBFileLoader.load(bytes: JSONSerialization.data(withJSONObject: obj), fileName: "tampered.openwb")) == nil,
                         "WB-07: tampered inline gray pixels passed verification")
            fArr[0].removeValue(forKey: "graySHA256")
            obj["frames"] = fArr
            let stripped = try WBFileLoader.load(bytes: JSONSerialization.data(withJSONObject: obj), fileName: "stripped.openwb").frames[0]
            precondition(!stripped.isUnmodifiedSensorSource, "WB-07: stripped graySHA256 still claimed unmodified sensor source")
        }

        // WB-08: Narrow 20x1 blot rotated 90°, saved, reopened, and rotated back preserves laneAnchor.
        do {
            let narrowTIFF = try RasterCodec.writeTIFF(width: 20, height: 1, pixels: [UInt16](repeating: 1000, count: 20), bits: 16, markDerived: false)
            var narrow = try WBFileLoader.load(bytes: narrowTIFF, fileName: "narrow.tif").frames[0]
            let lane = WBLane(x: 4, end: 16, name: "L1", sample: "S1")
            narrow.lanes = [lane]
            narrow.laneAnchor = WBLaneAnchor(width: 20, lanes: [lane], rotationDegrees: 0.0)
            narrow.rotationDegrees = 90.0
            narrow.lanes = WBDisplayEngine.projectLanes([lane], fromWidth: 20, toWidth: narrow.displayWidth, fromRotation: 0.0, toRotation: 90.0)
            precondition(narrow.lanes.isEmpty)
            let saved = try WBProjectCodec.pack(frames: [narrow])
            let reopenedNarrow = try WBProjectCodec.unpack(bytes: saved, remainingDecodedBytes: 50_000_000).frames[0]
            precondition(reopenedNarrow.laneAnchor?.lanes.count == 1, "WB-08: valid clipped laneAnchor was discarded on reopen")
            let restoredLanes = WBDisplayEngine.projectLanes(
                reopenedNarrow.laneAnchor!.lanes,
                fromWidth: reopenedNarrow.laneAnchor!.width,
                toWidth: 20,
                fromRotation: reopenedNarrow.laneAnchor!.rotationDegrees,
                toRotation: 0.0
            )
            precondition(restoredLanes.count == 1 && restoredLanes[0].x == 4 && restoredLanes[0].end == 16,
                         "WB-08: narrow blot lane failed to recover after 90° save/reopen/unrotate")
        }

        // WB-09: Odd-width 100x10 rotated 5° (width 101) + 180° mirrors [21, 31] exactly to [70, 80].
        do {
            let l = WBLane(x: 20, end: 30, name: "A", sample: "")
            let rot5 = WBDisplayEngine.projectLanes([l], fromWidth: 100, toWidth: 101, fromRotation: 0.0, toRotation: 5.0)
            let rot185 = WBDisplayEngine.projectLanes([l], fromWidth: 100, toWidth: 101, fromRotation: 0.0, toRotation: -175.0)
            precondition(rot5.count == 1 && rot5[0].x == 21 && rot5[0].end == 31, "WB-09: 5° lane mismatch")
            precondition(rot185.count == 1 && rot185[0].x == 70 && rot185[0].end == 80,
                         "WB-09: odd-width 180° mirror drifted (got [\(rot185.first?.x ?? -1), \(rot185.first?.end ?? -1)])")
        }

        // WB-10: Duplicate explicit lane UUIDs in .openwb are rejected.
        do {
            let dupID = UUID().uuidString
            var dupObj = try JSONSerialization.jsonObject(with: packed) as! [String: Any]
            var dupFrames = dupObj["frames"] as! [[String: Any]]
            var dupLanes = dupFrames[0]["lanes"] as! [[String: Any]]
            dupLanes[0]["id"] = dupID
            dupLanes[1]["id"] = dupID
            dupFrames[0]["lanes"] = dupLanes
            dupObj["frames"] = dupFrames
            precondition((try? WBProjectCodec.unpack(
                bytes: try JSONSerialization.data(withJSONObject: dupObj),
                remainingDecodedBytes: 50_000_000
            )) == nil, "WB-10: duplicate lane UUIDs were accepted")
        }

        // P2-4: Strict integer validation & 1...16 bit-depth bounds on frame, initial, and marker fields in .openwb
        do {
            var baseFrame = frame
            baseFrame.rotationDegrees = 0
            baseFrame.lanes = []
            baseFrame.laneAnchor = nil
            baseFrame.marker = WBFileLoader.makeMarker(from: baseFrame, targetWidth: baseFrame.width, targetHeight: baseFrame.height)
            let basePacked = try WBProjectCodec.pack(frames: [baseFrame])

            func expectReject(_ mutate: (inout [String: Any]) -> Void, _ label: String) throws {
                var obj = try JSONSerialization.jsonObject(with: basePacked) as! [String: Any]
                var arr = obj["frames"] as! [[String: Any]]
                mutate(&arr[0])
                obj["frames"] = arr
                let data = try JSONSerialization.data(withJSONObject: obj)
                precondition((try? WBProjectCodec.unpack(bytes: data, remainingDecodedBytes: 50_000_000)) == nil,
                             "P2-4: \(label) should be rejected")
            }

            try expectReject({ $0["bits"] = 0 }, "frame bits=0")
            try expectReject({ $0["bits"] = 17 }, "frame bits=17")
            try expectReject({ $0["bits"] = 64 }, "frame bits=64")
            try expectReject({
                var initDict = $0["initial"] as! [String: Any]
                initDict["lo"] = 10.5
                $0["initial"] = initDict
            }, "fractional initial.lo")
            try expectReject({
                var initDict = $0["initial"] as! [String: Any]
                initDict["hi"] = 50000.5
                $0["initial"] = initDict
            }, "fractional initial.hi")
            try expectReject({
                var md = $0["marker"] as! [String: Any]
                md["w"] = 100.5
                $0["marker"] = md
            }, "fractional marker.w")
            try expectReject({
                var md = $0["marker"] as! [String: Any]
                md["h"] = 40.5
                $0["marker"] = md
            }, "fractional marker.h")
            try expectReject({
                var md = $0["marker"] as! [String: Any]
                md["bits"] = 32
                $0["marker"] = md
            }, "marker bits=32")
            try expectReject({
                var md = $0["marker"] as! [String: Any]
                md["lo"] = 5.25
                $0["marker"] = md
            }, "fractional marker.lo")
            try expectReject({
                var md = $0["marker"] as! [String: Any]
                md["hi"] = 60000.25
                $0["marker"] = md
            }, "fractional marker.hi")
            try expectReject({
                var md = $0["marker"] as! [String: Any]
                md["bg"] = 1.5
                $0["marker"] = md
            }, "fractional marker.bg")
        }

        // Direct-downsampling renderThumbnail accuracy & orientation verification (0°, 90°, 180°, -90°, 30° + large downscale)
        do {
            let smallPixels: [UInt16] = [
                1000, 12000, 24000, 36000,
                44000, 52000, 58000, 65000,
            ]
            let smallPage = DecodedRasterPage(width: 4, height: 2, pixels: smallPixels, bits: 16, label: "")
            var smallFrame = WBFileLoader.makeFrame(
                page: smallPage, displayName: "thumb.tif", sourceName: "thumb.tif",
                sourceURL: nil, sourceHash: nil, container: nil, archive: nil, channelIndex: 0
            )
            smallFrame.lo = 0
            smallFrame.hi = 65_535
            for deg in [0.0, 90.0, 180.0, -90.0, 30.0] {
                smallFrame.rotationDegrees = deg
                let full = WBDisplayEngine.renderFrame(smallFrame)!
                let thumb = WBDisplayEngine.renderThumbnail(smallFrame, maxSide: 96)!
                precondition(thumb.width == full.width && thumb.height == full.height, "Thumbnail size mismatch at \(deg)°")
                let fullBytes = full.dataProvider?.data as Data?
                let thumbBytes = thumb.dataProvider?.data as Data?
                precondition(fullBytes != nil && fullBytes == thumbBytes, "Direct thumbnail pixel mismatch at \(deg)°")
            }

            // Large 512x256 blot with dark top-left quadrant and bright elsewhere: check orientation after downsampling
            let lw = 512, lh = 256
            var bigPixels = [UInt16](repeating: 60_000, count: lw * lh)
            for y in 0..<(lh / 2) {
                for x in 0..<(lw / 2) {
                    bigPixels[y * lw + x] = 5_000
                }
            }
            let bigPage = DecodedRasterPage(width: lw, height: lh, pixels: bigPixels, bits: 16, label: "")
            var bigFrame = WBFileLoader.makeFrame(
                page: bigPage, displayName: "big.tif", sourceName: "big.tif",
                sourceURL: nil, sourceHash: nil, container: nil, archive: nil, channelIndex: 0
            )
            bigFrame.lo = 0
            bigFrame.hi = 65_535
            let t0 = WBDisplayEngine.renderThumbnail(bigFrame, maxSide: 64)!
            precondition(t0.width == 64 && t0.height == 32)
            let t0Bytes = (t0.dataProvider?.data as Data?)!
            precondition(t0Bytes[4 * 64 + 4] < 40 && t0Bytes[28 * 64 + 58] > 210, "0° downsampled thumbnail orientation wrong")

            bigFrame.rotationDegrees = 90.0
            let t90 = WBDisplayEngine.renderThumbnail(bigFrame, maxSide: 64)!
            precondition(t90.width == 32 && t90.height == 64)
            let t90Bytes = (t90.dataProvider?.data as Data?)!
            // 90° CW moves original top-left quadrant to top-right quadrant!
            precondition(t90Bytes[4 * 32 + 28] < 40 && t90Bytes[58 * 32 + 4] > 210, "90° CW downsampled thumbnail orientation wrong")
        }
    }

    static func injectPNGExifOrientation(_ png: Data, orientation: UInt16) -> Data {
        // Minimal little-endian TIFF header with single IFD entry for Orientation (tag 0x0112, type SHORT=3, count=1)
        var exif = Data([0x49, 0x49, 0x2A, 0x00, 0x08, 0x00, 0x00, 0x00])
        exif.appendUInt16LE(1)
        exif.appendUInt16LE(0x0112)
        exif.appendUInt16LE(3)
        exif.appendUInt32LE(1)
        exif.appendUInt16LE(orientation)
        exif.appendUInt16LE(0)
        exif.appendUInt32LE(0)

        var chunk = Data()
        var lenBE = UInt32(exif.count).bigEndian
        withUnsafeBytes(of: &lenBE) { chunk.append(contentsOf: $0) }
        let typeBytes = Data("eXIf".utf8)
        chunk.append(typeBytes)
        chunk.append(exif)
        var crc = ZlibCodec.crc32(typeBytes + exif).bigEndian
        withUnsafeBytes(of: &crc) { chunk.append(contentsOf: $0) }

        // Insert right after 8-byte signature + 25-byte IHDR chunk (offset 33)
        var out = Data()
        out.append(png.prefix(33))
        out.append(chunk)
        out.append(png.dropFirst(33))
        return out
    }

    static func buildSimpleZip(_ items: [(String, Data)]) -> Data {
        var locals = Data()
        var central = Data()
        for (name, body) in items {
            let nameBytes = Data(name.utf8)
            let crc = ZlibCodec.crc32(body)
            let localOffset = locals.count
            locals.appendUInt32LE(0x0403_4B50)
            locals.appendUInt16LE(20)
            locals.appendUInt16LE(0x0800)
            locals.appendUInt16LE(0)
            locals.appendUInt16LE(0)
            locals.appendUInt16LE(0)
            locals.appendUInt32LE(crc)
            locals.appendUInt32LE(UInt32(body.count))
            locals.appendUInt32LE(UInt32(body.count))
            locals.appendUInt16LE(UInt16(nameBytes.count))
            locals.appendUInt16LE(0)
            locals.append(nameBytes)
            locals.append(body)

            central.appendUInt32LE(0x0201_4B50)
            central.appendUInt16LE(20)
            central.appendUInt16LE(20)
            central.appendUInt16LE(0x0800)
            central.appendUInt16LE(0)
            central.appendUInt16LE(0)
            central.appendUInt16LE(0)
            central.appendUInt32LE(crc)
            central.appendUInt32LE(UInt32(body.count))
            central.appendUInt32LE(UInt32(body.count))
            central.appendUInt16LE(UInt16(nameBytes.count))
            central.appendUInt16LE(0)
            central.appendUInt16LE(0)
            central.appendUInt16LE(0)
            central.appendUInt16LE(0)
            central.appendUInt32LE(0)
            central.appendUInt32LE(UInt32(localOffset))
            central.append(nameBytes)
        }
        var out = Data()
        out.append(locals)
        out.append(central)
        out.appendUInt32LE(0x0605_4B50)
        out.appendUInt16LE(0)
        out.appendUInt16LE(0)
        out.appendUInt16LE(UInt16(items.count))
        out.appendUInt16LE(UInt16(items.count))
        out.appendUInt32LE(UInt32(central.count))
        out.appendUInt32LE(UInt32(locals.count))
        out.appendUInt16LE(0)
        return out
    }
}
