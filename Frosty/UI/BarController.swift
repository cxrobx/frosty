import AppKit
import Combine
import SwiftUI

/// A panel that never takes focus, so clicking the bar leaves the frontmost app
/// frontmost, exactly like the real Dock.
final class BarPanel: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isFloatingPanel = true   // before `level`: setting this resets the level to .floating
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)))
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        hidesOnDeactivate = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        isMovable = false
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    // Let the bar sit below the bottom edge while hidden.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// Clicks land on the first try even though the panel is never key.
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Places the bar on a display and slides it in and out. It starts on the main
/// display and, like the real Dock, moves to any display whose bottom edge the
/// pointer is pushed against.
final class BarController {
    private let model: FrostyModel
    private let panel = BarPanel()
    private let hosting: FirstMouseHostingView<BarView>
    /// The open group's app grid: a second never-key panel, so its tiles also
    /// take the first click (a SwiftUI popover swallowed it).
    private let groupPanel = BarPanel()
    private var groupHosting: FirstMouseHostingView<GroupGrid>?
    private var shown = false
    /// Forces the bar up regardless of the pointer (the status menu is open).
    var holdOpen = false {
        didSet { if holdOpen { setShown(true) } else { mouseMoved() } }
    }
    /// Frosty's own menus being tracked (a submenu counts separately).
    private var menusOpen = 0
    /// An app's own Dock menu, opened by a right-click on its tile, is up.
    private var dockMenuOpen = false
    /// The pressed tile has a menu open on it, so it stays dim until the menu closes.
    private var pressHeldByMenu = false
    private var dockMenuTimer: Timer?
    /// Each app's Dock menu, copied the first time the Dock shows it, so from
    /// then on Frosty draws it over its own tile. Refreshed on every pick that
    /// goes through the Dock, and saved across restarts.
    private var dockMenus: [String: DockMenuCopy] {
        didSet { if dockMenus != oldValue { dockMenuStore.save(dockMenus) } }
    }
    private let dockMenuStore: DockMenuStore
    private var hideWork: DispatchWorkItem?
    private var monitors: [Any] = []
    private var cancellables: Set<AnyCancellable> = []

    private let gap: CGFloat = 6          // space between the bar and the screen edge
    /// Whether the real Dock is hidden. Only then does Frosty reserve the
    /// bottom of the screen in its place.
    var realDockHidden: () -> Bool = { false }
    private let reservation = ScreenReservation(restartDock: { SystemDockDefaults().restartDock() })
    private lazy var trimmer = WindowTrimmer(strip: { [weak self] in self?.reservation.current })
    private let cornerRadius: CGFloat = 18

    init(model: FrostyModel) {
        self.model = model
        dockMenuStore = DockMenuStore(url: model.configURL.deletingLastPathComponent()
            .appendingPathComponent("dock-menus.json"))
        dockMenus = dockMenuStore.load()
        hosting = FirstMouseHostingView(rootView: BarView(model: model))
        hosting.sizingOptions = [.intrinsicContentSize]

        panel.contentView = Self.frosted(hosting, radius: cornerRadius)

        // Refit the bar and the open group after any model change: tiles, badges
        // or icon size. The
        // hosting view never calls `invalidateIntrinsicContentSize` for a
        // content change, so waiting on it left the window at its old size
        // through a resize. `receive(on:)` runs after the change has landed.
        model.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                guard let self else { return }
                // Only a real size change: a relayout mid-slide would cut the animation short.
                if self.hosting.fittingSize != self.hosting.frame.size { self.layout(animated: false) }
                // After the bar, since the group sits above the tile it opened from.
                if let name = self.model.openGroup { self.placeGroupPanel(name) }
            }
            .store(in: &cancellables)
        model.$openGroup
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] name in self?.showGroup(name) }
            .store(in: &cancellables)
        // "Keep Frosty Open" can be switched from any tile's menu, not only the status menu.
        model.$config
            .map(\.autoHide)
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.layout(animated: true)
                self?.mouseMoved()
            }
            .store(in: &cancellables)
        // A tile's right-click menu hangs outside the bar; keep the bar up while it is open.
        NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)
            .sink { [weak self] _ in self?.menusOpen += 1; self?.setShown(true) }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)
            .sink { [weak self] _ in
                guard let self else { return }
                self.menusOpen = max(0, self.menusOpen - 1)
                if self.menusOpen == 0, !self.dockMenuOpen { self.endPress() }
                self.mouseMoved()
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.layout(animated: false) }
            .store(in: &cancellables)
        // The Dock reports its own strip again whenever it likes, replacing
        // Frosty's, and says nothing; asking the window server is cheap.
        Timer.publish(every: 2, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in
                guard let self, self.reservation.current != nil else { return }
                // Picks up apps missed before Accessibility was granted; a no-op otherwise.
                self.trimmer.watchRunningApps()
                if !self.reservation.isInPlace { self.reservation.reassert() }
            }
            .store(in: &cancellables)
        trimmer.start()

        let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: events, handler: { [weak self] _ in self?.mouseMoved() }) {
            monitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: events, handler: { [weak self] e in self?.mouseMoved(); return e }) {
            monitors.append(local)
        }
        // A right-click (or Control-click) on a running app opens the app's own
        // Dock menu, as in the real Dock. Holding Option gets Frosty's menu, and so
        // does any tile the Dock has no menu for; the event then goes on to SwiftUI.
        if let context = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown], handler: { [weak self] e in
            guard let self else { return e }
            self.press(e)
            return self.openDockMenu(for: e) ? nil : e
        }) {
            monitors.append(context)
        }
        // A tile stays dim until the button comes up, as in the real Dock.
        if let release = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp, handler: { [weak self] e in
            if self?.pressHeldByMenu == false { self?.endPress() }
            return e
        }) {
            monitors.append(release)
        }
        if let release = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp, handler: { [weak self] _ in
            if self?.pressHeldByMenu == false { self?.endPress() }
        }) {
            monitors.append(release)
        }
        // A global monitor only sees clicks in other apps: any of them closes the group.
        if let clicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown],
                                                          handler: { [weak self] _ in self?.model.openGroup = nil }) {
            monitors.append(clicks)
        }

        shown = !model.config.autoHide
        layout(animated: false)
        panel.orderFrontRegardless()
    }

    deinit { monitors.forEach(NSEvent.removeMonitor) }

    /// The display the bar is on, saved in the config so it survives a restart.
    /// While that display is unplugged the bar sits on the display with the menu
    /// bar, where the real Dock lives by default, and goes back when it returns.
    private var screen: NSScreen? {
        NSScreen.screens.first { $0.displayUUID != nil && $0.displayUUID == model.config.display }
            ?? NSScreen.screens.first
    }

    private func frame(shown: Bool) -> NSRect {
        guard let screen else { return .zero }
        let size = hosting.fittingSize
        let x = (screen.frame.midX - size.width / 2).rounded()
        let y = shown ? screen.frame.minY + gap : screen.frame.minY - size.height - 20
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    func layout(animated: Bool) {
        if !model.config.autoHide { shown = true }
        let target = frame(shown: shown)
        hosting.frame = NSRect(origin: .zero, size: target.size)
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: shown ? .easeOut : .easeIn)
                panel.animator().setFrame(target, display: true)
            }
        } else {
            panel.setFrame(target, display: true)
        }
        updateReservation()
    }

    /// Keeps maximized and tiled windows clear of the bar while it stays up,
    /// as the real Dock does; an auto-hiding bar reserves nothing, like an
    /// auto-hiding Dock.
    func updateReservation() {
        guard realDockHidden() else {
            // Restoring the Dock restarted it, and that cleared Frosty's strip.
            reservation.forget()
            return
        }
        guard !model.config.autoHide, let screen, let primary = NSScreen.screens.first else {
            reservation.set(nil)
            return
        }
        let previous = reservation.current
        reservation.set(ReservedStrip.rect(bottomOf: screen.frame, height: hosting.fittingSize.height + gap,
                                           primaryHeight: primary.frame.height))
        guard let current = reservation.current, current != previous else { return }
        // Windows filled while the bar was auto-hiding now sit under it; after
        // a change of icon size, windows that stopped at the old top follow it.
        trimmer.trimAll(previous: previous)
    }

    private func showGroup(_ name: String?) {
        guard let name, shown, screen != nil else {
            groupPanel.orderOut(nil)
            groupHosting = nil
            return
        }
        let grid = FirstMouseHostingView(rootView: GroupGrid(model: model, name: name))
        grid.sizingOptions = [.intrinsicContentSize]
        groupPanel.contentView = Self.frosted(grid, radius: 14)
        // Glass as short as the bar matches its backdrop, light or dark, but a
        // taller panel just follows the system and turned flat grey over a dark
        // backdrop. The panel sits over the same backdrop as the bar, so take its look.
        groupPanel.appearance = hosting.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
            .flatMap(NSAppearance.init(named:))
        groupHosting = grid
        placeGroupPanel(name)
        groupPanel.orderFrontRegardless()
    }

    private func placeGroupPanel(_ name: String) {
        guard let grid = groupHosting, model.openGroup == name, let screen else { return }
        let size = grid.fittingSize
        grid.frame = NSRect(origin: .zero, size: size)
        let tileX = panel.frame.minX + (model.groupTileMidX[name] ?? panel.frame.width / 2)
        let x = min(max(tileX - size.width / 2, screen.frame.minX + 8), screen.frame.maxX - size.width - 8)
        groupPanel.setFrame(NSRect(x: x.rounded(), y: panel.frame.maxY + 8, width: size.width, height: size.height),
                            display: true)
    }

    /// Dims the app tile under a click: until the button comes up, or for a
    /// right-click or Control-click, until the menu it opens closes.
    private func press(_ event: NSEvent) {
        guard let window = event.window else { return }
        let id = model.appTile(at: event.locationInWindow, in: window)?.appID
        model.pressedApp = id
        pressHeldByMenu = id != nil && (event.type == .rightMouseDown || event.modifierFlags.contains(.control))
    }

    private func endPress() {
        pressHeldByMenu = false
        model.pressedApp = nil
    }

    private func openDockMenu(for event: NSEvent) -> Bool {
        let flags = event.modifierFlags
        let contextClick = event.type == .rightMouseDown || flags.contains(.control)
        guard contextClick, !flags.contains(.option), let window = event.window,
              let tile = model.appTile(at: event.locationInWindow, in: window),
              model.isRunning(tile.appID) else { return false }
        let id = tile.appID
        if model.config.freshDockMenus, FlashCover.isAvailable, let icon = RealDock.itemFrame(id) {
            DispatchQueue.main.async { self.openFreshDockMenu(id, over: tile, dockIcon: icon) }
            return true
        }
        return openCopiedDockMenu(id, over: tile)
    }

    /// Always-Fresh App Menus: copy the menu now, with the Dock's flash hidden
    /// under `FlashCover`, and draw it at the tile.
    private func openFreshDockMenu(_ id: String, over tile: NSView, dockIcon: CGRect) {
        // The real Dock stays on the main display wherever the bar is.
        guard let screen = NSScreen.screens.first else { return }
        // The Dock opens the menu above its hidden icon. A menu listing long
        // window titles runs about 900 pt wide, so cover 500 pt either side.
        let rect = NSRect(x: dockIcon.midX - 500, y: screen.frame.minY, width: 1000, height: screen.frame.height * 0.75)
        FlashCover.cover(rect) { [weak self] cover in
            guard let self else { cover?.orderOut(nil); return }
            guard let cover else { _ = self.openCopiedDockMenu(id, over: tile); return }
            DispatchQueue.global(qos: .userInitiated).async {
                let raw = RealDock.copyMenu(id)
                DispatchQueue.main.async {
                    // Common modes: our menu's tracking loop is running by the time it fires.
                    let lift = Timer(timeInterval: FlashCover.fadeOut, repeats: false) { _ in cover.orderOut(nil) }
                    RunLoop.main.add(lift, forMode: .common)
                    let items = raw.flatMap { $0.isEmpty ? nil : self.remember($0, for: id) } ?? self.dockMenus[id]?.items
                    if let items { self.popUpDockMenu(items, for: id, over: tile, aboveCover: true) } else { self.endPress() }
                }
            }
        }
    }

    /// The copy Frosty already has, or a first copy taken with the Dock's
    /// menu flashing up for a moment.
    private func openCopiedDockMenu(_ id: String, over tile: NSView) -> Bool {
        if let copy = dockMenus[id], copy.pid == Apps.running(id)?.processIdentifier {
            // Out of the event monitor first: the menu runs its own tracking loop.
            DispatchQueue.main.async { self.popUpDockMenu(copy.items, for: id, over: tile) }
            return true
        }
        guard RealDock.hasItem(id) else { return false }
        // No copy yet: take one, closing the Dock's menu at once, and draw it
        // here. If the copy fails, the Dock's own menu opens where it always has.
        DispatchQueue.global(qos: .userInitiated).async {
            let raw = RealDock.copyMenu(id)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let raw, !raw.isEmpty {
                    self.popUpDockMenu(self.remember(raw, for: id), for: id, over: tile)
                } else if RealDock.showMenu(id) {
                    self.watchDockMenu(id)
                } else {
                    self.endPress()
                }
            }
        }
        return true
    }

    /// The Dock's menu gives no sign when it closes, so look every 50 ms
    /// while it is up; `keepsBarOpen` holds the bar until then. The first look
    /// that finds it also copies it for next time, early enough that a menu
    /// closed at once is still copied.
    private func watchDockMenu(_ id: String) {
        dockMenuTimer?.invalidate()
        dockMenuOpen = true
        dockMenuTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] timer in
            guard let self else { return }
            if self.dockMenus[id]?.pid != Apps.running(id)?.processIdentifier, let raw = RealDock.openMenuItems() {
                self.remember(raw, for: id)
            }
            guard !RealDock.menuIsOpen else { return }
            timer.invalidate()
            self.dockMenuOpen = false
            if self.menusOpen == 0 { self.endPress() }
            self.mouseMoved()
        }
    }

    /// Keeps a fresh copy of the app's menu, tagged with the process it came from.
    @discardableResult
    private func remember(_ raw: [RawDockMenuItem], for id: String) -> [DockMenuItem] {
        let items = DockMenu.items(from: raw)
        if let pid = Apps.running(id)?.processIdentifier { dockMenus[id] = DockMenuCopy(pid: pid, items: items) }
        return items
    }

    /// The copied Dock menu, centred above the tile like the real one. The
    /// tile's own window, not the bar's: a tile in an open group sits in the
    /// group panel, and measuring it against the bar put its menu far off.
    private func popUpDockMenu(_ items: [DockMenuItem], for id: String, over tile: NSView, aboveCover: Bool = false) {
        guard let view = tile.window?.contentView else { endPress(); return }
        let items = DockMenu.matching(hidden: Apps.running(id)?.isHidden ?? false, items)
        let target = DockMenuTarget { [weak self] path in self?.perform(path, for: id) }
        let menu = NSMenu()
        menu.autoenablesItems = false
        Self.fill(menu, with: items, path: [], target: target)
        // `NSMenu.size` counts hidden alternates (Hide Others, Force Quit) as
        // rows, which floated the menu a row per alternate above the bar, so
        // measure a copy without them.
        let measure = NSMenu()
        Self.fill(measure, with: items.filter { $0.alternate == nil }, path: [], target: target)
        if aboveCover { Self.liftWhenOpen(menu) }
        let tileRect = tile.convert(tile.bounds, to: view)
        let point = NSPoint(x: tileRect.midX - menu.size.width / 2, y: view.bounds.maxY + 6 + measure.size.height)
        withExtendedLifetime(target) { _ = menu.popUp(positioning: nil, at: point, in: view) }
    }

    private static func liftWhenOpen(_ menu: NSMenu) {
        menu.delegate = MenuLifter.shared
        for item in menu.items { if let submenu = item.submenu { liftWhenOpen(submenu) } }
    }

    private static func fill(_ menu: NSMenu, with items: [DockMenuItem], path: [String], target: DockMenuTarget) {
        for item in items {
            switch item.kind {
            case .separator:
                menu.addItem(.separator())
            case .header:
                let header = NSMenuItem(title: item.title, action: nil, keyEquivalent: "")
                header.isEnabled = false
                menu.addItem(header)
            case .action:
                let entry = NSMenuItem(title: item.title, action: #selector(DockMenuTarget.choose(_:)), keyEquivalent: "")
                entry.target = target
                entry.representedObject = path + [item.title]
                entry.state = item.checked ? .on : .off
                entry.keyEquivalentModifierMask = []
                if let alternate = item.alternate {
                    entry.isAlternate = true
                    var mask: NSEvent.ModifierFlags = []
                    if alternate.contains(.shift) { mask.insert(.shift) }
                    if alternate.contains(.option) { mask.insert(.option) }
                    if alternate.contains(.control) { mask.insert(.control) }
                    if alternate.contains(.command) { mask.insert(.command) }
                    entry.keyEquivalentModifierMask = mask
                }
                if !item.children.isEmpty {
                    let submenu = NSMenu()
                    submenu.autoenablesItems = false
                    fill(submenu, with: item.children, path: path + [item.title], target: target)
                    entry.action = nil
                    entry.submenu = submenu
                }
                menu.addItem(entry)
            }
        }
    }

    /// Runs a picked item: the common ones directly, the rest through the Dock
    /// menu itself, which flashes up for a moment at the bottom of the screen.
    private func perform(_ path: [String], for id: String) {
        switch DockMenu.local(path) {
        case .hide: Apps.hide(id)
        case .show: Apps.running(id)?.unhide()
        case .quit: Apps.quit(id)
        case .forceQuit: Apps.running(id)?.forceTerminate()
        case .showInFinder: Apps.revealInFinder(id)
        case nil:
            DispatchQueue.global(qos: .userInitiated).async {
                let result = RealDock.pick(id, path: path)
                DispatchQueue.main.async { [weak self] in
                    if let raw = result.items { self?.remember(raw, for: id) }
                    if !result.picked { NSSound.beep() }
                }
            }
        }
    }

    private func setShown(_ value: Bool) {
        guard value != shown else { return }
        shown = value
        layout(animated: true)
    }

    private func mouseMoved() {
        let p = NSEvent.mouseLocation
        let screens = NSScreen.screens
        let edge = BarLayout.bottomEdgeDisplay(at: p, displays: screens.map(\.frame)).map { screens[$0] }
        if let edge, edge.displayUUID != screen?.displayUUID, !isBusy {
            move(to: edge)
            return
        }
        guard model.config.autoHide else { return }

        if !shown {
            if edge != nil { setShown(true) }
            return
        }

        if keepsBarOpen(p) {
            hideWork?.cancel()
            hideWork = nil
        } else if hideWork == nil {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.hideWork = nil
                guard !self.keepsBarOpen(NSEvent.mouseLocation) else { return }
                self.model.openGroup = nil
                self.setShown(false)
            }
            hideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
        }
    }

    /// Parks the bar below the new display's bottom edge, then slides it up there.
    private func move(to target: NSScreen) {
        model.openGroup = nil
        hideWork?.cancel()
        hideWork = nil
        model.edit { $0.display = target.displayUUID }
        // Park it directly: `layout` forces `shown` on while auto-hide is off,
        // so parking through it put the bar straight in place and it popped in.
        panel.setFrame(frame(shown: false), display: false)
        shown = true
        layout(animated: true)
    }

    /// Menus, Frosty's or the app's own Dock menu, hang outside the bar, and a
    /// held button may be a tile drag: none of them may lose the bar.
    private var isBusy: Bool {
        holdOpen || menusOpen > 0 || dockMenuOpen || NSEvent.pressedMouseButtons != 0
    }

    /// The pointer is over the bar (with some slack), or over an open group
    /// popover, or the bar is busy.
    private func keepsBarOpen(_ p: NSPoint) -> Bool {
        if isBusy { return true }
        if panel.frame.insetBy(dx: -16, dy: -16).contains(p) { return true }
        // The gap between the bar and the group panel counts as inside.
        return groupPanel.isVisible && groupPanel.frame.union(panel.frame).insetBy(dx: -16, dy: -16).contains(p)
    }

    /// `content` on the bar's backdrop: Liquid Glass from macOS 26, like the
    /// real Dock, and a frosted HUD blur before that.
    private static func frosted(_ content: NSView, radius: CGFloat) -> NSView {
        if #available(macOS 26.0, *) {
            let glass = DockGlassView()
            glass.cornerRadius = radius
            glass.contentView = content
            return glass
        }
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.maskImage = roundedMask(radius: radius)
        view.addSubview(content)
        return view
    }

    private static func roundedMask(radius: CGFloat) -> NSImage {
        let edge = radius * 2 + 1
        let image = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }
}

/// Glass set up like the real Dock's. The Dock builds its own (DesignLibrary's
/// `GlassMaterialProvider.Configuration.dock`, non-adaptive); AppKit's view gets
/// the same variant and adaptivity through private keys, but blurs and lightens
/// its backdrop far more and leaves edge refraction off, so the bar read as
/// frosted next to the Dock. AppKit builds the backdrop filter a moment after
/// the view reaches a window and rebuilds it when it likes, without a layout,
/// so the tuning is retried until the filter exists and checked again every
/// second; untuned, the bar is the flat, cloudy glass seen on macOS 27. If any
/// of this goes away, it is plain glass.
@available(macOS 26.0, *)
private final class DockGlassView: NSGlassEffectView {
    /// `GlassMaterialProvider.Variant.dock`.
    private static let dockVariant = 2
    /// `_NSGlassEffectViewAdaptiveAppearance`: 0 automatic, 1 off, 2 on.
    private static let adaptiveOff = 1
    /// Matched by eye against the Dock over the same backdrop (macOS 27).
    private static let filterTuning: [String: Double] = [
        "inputRefractionOpacity": 1,      // AppKit: 0
        "inputBlurRadius": 0.5,           // AppKit: 5.8 to 7.2, by size
        "inputFaceColorMatrixWhite": 0.9  // AppKit: 0.95
    ]
    /// Checks the tuning is still in place while the view is in a window.
    private var watchdog: Timer?
    /// Retries left while AppKit has yet to build the backdrop filter.
    private var retries = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        if responds(to: NSSelectorFromString("set_variant:")) { setValue(Self.dockVariant, forKey: "_variant") }
        if responds(to: NSSelectorFromString("set_adaptiveAppearance:")) {
            setValue(Self.adaptiveOff, forKey: "_adaptiveAppearance")
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layout() {
        super.layout()
        tuneBackdrop()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        tuneBackdrop()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        watchdog?.invalidate()
        watchdog = nil
        guard window != nil else { return }
        retries = 40
        tuneBackdrop()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tuneBackdrop() }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }

    deinit { watchdog?.invalidate() }

    private func tuneBackdrop() {
        guard let layer, let backdrop = Self.backdrop(in: layer),
              let filter = backdrop.filters?.first as? NSObject,
              filter.description == "glassBackground" else {
            // Not built yet: try again shortly rather than wait for the watchdog.
            if retries > 0, window != nil {
                retries -= 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.tuneBackdrop() }
            }
            return
        }
        retries = 0
        for (key, value) in Self.filterTuning where (filter.value(forKey: key) as? Double) != value {
            backdrop.setValue(value, forKeyPath: "filters.glassBackground.\(key)")
        }
    }

    private static func backdrop(in layer: CALayer) -> CALayer? {
        if NSStringFromClass(type(of: layer)) == "CABackdropLayer" { return layer }
        for sublayer in layer.sublayers ?? [] {
            if let found = backdrop(in: sublayer) { return found }
        }
        return nil
    }
}

/// Lifts a menu, and any submenu it opens, above `FlashCover` as it opens.
private final class MenuLifter: NSObject, NSMenuDelegate {
    static let shared = MenuLifter()
    func menuWillOpen(_ menu: NSMenu) {
        // The window exists only once the menu is on screen.
        let timer = Timer(timeInterval: 0.01, repeats: false) { _ in FlashCover.liftMenus() }
        RunLoop.main.add(timer, forMode: .common)
    }
}

/// Receives picks from a copied Dock menu.
private final class DockMenuTarget: NSObject {
    private let handler: ([String]) -> Void
    init(_ handler: @escaping ([String]) -> Void) { self.handler = handler }

    @objc func choose(_ item: NSMenuItem) {
        if let path = item.representedObject as? [String] { handler(path) }
    }
}

private extension NSScreen {
    var displayUUID: String? {
        guard let id = (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value,
              let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }
}
