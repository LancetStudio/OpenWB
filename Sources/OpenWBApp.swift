import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    var pendingURLs: [URL] = []
    weak var sharedState: AppState?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        flushPendingURLs()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in
            if let state = self.sharedState {
                state.openURLs(urls)
                NSApp.activate()
            } else {
                self.pendingURLs.append(contentsOf: urls)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let proceed = MainActor.assumeIsolated { () -> Bool in
            guard let state = sharedState, state.hasDirtyFrames else { return true }
            return state.confirmDiscardIfNeeded(for: state.frames, actionLabel: "退出 OpenWB")
        }
        return proceed ? .terminateNow : .terminateCancel
    }

    @MainActor
    func flushPendingURLs() {
        guard let state = sharedState, !pendingURLs.isEmpty else { return }
        let urls = pendingURLs
        pendingURLs.removeAll()
        state.openURLs(urls)
    }
}

@MainActor
final class TextUndoObserver: ObservableObject {
    @Published private(set) var isEditingText = false
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false

    private var isRefreshing = false
    nonisolated(unsafe) private var tokens: [NSObjectProtocol] = []

    init() {
        let nc = NotificationCenter.default
        let names: [Notification.Name] = [
            NSText.didBeginEditingNotification,
            NSText.didChangeNotification,
            NSText.didEndEditingNotification,
            .NSUndoManagerDidUndoChange,
            .NSUndoManagerDidRedoChange,
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSMenu.didBeginTrackingNotification,
        ]
        for name in names {
            let token = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            }
            tokens.append(token)
        }
    }

    deinit {
        for token in tokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    func refresh() {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        let nextEditing: Bool
        let nextCanUndo: Bool
        let nextCanRedo: Bool
        if let textView = NSApp.keyWindow?.firstResponder as? NSTextView, textView.isEditable {
            nextEditing = true
            nextCanUndo = textView.undoManager?.canUndo ?? false
            nextCanRedo = textView.undoManager?.canRedo ?? false
        } else {
            nextEditing = false
            nextCanUndo = false
            nextCanRedo = false
        }
        if isEditingText != nextEditing { isEditingText = nextEditing }
        if canUndo != nextCanUndo { canUndo = nextCanUndo }
        if canRedo != nextCanRedo { canRedo = nextCanRedo }
    }

    func undoText() {
        if let textView = NSApp.keyWindow?.firstResponder as? NSTextView, textView.isEditable {
            textView.undoManager?.undo()
        }
        refresh()
    }

    func redoText() {
        if let textView = NSApp.keyWindow?.firstResponder as? NSTextView, textView.isEditable {
            textView.undoManager?.redo()
        }
        refresh()
    }
}

@main
struct OpenWBApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var state = AppState()
    @StateObject private var textUndo = TextUndoObserver()

    var body: some Scene {
        Window("OpenWB", id: "main") {
            Group {
                #if OPENWB_APPSTORE
                StoreWorkspace(state: state, store: state.store)
                #else
                ContentView(state: state)
                #endif
            }
            .onAppear {
                appDelegate.sharedState = state
                appDelegate.flushPendingURLs()
            }
        }
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1280, height: 820)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("打开曝光图…") {
                    state.presentOpenImagePanel()
                }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(state.isBusy || !state.canWork)

                Button("打开项目…") {
                    state.presentOpenProjectPanel()
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(state.isBusy || !state.canWork)

                Divider()

                Button("保存项目") {
                    state.saveProject()
                }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(state.isBusy || state.frames.isEmpty || !state.canWork)

                Button("另存为项目…") {
                    state.saveProject(forceSaveAs: true)
                }
                .disabled(state.isBusy || state.frames.isEmpty || !state.canWork)

                Button("保存显示副本…") {
                    state.saveCopy()
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(state.isBusy || state.activeFrame == nil || !state.canWork)

                Divider()

                Button("导出 Merge 合并图…") {
                    state.presentExportSheet(isMerge: true)
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(state.isBusy || state.activeFrame == nil || !state.canWork)

                Button("导出图像 / 格式转换…") {
                    state.presentExportSheet(isMerge: false)
                }
                .keyboardShortcut("e", modifiers: [.command, .option])
                .disabled(state.isBusy || state.activeFrame == nil || !state.canWork)
            }

            CommandGroup(replacing: .undoRedo) {
                if textUndo.isEditingText {
                    Button("撤销键入") {
                        textUndo.undoText()
                    }
                    .keyboardShortcut("z", modifiers: .command)
                    .disabled(!textUndo.canUndo)

                    Button("重做键入") {
                        textUndo.redoText()
                    }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                    .disabled(!textUndo.canRedo)
                } else {
                    Button("撤销") {
                        state.undo()
                    }
                    .keyboardShortcut("z", modifiers: .command)
                    .disabled(!state.canUndo || state.isBusy || !state.canWork)

                    Button("重做") {
                        state.redo()
                    }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                    .disabled(!state.canRedo || state.isBusy || !state.canWork)
                }
            }

            CommandMenu("图像") {
                Button("自动色阶") {
                    state.applyAutoLevels()
                }
                .disabled(state.activeFrame == nil || state.isBusy || !state.canWork)

                Button("重置显示") {
                    state.resetDisplay()
                }
                .disabled(state.activeFrame == nil || state.isBusy || !state.canWork)

                Button("反相显示") {
                    state.toggleInvert()
                }
                .keyboardShortcut("i", modifiers: [.command, .shift])
                .disabled(state.activeFrame == nil || state.isBusy || !state.canWork)

                Divider()

                Button("自由旋转模式") {
                    state.activeTool = .rotate
                }
                .disabled(state.activeFrame == nil || state.isBusy || !state.canWork)

                Button("向左旋转 90°") {
                    state.rotateLeft90()
                }
                .keyboardShortcut("l", modifiers: .command)
                .disabled(state.activeFrame == nil || state.isBusy || !state.canWork)

                Button("向右旋转 90°") {
                    state.rotateRight90()
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(state.activeFrame == nil || state.isBusy || !state.canWork)

                Button("旋转 180°") {
                    state.rotate180()
                }
                .disabled(state.activeFrame == nil || state.isBusy || !state.canWork)

                Button("重置旋转") {
                    state.resetRotation()
                }
                .disabled(state.activeFrame?.isRotated != true || state.isBusy || !state.canWork)

                Divider()

                Button("导入 Marker…") {
                    state.presentImportMarkerPanel()
                }
                .disabled(state.activeFrame == nil || state.isBusy || !state.canWork)

                Button("居中重置 Marker") {
                    state.centerMarker()
                }
                .disabled(state.activeFrame?.marker == nil || state.isBusy || !state.canWork)

                Divider()

                Button("放大") {
                    state.zoomIn()
                }
                .keyboardShortcut("=", modifiers: .command)
                .disabled(state.activeFrame == nil || !state.canWork)

                Button("缩小") {
                    state.zoomOut()
                }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(state.activeFrame == nil || !state.canWork)

                Button("适应窗口") {
                    state.resetViewportToFit()
                }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(state.activeFrame == nil || !state.canWork)

                Button("原始大小 (100%)") {
                    state.setZoom100()
                }
                .keyboardShortcut("1", modifiers: .command)
                .disabled(state.activeFrame == nil || !state.canWork)
            }

            CommandMenu("条带") {
                Button("浏览平移模式") { state.activeTool = .browse }
                    .keyboardShortcut("1", modifiers: .option)
                    .disabled(state.activeFrame == nil || !state.canWork)

                Button("自由旋转模式") { state.activeTool = .rotate }
                    .keyboardShortcut("2", modifiers: .option)
                    .disabled(state.activeFrame == nil || !state.canWork)

                Button("画泳道框模式") { state.activeTool = .lane }
                    .keyboardShortcut("3", modifiers: .option)
                    .disabled(state.activeFrame == nil || !state.canWork)

                Button("Marker 对齐模式") {
                    if state.activeFrame?.marker == nil {
                        state.presentImportMarkerPanel()
                    } else {
                        state.activeTool = .marker
                    }
                }
                .keyboardShortcut("4", modifiers: .option)
                .disabled(state.activeFrame == nil || !state.canWork || state.isBusy)

                Divider()

                Toggle("显示泳道框", isOn: $state.showLaneBoxes)
                    .disabled(state.activeFrame == nil || !state.canWork)
                Toggle("显示泳道编号", isOn: $state.showLaneLabels)
                    .disabled(state.activeFrame == nil || !state.canWork)

                Divider()

                Button("删除选中泳道") {
                    if let id = state.selectedLaneID { state.deleteLane(id: id) }
                }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(state.selectedLaneID == nil || !state.canWork)

                Button("清空当前图像泳道") {
                    state.clearLanes()
                }
                .disabled((state.activeFrame?.lanes.isEmpty ?? true) || !state.canWork)
            }
        }

        Settings {
            #if OPENWB_APPSTORE
            OpenWBSettingsView(state: state, store: state.store)
            #else
            OpenWBSettingsView(state: state)
            #endif
        }
    }
}
