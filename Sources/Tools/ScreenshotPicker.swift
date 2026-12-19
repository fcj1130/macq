import AppKit
import os

/// 全屏选区：唤起瞬间冻结屏幕（可截下拉菜单 / Hover / 视频帧），单击窗口或拖拽钉框，
/// 未选标注工具时可平移/缩放选区；进入滚动截图时自动切回实时桌面穿透。
@MainActor
final class ScreenshotPicker {
    var onCancel: (() -> Void)?

    private var overlays: [ShotOverlayWindow] = []
    private var monitor: Any?
    fileprivate var canvas: ShotCanvas?
    private var bar: ShotBarPanel?
    private var ocrPanel: ShotOCRPanel?
    private var preview: ShotScrollPreview?
    private var toast: NSPanel?
    private var hover: CGRect?
    private var selection: CGRect?
    private var dragStart: CGPoint?
    private var pinned = false
    private var barManuallyMoved = false
    private var frozenScreens: [ScreenshotCore.FrozenScreen] = []
    private var previousApp: NSRunningApplication?
    private var mainWasVisible = false
    private var restoreMainOnExit = false
    private var isRunningOCR = false
    private var ocrTask: Task<Void, Never>?

    var isScrollMode = false
    var isScrolling = false
    private var stitchedCG: CGImage?
    private var stitchedPointScale: CGFloat = 1
    private var scrollTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var previewGen = 0
    private var globalKeys: Any?
    private let wheelSource: CGEventSource? = {
        let s = CGEventSource(stateID: .privateState)
        s?.localEventsSuppressionInterval = 0
        return s
    }()
    private var handle: ScreenshotCore.Handle?
    private var moveOrigin: CGPoint?
    private var moveRect: CGRect?
    private var wins: [ScreenshotCore.Win] = []
    private let log = Logger(subsystem: "com.mymy.macq", category: "screenshot")

    var isActive: Bool { !overlays.isEmpty }

    private var stitchedImage: NSImage? {
        guard let cg = stitchedCG else { return nil }
        return NSImage(
            cgImage: cg,
            size: NSSize(width: CGFloat(cg.width) * stitchedPointScale,
                         height: CGFloat(cg.height) * stitchedPointScale)
        )
    }

    func start(restoreMainOnExit: Bool = false) {
        guard overlays.isEmpty else { return }
        self.restoreMainOnExit = restoreMainOnExit
        previousApp = NSWorkspace.shared.frontmostApplication
        mainWasVisible = restoreMainOnExit || (AppShell.shared.mainWindow?.isVisible == true)

        let hasScreenAccess = CGPreflightScreenCaptureAccess()
        if !hasScreenAccess {
            _ = CGRequestScreenCaptureAccess()
        }

        let selfPID = ProcessInfo.processInfo.processIdentifier
        let rawWins = ScreenshotCore.liveWindows(skipPID: selfPID)
        let union = screenUnion
        wins = rawWins.compactMap { w in
            let clipped = w.rect.intersection(union)
            guard !clipped.isNull, clipped.width >= 40, clipped.height >= 40 else { return nil }
            return ScreenshotCore.Win(id: w.id, rect: clipped)
        }

        // 先于激活和遮罩铺设拍下每块屏的冻结画面，保留前台 App 的瞬态菜单 / Hover / 视频帧。
        frozenScreens = NSScreen.screens.compactMap { screen in
            guard let cg = ScreenshotCore.captureScreen(screen.frame) else { return nil }
            return ScreenshotCore.FrozenScreen(frame: screen.frame, image: cg)
        }

        for screen in NSScreen.screens {
            let w = ShotOverlayWindow(screen: screen, picker: self)
            overlays.append(w)
            w.orderFrontRegardless()
        }

        // 接管键盘焦点，确保后台唤起后 Esc / Enter / ⌘Z / 文字输入都归截图窗口，不漏给底层 App。
        NSApp.activate(ignoringOtherApps: true)
        if !mainWasVisible {
            AppShell.shared.mainWindow?.orderOut(nil)
        }
        focusActiveOverlay()

        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handleKey(event) == true ? nil : event
        }
        if !hasScreenAccess {
            showToast(
                AppLanguage.localized("缺少屏幕录制权限，请到系统设置 › 隐私与安全性 › 屏幕录制勾选 MacQ 后重试"),
                seconds: 3.5
            )
        }
        log.info("进入截图选区（冻结屏数=\(self.frozenScreens.count)）")
    }

    func cancel() {
        teardown()
        onCancel?()
    }

    func pickTool(_ t: ShotCanvas.Tool) {
        if isScrollMode { exitScrollMode() }
        if t != .text { canvas?.commitText() }
        ensureCanvas()
        guard canvas != nil else { return }
        canvas?.ink = ScreenshotTool.shared.ink
        canvas?.tool = t
        (bar?.contentView as? ShotToolbar)?.refresh()
        if let sel = selection { relayoutBar(sel) }
    }

    func setInk(_ mutate: (inout ScreenshotCore.MarkInk) -> Void) {
        var ink = ScreenshotTool.shared.ink
        mutate(&ink)
        ScreenshotTool.shared.ink = ink
        canvas?.ink = ink
        canvas?.syncEditorStyle()
        (bar?.contentView as? ShotToolbar)?.refresh()
    }

    func undoShot() { canvas?.undo() }

    func copyShot() {
        if isScrollMode {
            stopScroll()
            guard let img = stitchedImage ?? grabCurrent() else {
                showToast(AppLanguage.localized("截图失败，请检查「屏幕录制」权限"), seconds: 2.5)
                return
            }
            writePasteboard(img)
            finish()
            return
        }
        if let canvas { canvas.copyImage(); return }
        guard let img = grabCurrent() else {
            showToast(AppLanguage.localized("截图失败，请检查「屏幕录制」权限"), seconds: 2.5)
            return
        }
        writePasteboard(img)
        finish()
    }

    func ocrShot() {
        guard !isRunningOCR, !isScrollMode else { return }
        guard let img = canvas?.snapshot() ?? grabCurrent() else {
            showToast(AppLanguage.localized("截图失败，请检查「屏幕录制」权限"), seconds: 2.5)
            return
        }
        var rect = CGRect(origin: .zero, size: img.size)
        guard let cg = img.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return }
        isRunningOCR = true
        (bar?.contentView as? ShotToolbar)?.setOCRBusy(true)
        ocrTask?.cancel()
        ocrTask = Task { @MainActor [weak self] in
            let lines = await Task.detached(priority: .userInitiated) {
                ScreenshotCore.recognizeText(in: cg)
            }.value
            guard let self, !Task.isCancelled, self.isActive else { return }
            self.isRunningOCR = false
            (self.bar?.contentView as? ShotToolbar)?.setOCRBusy(false)
            self.presentOCR(lines)
        }
    }

    private func presentOCR(_ lines: [String]) {
        ocrPanel?.orderOut(nil)
        let panel = ShotOCRPanel(lines: lines)
        panel.onClose = { [weak self] in
            self?.ocrPanel = nil
            self?.restoreOverlayFocus()
        }
        ocrPanel = panel
        let barFrame = bar?.frame ?? .zero
        let screen = overlays.first { $0.frame.intersects(barFrame) }?.frame
            ?? NSScreen.main?.frame ?? .zero
        let size = ScreenshotCore.ocrPanelSize(lineCount: lines.count, empty: lines.isEmpty)
        panel.setFrame(ScreenshotCore.ocrPanelFrame(bar: barFrame, size: size, screen: screen), display: true)
        panel.orderFrontRegardless()
    }

    func saveShot() {
        if isScrollMode {
            stopScroll()
            guard let img = stitchedImage ?? grabCurrent() else {
                showToast(AppLanguage.localized("截图失败，请检查「屏幕录制」权限"), seconds: 2.5)
                return
            }
            saveImage(img)
            return
        }
        if let canvas {
            saveImage(canvas.snapshot())
            return
        }
        guard let img = grabCurrent() else {
            showToast(AppLanguage.localized("截图失败，请检查「屏幕录制」权限"), seconds: 2.5)
            return
        }
        saveImage(img)
    }

    private func saveImage(_ img: NSImage) {
        let wasVisible = AppShell.shared.mainWindow?.isVisible == true
        let mainAfterFinish = restoreMainOnExit || mainWasVisible
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = AppLanguage.localized("截图.png")
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        // accessory 应用需要显式激活，确保保存面板的文件名框拿到键盘焦点。
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { [weak self] ret in
            guard let self else { return }
            var dismissed = false
            if ret == .OK, let url = panel.url {
                if let png = ScreenshotCore.pngData(img) {
                    do {
                        try png.write(to: url)
                        dismissed = true
                        self.finish()
                    } catch {
                        self.log.error("保存截图失败：\(error.localizedDescription, privacy: .public)")
                        self.showToast(
                            String(format: AppLanguage.localized("保存失败：%@"), error.localizedDescription),
                            seconds: 2.8
                        )
                    }
                } else {
                    self.showToast(AppLanguage.localized("生成图片数据失败"), seconds: 2.5)
                }
            }
            AppShell.shared.afterSystemPanel(
                mainWasVisible: dismissed ? mainAfterFinish : wasVisible,
                overlayStillUp: !dismissed
            )
            if !dismissed && self.isActive {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                    self?.restoreOverlayFocus()
                }
            }
        }
    }

    private func pin() {
        guard let sel = selection, sel.width >= 8, sel.height >= 8 else { return }
        pinned = true
        hover = nil
        dragStart = nil
        barManuallyMoved = false
        showBar(for: sel)
        redraw()
        log.info("钉选区 \(Int(sel.width))×\(Int(sel.height))")
    }

    private func showBar(for sel: CGRect) {
        if bar == nil {
            let bar = ShotBarPanel(picker: self)
            bar.onUserDrag = { [weak self] in
                self?.barManuallyMoved = true
            }
            self.bar = bar
        }
        relayoutBar(sel)
        bar?.orderFrontRegardless()
    }

    private func relayoutBar(_ sel: CGRect, forceAttach: Bool = false) {
        guard let bar else { return }
        if forceAttach { barManuallyMoved = false }
        let size = ScreenshotCore.barSize(tool: currentTool, scrollMode: isScrollMode)
        let frame: CGRect
        if barManuallyMoved {
            let screen = overlays.first { $0.frame.intersects(bar.frame) }?.frame
                ?? overlays.first { $0.frame.intersects(sel) }?.frame
                ?? NSScreen.main?.frame ?? .zero
            frame = ScreenshotCore.pinnedToolbarFrame(current: bar.frame, newSize: size, screen: screen)
        } else {
            let screen = overlays.first { $0.frame.intersects(sel) }?.frame
                ?? NSScreen.main?.frame ?? .zero
            frame = ScreenshotCore.toolbarFrame(selection: sel, size: size, screen: screen)
        }
        bar.setFrameProgrammatically(frame)
        bar.contentView?.setFrameSize(size)
    }

    private func ensureCanvas() {
        guard canvas == nil else { return }
        guard let sel = selection, let img = grabCurrent() else {
            showToast(AppLanguage.localized("截图失败，请检查「屏幕录制」权限"), seconds: 2.5)
            return
        }
        let host = bestOverlay(for: sel)
        guard let host, let content = host.contentView else { return }
        let canvasFrame = host.convertFromScreen(sel)
        let canvas = ShotCanvas(image: img)
        canvas.ink = ScreenshotTool.shared.ink
        canvas.frame = canvasFrame
        canvas.onDone = { [weak self] in self?.finish() }
        canvas.onSave = { [weak self] in self?.saveShot() }
        canvas.onRightClick = { [weak self] in self?.rightClick() }
        canvas.onToolChange = { [weak self] in (self?.bar?.contentView as? ShotToolbar)?.refresh() }
        content.addSubview(canvas)
        self.canvas = canvas
        host.makeKeyAndOrderFront(nil)
        host.makeFirstResponder(canvas)
        log.info("进入标注 \(Int(sel.width))×\(Int(sel.height))")
        redraw()
    }

    private func bestOverlay(for sel: CGRect) -> ShotOverlayWindow? {
        overlays.max { a, b in
            let ia = a.frame.intersection(sel)
            let ib = b.frame.intersection(sel)
            let areaA = ia.isNull ? 0 : ia.width * ia.height
            let areaB = ib.isNull ? 0 : ib.width * ib.height
            return areaA < areaB
        } ?? overlays.first
    }

    private func focusActiveOverlay() {
        let mouse = NSEvent.mouseLocation
        let target: ShotOverlayWindow?
        if let canvasWin = canvas?.window as? ShotOverlayWindow {
            target = canvasWin
        } else if let sel = selection {
            target = bestOverlay(for: sel)
        } else {
            target = overlays.first { $0.frame.contains(mouse) } ?? overlays.first
        }
        target?.makeKeyAndOrderFront(nil)
        if let canvas {
            target?.makeFirstResponder(canvas)
        }
    }

    private func restoreOverlayFocus() {
        guard isActive, !isScrollMode else { return }
        NSApp.activate(ignoringOtherApps: true)
        if !mainWasVisible {
            AppShell.shared.mainWindow?.orderOut(nil)
        }
        focusActiveOverlay()
    }

    private func grabCurrent() -> NSImage? {
        guard let sel = selection else { return nil }
        if !isScrollMode, let frozen = ScreenshotCore.cropFrozen(selection: sel, screens: frozenScreens) {
            return frozen
        }
        guard let cg = grabLiveCG() else {
            log.error("截图失败（多半是屏幕录制权限）")
            return nil
        }
        return NSImage(cgImage: cg, size: sel.size)
    }

    private func grabLiveCG() -> CGImage? {
        guard let sel = selection else { return nil }
        // 多个屏幕的 overlay 处于同一 screenSaver 层级，取相交遮罩中第一个（最底层）可排除其上方所有遮罩。
        let intersecting = overlays.filter { $0.frame.intersects(sel) }
        let host = intersecting.first ?? overlays.first
        let wid = CGWindowID(UInt32(truncatingIfNeeded: host?.windowNumber ?? 0))
        if let cg = ScreenshotCore.grabCG(cocoa: sel, below: wid) {
            return cg
        }
        // 滚动时不能整屏抓：预览/工具条在遮罩上面，会被拍进去。
        if !isScrolling {
            overlays.forEach { $0.orderOut(nil) }
            let cg = ScreenshotCore.grabCG(cocoa: sel, below: kCGNullWindowID)
            overlays.forEach { $0.orderFrontRegardless() }
            return cg
        }
        return nil
    }

    private func writePasteboard(_ img: NSImage) {
        guard let png = ScreenshotCore.pngData(img) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(png, forType: .png)
    }

    private func finish() {
        teardown()
    }

    fileprivate var isEditing: Bool { canvas != nil }
    fileprivate var isPinned: Bool { pinned }
    var currentTool: ShotCanvas.Tool? { canvas?.tool }

    fileprivate func frozenImage(for screenFrame: CGRect) -> CGImage? {
        guard !isScrollMode else { return nil }
        if let exact = frozenScreens.first(where: { $0.frame == screenFrame }) {
            return exact.image
        }
        return frozenScreens.max { a, b in
            let ia = a.frame.intersection(screenFrame)
            let ib = b.frame.intersection(screenFrame)
            let areaA = ia.isNull ? 0 : ia.width * ia.height
            let areaB = ib.isNull ? 0 : ib.width * ib.height
            return areaA < areaB
        }?.image
    }

    private var screenUnion: CGRect {
        NSScreen.screens.map(\.frame).reduce(.null) { $0.union($1) }
    }

    func enterScrollMode() {
        guard pinned else { return }
        if isScrollMode { return }
        guard SystemPermissions.trusted else {
            showToast(
                AppLanguage.localized("滚动截图需要「辅助功能」权限，请在系统设置 › 隐私与安全性 › 辅助功能勾选 MacQ"),
                seconds: 3.5
            )
            return
        }
        canvas?.removeFromSuperview()
        canvas = nil
        ocrTask?.cancel()
        ocrTask = nil
        isRunningOCR = false
        (bar?.contentView as? ShotToolbar)?.setOCRBusy(false)
        ocrPanel?.orderOut(nil)
        ocrPanel = nil
        isScrollMode = true
        overlays.forEach { $0.ignoresMouseEvents = true }
        preview?.ignoresMouseEvents = true
        redraw()
        // 切回原前景 App，让目标页面可直接响应滚轮事件；全局监听接管 Esc 与空格。
        if let prev = previousApp, prev.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            prev.activate()
        }
        installGlobalScrollKeys()
        if let cg = grabLiveCG(), let sel = selection {
            stitchedCG = cg
            stitchedPointScale = cg.width > 0 ? sel.width / CGFloat(cg.width) : 1
            showPreview()
        }
        (bar?.contentView as? ShotToolbar)?.refresh()
        if let sel = selection { relayoutBar(sel) }
        log.info("进入滚动截图")
    }

    private func installGlobalScrollKeys() {
        guard globalKeys == nil else { return }
        globalKeys = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] e in
            let code = e.keyCode
            let hasMod = !e.modifierFlags.intersection([.command, .control, .option]).isEmpty
            DispatchQueue.main.async {
                guard let self, self.isScrollMode else { return }
                if code == 53 && !hasMod { self.cancel() }
                else if code == 49 && !hasMod { self.toggleScroll() }
            }
        }
    }

    private func removeGlobalScrollKeys() {
        if let g = globalKeys { NSEvent.removeMonitor(g); globalKeys = nil }
    }

    func toggleScroll() {
        if isScrolling { stopScroll() } else { startScroll() }
    }

    private func startScroll() {
        guard isScrollMode, !isScrolling else { return }
        isScrolling = true
        overlays.forEach { $0.ignoresMouseEvents = true }
        redraw()
        preview?.ignoresMouseEvents = true
        installGlobalScrollKeys()
        (bar?.contentView as? ShotToolbar)?.refresh()

        if let prev = stitchedCG, let cur = grabLiveCG(),
           !ScreenshotCore.framesConnectedCG(stitched: prev, next: cur) {
            stitchedCG = cur
            if let sel = selection, cur.width > 0 {
                stitchedPointScale = sel.width / CGFloat(cur.width)
            }
            showPreview()
            showToast(AppLanguage.localized("页面内容已变化，已重新开始拼接"), seconds: 2.0)
            log.info("暂停期间页面变了，重置长图基线")
        }
        if stitchedCG == nil, let cur = grabLiveCG(), let sel = selection {
            stitchedCG = cur
            stitchedPointScale = cur.width > 0 ? sel.width / CGFloat(cur.width) : 1
            showPreview()
        }

        let pxPerPoint = stitchedPointScale > 0 ? Double(1 / stitchedPointScale) : 2.0
        scrollTask?.cancel()
        scrollTask = Task { @MainActor [weak self] in
            var same = 0.0
            var ticks = 0
            while let self, !Task.isCancelled, self.isScrolling {
                guard let sel = self.selection,
                      ScreenshotCore.cursorInSelection(NSEvent.mouseLocation, sel)
                else {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    continue
                }
                let step = ScreenshotCore.scrollStep(selectionHeight: sel.height)
                let expected = Int(Double(step) * pxPerPoint)
                self.nudgeScroll(step: step)
                guard let nextCG = await self.settledGrabCG() else { break }
                let baseCG = self.stitchedCG ?? nextCG
                let r = await Task.detached(priority: .userInitiated) {
                    ScreenshotCore.stitchVerticalCG(base: baseCG, next: nextCG, expectedAdded: expected)
                }.value
                guard !Task.isCancelled, self.isScrolling else { break }

                // 优先处理高度上限，避免被 identical 分支吞掉或被「已滚到底」提示覆盖。
                if r.overflow {
                    self.showPreview()
                    self.stopScroll(atBottom: false)
                    self.showToast(AppLanguage.localized("已到图片高度上限（16384px），可先复制或保存"), seconds: 2.6)
                    break
                }
                if r.identical {
                    same += r.stable ? 1 : 0.5
                    if ScreenshotCore.scrollHitBottom(streak: same, need: 3) {
                        self.nudgeScroll(step: step)
                        guard let verifyCG = await self.settledGrabCG(maxTries: 14, intervalMs: 60) else { break }
                        var recovered = false
                        if !Task.isCancelled, self.isScrolling {
                            let verifyBase = self.stitchedCG ?? verifyCG
                            let rv = await Task.detached(priority: .userInitiated) {
                                ScreenshotCore.stitchVerticalCG(base: verifyBase, next: verifyCG, expectedAdded: expected)
                            }.value
                            if rv.overflow {
                                self.showPreview()
                                self.stopScroll(atBottom: false)
                                self.showToast(AppLanguage.localized("已到图片高度上限（16384px），可先复制或保存"), seconds: 2.6)
                                break
                            }
                            if !rv.identical {
                                same = 0
                                self.stitchedCG = rv.image
                                self.showPreview()
                                recovered = true
                            }
                        }
                        if recovered { continue }
                        self.showPreview()
                        self.stopScroll(atBottom: true)
                        break
                    }
                    continue
                }
                same = 0
                self.stitchedCG = r.image
                ticks += 1
                if ticks % 2 == 1 { self.showPreview() }
            }
        }
    }

    /// 滚动后等页面停稳再返回那一帧；两次连截几乎一致才算稳。
    private func settledGrabCG(maxTries: Int = 10, intervalMs: UInt64 = 50) async -> CGImage? {
        var prev = grabLiveCG()
        for _ in 0..<maxTries {
            try? await Task.sleep(nanoseconds: intervalMs * 1_000_000)
            guard !Task.isCancelled, isScrolling, let cur = grabLiveCG() else { return nil }
            let quiet = await Task.detached(priority: .userInitiated) {
                ScreenshotCore.framesQuietCG(a: prev, b: cur)
            }.value
            if quiet { return cur }
            prev = cur
        }
        return prev
    }

    private func stopScroll(atBottom: Bool = false) {
        isScrolling = false
        scrollTask?.cancel()
        scrollTask = nil
        redraw()
        (bar?.contentView as? ShotToolbar)?.refresh()
        if atBottom { showToast(AppLanguage.localized("已滚到底")) }
    }

    private func showToast(_ text: String, seconds: TimeInterval = 1.6) {
        toast?.orderOut(nil)
        let font = NSFont.systemFont(ofSize: 13, weight: .medium)
        let width = max(180, min(520, (text as NSString).size(withAttributes: [.font: font]).width + 32))
        let size = NSSize(width: width, height: 36)
        let screen = (selection.flatMap { bestOverlay(for: $0)?.frame })
            ?? overlays.first { $0.frame.contains(NSEvent.mouseLocation) }?.frame
            ?? overlays.first?.frame ?? NSScreen.main?.frame ?? .zero
        var origin = CGPoint(x: screen.midX - size.width / 2, y: screen.midY + 80)
        if let sel = selection {
            origin = CGPoint(x: sel.midX - size.width / 2, y: sel.midY)
        }
        origin.x = min(max(origin.x, screen.minX + 12), max(screen.minX + 12, screen.maxX - size.width - 12))
        origin.y = min(max(origin.y, screen.minY + 12), max(screen.minY + 12, screen.maxY - size.height - 12))

        let p = NSPanel(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 3)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let root = NSView(frame: NSRect(origin: .zero, size: size))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.86).cgColor
        root.layer?.cornerRadius = 8
        let lab = NSTextField(labelWithString: text)
        lab.font = font
        lab.textColor = .white
        lab.alignment = .center
        lab.frame = root.bounds.insetBy(dx: 8, dy: 8)
        root.addSubview(lab)
        p.contentView = root
        toast = p
        p.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self, weak p] in
            guard self?.toast === p else { return }
            p?.orderOut(nil)
            self?.toast = nil
        }
    }

    private func exitScrollMode() {
        stopScroll()
        removeGlobalScrollKeys()
        previewTask?.cancel()
        previewTask = nil
        previewGen += 1
        isScrollMode = false
        overlays.forEach { $0.ignoresMouseEvents = false }
        preview?.orderOut(nil)
        preview = nil
        toast?.orderOut(nil)
        toast = nil
        stitchedCG = nil
        restoreOverlayFocus()
        redraw()
        (bar?.contentView as? ShotToolbar)?.refresh()
        if let sel = selection { relayoutBar(sel) }
    }

    private func nudgeScroll(step: Int32) {
        guard selection != nil else { return }
        let mouse = NSEvent.mouseLocation
        let cocoa = CGRect(x: mouse.x, y: mouse.y, width: 1, height: 1)
        let loc = ScreenshotCore.cgRect(fromCocoa: cocoa, mainHeight: ScreenshotCore.mainHeight).origin
        guard let e = CGEvent(
            scrollWheelEvent2Source: wheelSource, units: .pixel,
            wheelCount: 1, wheel1: -step, wheel2: 0, wheel3: 0
        ) else { return }
        e.location = loc
        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        // 打上本 App 滚轮标记，避开「魔法鼠标」滚轮倍速对滚动步长的改写。
        e.setIntegerValueField(.eventSourceUserData, value: ScrollTap.marker)
        e.post(tap: .cghidEventTap)
    }

    private func showPreview() {
        guard let cg = stitchedCG, let sel = selection else { return }
        let pointSize = NSSize(width: CGFloat(cg.width) * stitchedPointScale,
                               height: CGFloat(cg.height) * stitchedPointScale)
        let label = "\(Int(pointSize.width))×\(Int(pointSize.height))"
        previewTask?.cancel()
        previewGen += 1
        let gen = previewGen
        previewTask = Task { @MainActor [weak self] in
            let thumbCG = await Task.detached(priority: .userInitiated) {
                ScreenshotCore.scrollPreviewThumbCG(cg, pointSize: pointSize)
            }.value
            guard let self, !Task.isCancelled, self.previewGen == gen,
                  self.isScrollMode, self.isActive else { return }
            let thumbSize = ScreenshotCore.scrollPreviewSize(image: pointSize)
            let thumb = thumbCG.map { NSImage(cgImage: $0, size: thumbSize) }
                ?? NSImage(cgImage: cg, size: pointSize)
            if self.preview == nil {
                let p = ShotScrollPreview()
                p.ignoresMouseEvents = true
                self.preview = p
            }
            self.preview?.show(thumb, label: label)
            let screen = self.bestOverlay(for: sel)?.frame ?? NSScreen.main?.frame ?? .zero
            let size = self.preview?.frame.size ?? thumbSize
            self.preview?.setFrame(
                ScreenshotCore.scrollPreviewFrame(selection: sel, size: size, screen: screen),
                display: true
            )
            self.preview?.orderFrontRegardless()
        }
    }

    fileprivate func mouseMoved(_ global: CGPoint) {
        if canvas != nil || isScrollMode { return }
        if pinned, let sel = selection {
            if ScreenshotCore.hitHandle(global, in: sel) != nil { NSCursor.crosshair.set() }
            else if sel.contains(global) { NSCursor.openHand.set() }
            else { NSCursor.arrow.set() }
            return
        }
        hover = ScreenshotCore.window(at: global, in: wins)?.rect
        redraw()
    }

    fileprivate func mouseDown(_ global: CGPoint) {
        if isScrollMode { return }
        if canvas != nil {
            canvas?.commitText()
            return
        }
        hover = nil
        if pinned, let sel = selection {
            if let h = ScreenshotCore.hitHandle(global, in: sel) {
                handle = h
                return
            }
            if sel.contains(global) {
                moveOrigin = global
                moveRect = sel
                NSCursor.closedHand.set()
                return
            }
            clearSelection()
        }
        dragStart = global
        if let win = ScreenshotCore.window(at: global, in: wins) {
            selection = win.rect
        } else {
            selection = nil
        }
        redraw()
    }

    fileprivate func mouseDragged(_ global: CGPoint) {
        if canvas != nil || isScrollMode { return }
        if let origin = moveOrigin, let base = moveRect {
            let d = CGPoint(x: global.x - origin.x, y: global.y - origin.y)
            selection = ScreenshotCore.move(base, by: d, in: screenUnion)
            if let sel = selection { relayoutBar(sel, forceAttach: true) }
            redraw()
            return
        }
        if let h = handle, let sel = selection {
            selection = ScreenshotCore.resize(sel, h, to: global)
            if let sel = selection { relayoutBar(sel, forceAttach: true) }
            redraw()
            return
        }
        guard let start = dragStart else { return }
        let r = ScreenshotCore.rect(from: start, to: global)
        if r.width >= 8 || r.height >= 8 { selection = r }
        redraw()
    }

    fileprivate func mouseUp(_ global: CGPoint) {
        if canvas != nil || isScrollMode { return }
        if handle != nil || moveOrigin != nil {
            handle = nil
            moveOrigin = nil
            moveRect = nil
            NSCursor.arrow.set()
            return
        }
        if let start = dragStart {
            let r = ScreenshotCore.rect(from: start, to: global)
            if r.width >= 8 && r.height >= 8 { selection = r }
        }
        dragStart = nil
        if let sel = selection, sel.width >= 8, sel.height >= 8 {
            pin()
        } else {
            selection = nil
            pinned = false
            redraw()
        }
    }

    /// 仅在「已钉选区、未选标注工具且点击落在选区内」时允许双击复制，避免误退出。
    fileprivate func doubleClick(_ global: CGPoint) {
        guard pinned, canvas == nil, !isScrollMode,
              let sel = selection, sel.contains(global) else { return }
        copyShot()
    }

    /// 右键：文字编辑中取消当前输入；有选区时取消选区回到重新框选；无选区时直接退出。
    func rightClick() {
        if let canvas, canvas.isEditingText {
            canvas.cancelText()
            return
        }
        if pinned || selection != nil || canvas != nil || isScrollMode {
            clearSelection()
            return
        }
        cancel()
    }

    private func clearSelection() {
        if isScrollMode { exitScrollMode() }
        canvas?.removeFromSuperview()
        canvas = nil
        ocrTask?.cancel()
        ocrTask = nil
        isRunningOCR = false
        bar?.orderOut(nil)
        bar = nil
        ocrPanel?.orderOut(nil)
        ocrPanel = nil
        pinned = false
        barManuallyMoved = false
        selection = nil
        dragStart = nil
        handle = nil
        moveOrigin = nil
        moveRect = nil
        NSCursor.arrow.set()
        focusActiveOverlay()
        redraw()
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        if let ocrPanel, ocrPanel.isVisible, NSApp.keyWindow === ocrPanel {
            if ocrPanel.handleShortcut(event) { return true }
        }
        let hasMod = !event.modifierFlags.intersection([.command, .control, .option]).isEmpty
        if let canvas {
            if canvas.isEditingText {
                return canvas.handleTextShortcut(event)
            }
            if event.modifierFlags.contains(.command) {
                switch event.keyCode {
                case 6: canvas.undo(); return true
                case 8: canvas.copyImage(); return true
                case 1: saveShot(); return true
                default: break
                }
            }
            if event.keyCode == 53 && !hasMod { cancel(); return true }
            if (event.keyCode == 36 || event.keyCode == 76) && !hasMod {
                canvas.copyImage(); return true
            }
            return false
        }
        switch event.keyCode {
        case 49:
            if isScrollMode && !hasMod { toggleScroll(); return true }
            return false
        case 36, 76:
            if isScrollMode || hasMod { return false }
            if pinned, selection != nil { copyShot(); return true }
            return false
        case 53:
            if !hasMod { cancel(); return true }
            return false
        default: return false
        }
    }

    fileprivate func state(in screen: NSRect) -> (hover: CGRect?, selection: CGRect?) {
        let h = hover.flatMap { screen.intersects($0) ? $0 : nil }
        let s = selection.flatMap { screen.intersects($0) ? $0 : nil }
        return (h, s)
    }

    private func redraw() {
        overlays.forEach { $0.contentView?.needsDisplay = true }
    }

    private func teardown() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        ocrTask?.cancel()
        ocrTask = nil
        isRunningOCR = false
        bar?.orderOut(nil)
        bar = nil
        ocrPanel?.orderOut(nil)
        ocrPanel = nil
        stopScroll()
        removeGlobalScrollKeys()
        previewTask?.cancel()
        previewTask = nil
        previewGen += 1
        isScrollMode = false
        preview?.orderOut(nil)
        preview = nil
        toast?.orderOut(nil)
        toast = nil
        stitchedCG = nil
        canvas?.removeFromSuperview()
        canvas = nil
        overlays.forEach { $0.orderOut(nil) }
        overlays.removeAll()
        frozenScreens.removeAll()
        hover = nil
        selection = nil
        dragStart = nil
        pinned = false
        barManuallyMoved = false
        handle = nil
        moveOrigin = nil
        moveRect = nil
        NSCursor.arrow.set()

        let shouldRestoreMain = restoreMainOnExit
        let prev = previousApp
        let mainVisible = mainWasVisible
        restoreMainOnExit = false
        previousApp = nil
        mainWasVisible = false

        if shouldRestoreMain || (mainVisible && AppShell.shared.mainWindow?.isVisible == false) {
            AppShell.shared.showMainWindow()
        } else if !mainVisible {
            AppShell.shared.mainWindow?.orderOut(nil)
            AppShell.shared.syncDockVisibility()
            if let prev, prev.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                prev.activate()
            }
        }
    }
}

@MainActor
final class ShotOverlayWindow: NSPanel {
    init(screen: NSScreen, picker: ScreenshotPicker) {
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        setFrame(screen.frame, display: true)
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        animationBehavior = .none
        contentView = ShotPickView(picker: picker)
    }

    override var canBecomeKey: Bool { true }
}

@MainActor
final class ShotPickView: NSView {
    private weak var picker: ScreenshotPicker?

    init(picker: ScreenshotPicker) {
        self.picker = picker
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { false }
    override var isOpaque: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseMoved, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseMoved(with event: NSEvent) { picker?.mouseMoved(global(event)) }
    override func mouseDown(with event: NSEvent) {
        let p = global(event)
        if event.clickCount == 2 { picker?.doubleClick(p) }
        else { picker?.mouseDown(p) }
    }
    override func mouseDragged(with event: NSEvent) { picker?.mouseDragged(global(event)) }
    override func mouseUp(with event: NSEvent) { picker?.mouseUp(global(event)) }
    override func rightMouseDown(with event: NSEvent) { picker?.rightClick() }

    private func global(_ event: NSEvent) -> CGPoint {
        window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let picker, let window else { return }
        let screen = window.frame
        let state = picker.state(in: screen)
        func local(_ r: CGRect) -> CGRect {
            window.convertFromScreen(r)
        }

        // 非滚动模式先画冻结底图，定格瞬态画面；进入滚动模式后不画底图以透出实时桌面。
        if let cg = picker.frozenImage(for: screen), let ctx = NSGraphicsContext.current?.cgContext {
            ctx.interpolationQuality = .none
            ctx.draw(cg, in: bounds)
        }

        let dim = NSBezierPath(rect: bounds)
        dim.windingRule = .evenOdd
        if let hover = state.hover { dim.append(NSBezierPath(rect: local(hover))) }
        if let sel = state.selection { dim.append(NSBezierPath(rect: local(sel))) }
        NSColor.black.withAlphaComponent(0.45).setFill()
        dim.fill()

        if let hover = state.hover {
            let r = local(hover)
            NSColor.systemBlue.setStroke()
            let p = NSBezierPath(rect: r.insetBy(dx: 1, dy: 1))
            p.lineWidth = 2
            p.stroke()
        }
        if let sel = state.selection {
            let r = local(sel)
            NSColor.systemBlue.setStroke()
            let p = NSBezierPath(rect: r.insetBy(dx: 0.5, dy: 0.5))
            p.lineWidth = 2
            p.stroke()
            if !picker.isEditing && !picker.isScrollMode {
                if picker.isPinned {
                    NSColor.white.setFill()
                    NSColor.systemBlue.setStroke()
                    for c in ScreenshotCore.handleCenters(r).values {
                        let h = NSRect(x: c.x - 4, y: c.y - 4, width: 8, height: 8)
                        let hp = NSBezierPath(roundedRect: h, xRadius: 1, yRadius: 1)
                        hp.fill()
                        hp.lineWidth = 1
                        hp.stroke()
                    }
                }
                let label = "\(Int(sel.width.rounded())) × \(Int(sel.height.rounded()))"
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
                    .foregroundColor: NSColor.white,
                ]
                let size = (label as NSString).size(withAttributes: attrs)
                var labOrigin = CGPoint(x: r.minX + 6, y: r.maxY + 6)
                if labOrigin.y + 18 > bounds.maxY { labOrigin.y = r.maxY - 22 }
                if labOrigin.x + size.width + 8 > bounds.maxX { labOrigin.x = max(4, bounds.maxX - size.width - 8) }
                if labOrigin.x < 4 { labOrigin.x = 4 }
                NSColor.black.withAlphaComponent(0.7).setFill()
                NSBezierPath(roundedRect: NSRect(x: labOrigin.x - 4, y: labOrigin.y - 2, width: size.width + 8, height: size.height + 4), xRadius: 4, yRadius: 4).fill()
                (label as NSString).draw(at: labOrigin, withAttributes: attrs)
            }
        }
        if picker.isEditing { return }

        let hint: String
        if picker.isScrollMode {
            hint = picker.isScrolling ? "" : AppLanguage.localized("点击「开始」或空格 · 鼠标移入选区自动滚动，移出暂停 · esc 退出")
        } else if picker.isPinned {
            hint = AppLanguage.localized("拖动选区平移 · 手柄调大小 · 双击复制 · 右键重选 · esc 取消")
        } else {
            hint = AppLanguage.localized("点击窗口或拖拽选区 · 右键 / esc 取消")
        }
        guard !hint.isEmpty else { return }
        let ha: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let hs = (hint as NSString).size(withAttributes: ha)
        let hb = NSRect(x: (bounds.width - hs.width) / 2 - 12, y: 24, width: hs.width + 24, height: hs.height + 12)
        NSColor.black.withAlphaComponent(0.55).setFill()
        NSBezierPath(roundedRect: hb, xRadius: 10, yRadius: 10).fill()
        (hint as NSString).draw(at: CGPoint(x: hb.minX + 12, y: hb.minY + 6), withAttributes: ha)
    }
}
