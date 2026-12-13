import AppKit
import FerryCore
import LinkCore
import MTPKit
import UniformTypeIdentifiers

private extension NSToolbarItem.Identifier {
    static let nav = Self("nav")
    static let newFolder = Self("newFolder")
    static let storage = Self("storage")
}

private extension NSUserInterfaceItemIdentifier {
    static let name = Self("name"), date = Self("date"), size = Self("size"), kind = Self("kind")
}

/// One breadcrumb: a folder and the name shown for it.
struct Crumb: Equatable {
    let ref: FolderRef
    let name: String
}

/// The browser window: toolbar, breadcrumb, file list, state placeholder and transfer bar.
public final class MainWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate,
    NSOutlineViewDataSource, NSOutlineViewDelegate, NSTextFieldDelegate, NSMenuItemValidation, NSToolbarItemValidation {

    public let controller: PhoneController

    // MARK: automation hooks
    /// Called after a listing of the current folder is shown.
    public var onListingShown: (() -> Void)?
    /// Test hook: every connection state the window shows.
    public var onStateShown: ((PhoneState) -> Void)?
    /// Called once when a transfer batch ends, with every file transfer of the batch.
    public var onBatchFinished: ((TransferSummary, [Transfer]) -> Void)?
    /// Answer conflicts with Skip and never show alerts.
    public var automationMode = false

    // MARK: views
    private let outline = BrowserOutlineView()
    private let scroll = NSScrollView()
    private let pathControl = NSPathControl()
    private let placeholder = PlaceholderView()
    private let emptyHint = NSStackView()
    private let bar = TransferBar()
    private let status = label("", size: 11, color: .secondaryLabelColor)
    private var barHeight: NSLayoutConstraint!
    private let navControl = NSSegmentedControl()
    private let storagePopup = NSPopUpButton()
    private let capacity = StorageGauge()
    private let capacityLabel = label("", size: 11, color: .secondaryLabelColor)
    private let dropGlow = CALayer()
    private let island = NotchIsland()

    // MARK: state
    private var path: [Crumb] = []
    private var backStack: [[Crumb]] = []
    private var forwardStack: [[Crumb]] = []
    private var roots: [Node] = []
    private var rootsLoaded = false
    private var listGeneration = 0
    private var wasReady = false
    private var pendingRename: UInt32?
    /// Direction for the next folder listing to slide in from (set by navigation, used once).
    private var slideFrom: CATransitionSubtype?
    private var editingOriginal: String?
    private var reloadAfterEditing = false

    private var timer: Timer?
    private var batchRunning = false
    private var batchFiles: [Transfer] = []
    private var hideWork: DispatchWorkItem?

    private let promiseQueue: OperationQueue = {
        let q = OperationQueue()
        q.qualityOfService = .userInitiated
        q.name = "ferry.promises"
        return q
    }()
    private lazy var promiseWriter = PromiseWriter(owner: self)

    private let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        f.doesRelativeDateFormatting = true
        return f
    }()

    public init(controller: PhoneController) {
        self.controller = controller
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 560),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.minSize = NSSize(width: 600, height: 360)
        window.title = AppInfo.name
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        super.init(window: window)
        window.delegate = self
        buildToolbar()
        buildContent()
        window.center()
        window.setFrameAutosaveName("FerryMain")
        // A remembered frame from a tiny window (or another screen) must not shrink the list to a few rows.
        if window.frame.width < 760 || window.frame.height < 460 {
            var f = window.frame
            f.size = NSSize(width: max(f.width, 900), height: max(f.height, 560))
            window.setFrame(f, display: false)
            window.center()
        }

        controller.onStateChange = { [weak self] s in self?.stateChanged(s) }
        controller.onContentsChanged = { [weak self] f in self?.contentsChanged(f) }
        controller.onTransfersChanged = { [weak self] in self?.transfersChanged() }
        controller.conflictHandler = { [weak self] q in self?.askConflict(q) ?? (.skip, false) }
        stateChanged(controller.state)
        updateNav()
        island.onStop = { [weak self] in self?.controller.cancelAllTransfers() }
        // The island is for when Ferry's window is out of sight: another app in front, minimised or covered.
        island.shouldShow = { [weak self] in
            guard let self, let w = self.window else { return false }
            return !NSApp.isActive || !w.isVisible || w.isMiniaturized || !w.occlusionState.contains(.visible)
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Building

    private func buildToolbar() {
        navControl.segmentCount = 2
        navControl.trackingMode = .momentary
        navControl.segmentStyle = .separated
        // P5.6: icon-only segments; the image's description is what VoiceOver reads for each.
        for (i, (name, say)) in [("chevron.left", "Back"), ("chevron.right", "Forward")].enumerated() {
            let img = symbol(name); img?.accessibilityDescription = say
            navControl.setImage(img, forSegment: i)
        }
        navControl.setAccessibilityLabel("Back and forward")
        navControl.setToolTip("Back", forSegment: 0)
        navControl.setToolTip("Forward", forSegment: 1)
        navControl.setWidth(32, forSegment: 0)
        navControl.setWidth(32, forSegment: 1)
        navControl.target = self
        navControl.action = #selector(navClicked(_:))
        storagePopup.target = self
        storagePopup.action = #selector(storageChosen(_:))
        storagePopup.controlSize = .regular
        storagePopup.setAccessibilityLabel("Storage")

        let tb = NSToolbar(identifier: "FerryToolbar")
        tb.delegate = self
        tb.displayMode = .iconOnly
        tb.allowsUserCustomization = false
        window?.toolbar = tb
    }

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.nav, .flexibleSpace, .newFolder] }
    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.nav, .flexibleSpace, .newFolder, .storage]
    }
    public func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                        willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        switch id {
        case .nav:
            item.label = "Back/Forward"
            item.view = navControl
            item.isNavigational = true
        case .newFolder:
            item.label = "New Folder"
            item.toolTip = "New Folder"
            item.image = symbol("folder.badge.plus")
            item.isBordered = true
            item.target = self
            item.action = #selector(newFolder(_:))
        case .storage:
            item.label = "Storage"
            item.view = storagePopup
        default: return nil
        }
        return item
    }

    private func buildContent() {
        let content = NSView()
        window?.contentView = content

        // Breadcrumb bar
        let pathBar = NSView()
        pathBar.translatesAutoresizingMaskIntoConstraints = false
        pathControl.pathStyle = .standard
        pathControl.controlSize = .small
        pathControl.font = .systemFont(ofSize: 12)
        pathControl.focusRingType = .none
        pathControl.target = self
        pathControl.action = #selector(pathClicked(_:))
        pathControl.translatesAutoresizingMaskIntoConstraints = false
        pathControl.backgroundColor = .clear
        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false
        pathBar.addSubview(pathControl)
        pathBar.addSubview(sep)
        // Storage: used / total as a capacity bar, Finder-style colours near full.
        capacity.levelIndicatorStyle = .continuousCapacity
        capacity.isEditable = false          // a gauge, not a slider: the phone's storage isn't yours to drag
        capacity.minValue = 0
        capacity.maxValue = 1
        capacity.warningValue = 0.85
        capacity.criticalValue = 0.95
        capacity.translatesAutoresizingMaskIntoConstraints = false
        capacity.isHidden = true
        capacityLabel.alignment = .right
        capacityLabel.isHidden = true
        pathBar.addSubview(capacity)
        pathBar.addSubview(capacityLabel)

        // File list
        outline.headerView = NSTableHeaderView()
        outline.usesAlternatingRowBackgroundColors = false
        outline.allowsMultipleSelection = true
        outline.allowsColumnReordering = false
        outline.style = .inset
        outline.rowHeight = 24
        outline.autosaveExpandedItems = false
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        addColumn(.name, "Name", width: 340, key: "name", ascending: true)
        addColumn(.date, "Date Modified", width: 160, key: "date", ascending: false)
        addColumn(.size, "Size", width: 80, key: "size", ascending: false)
        addColumn(.kind, "Kind", width: 120, key: "kind", ascending: true)
        outline.outlineTableColumn = outline.tableColumns[0]
        outline.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(rowDoubleClicked(_:))
        outline.onReturn = { [weak self] in self?.openSelection() }
        outline.registerForDraggedTypes([.fileURL])
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        outline.draggingDestinationFeedbackStyle = .regular
        outline.menu = buildContextMenu()
        outline.onDragHover = { [weak self] on in self?.setDropGlow(on) }

        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        // Glow shown while files from Finder hover over the list. A plain layer, so it never takes events.
        scroll.wantsLayer = true
        dropGlow.borderWidth = 2
        dropGlow.cornerRadius = 10
        dropGlow.shadowRadius = 12
        dropGlow.shadowOpacity = 0.9
        dropGlow.shadowOffset = .zero
        dropGlow.opacity = 0
        dropGlow.zPosition = 1000
        dropGlow.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        scroll.layer?.addSublayer(dropGlow)

        // Empty-folder hint
        let hintIcon = NSImageView(image: symbol("arrow.down.doc", size: 36, weight: .light) ?? NSImage())
        hintIcon.contentTintColor = .tertiaryLabelColor
        let hintText = label("Drop files here to copy them to your phone", size: 13, color: .secondaryLabelColor)
        emptyHint.setViews([hintIcon, hintText], in: .center)
        emptyHint.orientation = .vertical
        emptyHint.spacing = 10
        emptyHint.translatesAutoresizingMaskIntoConstraints = false
        emptyHint.isHidden = true

        // Bottom: status line or transfer bar
        status.alignment = .center
        bar.stop.target = self
        bar.stop.action = #selector(stopTransfers(_:))
        bar.isHidden = true

        placeholder.translatesAutoresizingMaskIntoConstraints = false
        placeholder.button.target = self
        placeholder.button.action = #selector(tryAgain(_:))

        [pathBar, scroll, emptyHint, status, bar, placeholder].forEach(content.addSubview)
        barHeight = bar.heightAnchor.constraint(equalToConstant: 56)
        NSLayoutConstraint.activate([
            pathBar.topAnchor.constraint(equalTo: content.topAnchor),
            pathBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            pathBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            pathBar.heightAnchor.constraint(equalToConstant: 28),
            pathControl.leadingAnchor.constraint(equalTo: pathBar.leadingAnchor, constant: 10),
            pathControl.trailingAnchor.constraint(lessThanOrEqualTo: capacityLabel.leadingAnchor, constant: -10),
            pathControl.centerYAnchor.constraint(equalTo: pathBar.centerYAnchor),
            capacity.trailingAnchor.constraint(equalTo: pathBar.trailingAnchor, constant: -12),
            capacity.centerYAnchor.constraint(equalTo: pathBar.centerYAnchor),
            capacity.widthAnchor.constraint(equalToConstant: 90),
            capacity.heightAnchor.constraint(equalToConstant: 8),
            capacityLabel.trailingAnchor.constraint(equalTo: capacity.leadingAnchor, constant: -8),
            capacityLabel.centerYAnchor.constraint(equalTo: pathBar.centerYAnchor),
            sep.leadingAnchor.constraint(equalTo: pathBar.leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: pathBar.trailingAnchor),
            sep.bottomAnchor.constraint(equalTo: pathBar.bottomAnchor),

            scroll.topAnchor.constraint(equalTo: pathBar.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),

            emptyHint.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyHint.centerYAnchor.constraint(equalTo: scroll.centerYAnchor, constant: 10),

            status.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            status.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            status.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            status.heightAnchor.constraint(equalToConstant: 24),

            bar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            barHeight,

            placeholder.topAnchor.constraint(equalTo: content.topAnchor),
            placeholder.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            placeholder.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            placeholder.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        // The status line sits behind the bar; when the bar shows, the list ends above it.
        scrollBottomToBar = scroll.bottomAnchor.constraint(equalTo: bar.topAnchor)
        scrollBottomToStatus = scroll.bottomAnchor.constraint(equalTo: status.topAnchor)
        scrollBottomToStatus.isActive = true
    }
    private var scrollBottomToBar: NSLayoutConstraint!
    private var scrollBottomToStatus: NSLayoutConstraint!

    private func addColumn(_ id: NSUserInterfaceItemIdentifier, _ title: String, width: CGFloat, key: String, ascending: Bool) {
        let c = NSTableColumn(identifier: id)
        c.title = title
        c.width = width
        c.minWidth = id == .name ? 160 : 60
        c.sortDescriptorPrototype = NSSortDescriptor(key: key, ascending: ascending)
        if id == .size { c.headerCell.alignment = .right }
        outline.addTableColumn(c)
    }

    private func buildContextMenu() -> NSMenu {
        let m = NSMenu()
        m.addItem(withTitle: "Download to Downloads", action: #selector(downloadToDownloads(_:)), keyEquivalent: "")
        m.addItem(withTitle: "Download To…", action: #selector(downloadTo(_:)), keyEquivalent: "")
        m.addItem(.separator())
        m.addItem(withTitle: "Rename", action: #selector(renameSelection(_:)), keyEquivalent: "")
        m.addItem(withTitle: "Delete…", action: #selector(deleteSelection(_:)), keyEquivalent: "")
        m.addItem(.separator())
        m.addItem(withTitle: "New Folder", action: #selector(newFolder(_:)), keyEquivalent: "")
        m.addItem(withTitle: "Copy to Phone…", action: #selector(copyToPhoneChoosing(_:)), keyEquivalent: "")
        m.items.forEach { $0.target = self }
        return m
    }

    // MARK: - Phone state

    private func stateChanged(_ s: PhoneState) {
        onStateShown?(s)
        releaseFreeMemorySoon()
        guard let window else { return }
        let name = AppInfo.name
        switch s {
        case .ready:
            Motion.fade(placeholder, visible: false)
            window.title = controller.phoneName.isEmpty ? name : controller.phoneName
            updateSubtitle()
            updateStoragePopup()
            if !wasReady {
                wasReady = true
                openInitialLocation()
            }
            return
        case .searching:
            placeholder.show(symbol: "cable.connector", title: "Connect your Android phone",
                             message: "Unlock it, plug it in, then tap the USB notification and choose File transfer.")
        case .connecting(let n):
            placeholder.show(symbol: "smartphone", title: "Connecting to \(n)…", message: "", busy: true)
        case .busy(_, let m):
            placeholder.show(symbol: "hourglass", title: "Another app is using your phone", message: m, button: "Try Again")
        case .locked(let n):
            placeholder.show(symbol: "lock", title: "Unlock your phone",
                             message: "\(n) is connected but locked. Unlock it to see its files; \(name) will continue automatically.")
        case .failed(let n, let m):
            placeholder.show(symbol: "exclamationmark.triangle", title: "Can’t open \(n)", message: m, button: "Try Again")
        }
        Motion.fade(placeholder, visible: true)
        window.title = name
        window.subtitle = ""
        if wasReady { clearBrowser() }
        wasReady = false
        setStoragePopupVisible(false)
    }

    private func clearBrowser() {
        listGeneration += 1
        listCache = [:]; cacheOrder = []
        path = []
        backStack = []
        forwardStack = []
        roots = []
        rootsLoaded = false
        outline.reloadData()
        emptyHint.isHidden = true
        updatePathControl()
        updateNav()
        updateStatus()
    }

    private var currentStorage: Storage? {
        guard let id = path.first?.ref.storage else { return controller.storages.first }
        return controller.storages.first { $0.id == id } ?? controller.storages.first
    }

    private func updateSubtitle() {
        guard let s = currentStorage else {
            window?.subtitle = ""
            capacity.isHidden = true
            capacityLabel.isHidden = true
            return
        }
        window?.subtitle = "\(bytes(s.info.freeSpace)) free of \(bytes(s.info.maxCapacity))"
        let total = Double(s.info.maxCapacity)
        let used = total > 0 ? min(1, max(0, (total - Double(s.info.freeSpace)) / total)) : 0
        capacity.isHidden = total <= 0
        capacityLabel.isHidden = total <= 0
        capacityLabel.stringValue = "\(bytes(s.info.freeSpace)) free"
        capacity.toolTip = "\(Int((used * 100).rounded()))% used · \(bytes(s.info.freeSpace)) free of \(bytes(s.info.maxCapacity))"
        if Motion.allowed, !capacity.isHidden {
            NSAnimationContext.runAnimationGroup { c in c.duration = 0.6; capacity.animator().doubleValue = used }
        } else {
            capacity.doubleValue = used
        }
    }

    private func storageName(_ s: Storage) -> String { s.info.description.isEmpty ? "Storage" : s.info.description }

    private func updateStoragePopup() {
        let show = controller.confinedFolder == nil && controller.storages.count > 1
        if show {
            storagePopup.removeAllItems()
            for s in controller.storages {
                storagePopup.addItem(withTitle: storageName(s))
                storagePopup.lastItem?.tag = Int(s.id)
            }
            if let id = path.first?.ref.storage { storagePopup.selectItem(withTag: Int(id)) }
        }
        setStoragePopupVisible(show)
    }

    private func setStoragePopupVisible(_ show: Bool) {
        guard let tb = window?.toolbar else { return }
        let idx = tb.items.firstIndex { $0.itemIdentifier == .storage }
        if show, idx == nil {
            tb.insertItem(withItemIdentifier: .storage, at: tb.items.count)
        } else if !show, let idx {
            tb.removeItem(at: idx)
        }
    }

    private func openInitialLocation() {
        let top: Crumb
        if let f = controller.confinedFolder {
            top = Crumb(ref: f, name: controller.confinedName ?? "Folder")
        } else if let s = controller.storages.first {
            top = Crumb(ref: FolderRef(storage: s.id, handle: MTPSession.root), name: storageName(s))
        } else { return }
        backStack = []
        forwardStack = []
        show([top])
    }

    // MARK: - Navigation

    /// The folder whose contents are listed.
    public var currentFolder: FolderRef? { path.last?.ref }

    private func navigate(to newPath: [Crumb]) {
        guard !newPath.isEmpty, newPath != path else { return }
        // Deeper goes forward (slides in from the right); up the path comes back from the left.
        slideFrom = newPath.count > path.count ? .fromRight : .fromLeft
        if !path.isEmpty { backStack.append(path) }
        forwardStack = []
        show(newPath)
    }

    /// Folders listed this session (the phone answers a folder in 0.3–1 s over USB): a folder opened again, or
    /// reached with Back, shows at once and is then refreshed quietly. Cleared when the phone goes away.
    private var listCache: [FolderRef: [MTPObject]] = [:]
    private var cacheOrder: [FolderRef] = []
    private func remember(_ objs: [MTPObject], for f: FolderRef) {
        listCache[f] = objs
        cacheOrder.removeAll { $0 == f }; cacheOrder.append(f)
        if cacheOrder.count > 60 { listCache[cacheOrder.removeFirst()] = nil }
    }

    private func show(_ newPath: [Crumb]) {
        path = newPath
        roots = []
        rootsLoaded = false
        outline.reloadData()
        emptyHint.isHidden = true
        if let f = newPath.last?.ref, let cached = listCache[f] {
            apply(cached, to: nil)
            rootsLoaded = true
            updateStatus()
        }
        updatePathControl()
        updateNav()
        updateSubtitle()
        if let id = path.first?.ref.storage { storagePopup.selectItem(withTag: Int(id)) }
        reloadCurrent()
    }

    /// Re-lists the current folder (and every expanded folder in it).
    public func reloadCurrent(_ done: (() -> Void)? = nil) {
        guard let folder = currentFolder else { done?(); return }
        let gen = listGeneration
        controller.list(folder) { [weak self] result in
            guard let self, gen == self.listGeneration, folder == self.currentFolder else { return }
            switch result {
            case .success(let objs):
                self.remember(objs, for: folder)
                if !(self.rootsLoaded && self.same(objs, self.roots)) { self.apply(objs, to: nil) }
                self.rootsLoaded = true
                self.updateStatus()
                self.reloadExpanded(in: self.roots)
                releaseFreeMemorySoon()
                self.onListingShown?()
                done?()
            case .failure(let e):
                self.rootsLoaded = true
                self.updateStatus()
                self.showError("Couldn’t open this folder.", e)
                done?()
            }
        }
    }

    /// The refreshed listing is what is already shown: leave the rows alone (no flicker, selection kept).
    private func same(_ objs: [MTPObject], _ nodes: [Node]) -> Bool {
        guard objs.count == nodes.count else { return false }
        let shown = Dictionary(nodes.map { ($0.obj.handle, $0.obj) }, uniquingKeysWith: { a, _ in a })
        return objs.allSatisfy { o in shown[o.handle].map { $0.name == o.name && $0.size == o.size && $0.modified == o.modified } ?? false }
    }

    private func reloadExpanded(in nodes: [Node]) {
        for n in nodes where n.obj.isFolder && n.children != nil && outline.isItemExpanded(n) { load(n) }
    }

    private func load(_ node: Node) {
        guard !node.loading else { return }
        node.loading = true
        let gen = listGeneration
        controller.list(node.folder) { [weak self] result in
            node.loading = false
            guard let self, gen == self.listGeneration else { return }
            if case .success(let objs) = result {
                self.apply(objs, to: node)
                self.reloadExpanded(in: node.children ?? [])
            } else if node.children == nil {
                node.children = []
                self.outline.reloadItem(node, reloadChildren: true)
            }
        }
    }

    /// Replaces a folder's rows, keeping Node identity (and so expansion and selection) for objects that remain.
    private func apply(_ objs: [MTPObject], to parent: Node?) {
        let old = Dictionary((parent?.children ?? (parent == nil ? roots : [])).map { ($0.obj.handle, $0) }, uniquingKeysWith: { a, _ in a })
        let selected = Set(outline.selectedRowIndexes.compactMap { (outline.item(atRow: $0) as? Node)?.obj.handle })
        let nodes = sorted(objs.map { o -> Node in
            if let n = old[o.handle] { n.obj = o; return n }
            return Node(o)
        })
        if let parent { parent.children = nodes } else { roots = nodes }
        if parent == nil, let from = slideFrom {
            slideFrom = nil
            if Motion.allowed, let l = scroll.contentView.layer ?? { scroll.contentView.wantsLayer = true; return scroll.contentView.layer }() {
                let t = CATransition()
                t.type = .push
                t.subtype = from
                t.duration = 0.28
                t.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
                l.add(t, forKey: "slide")
            }
        }
        outline.reloadItem(parent, reloadChildren: true)
        restoreSelection(selected)
        if parent == nil { setEmptyHintVisible(roots.isEmpty) }
        if let h = pendingRename, let n = nodes.first(where: { $0.obj.handle == h }) {
            pendingRename = nil
            let row = outline.row(forItem: n)
            if row >= 0 {
                outline.selectRowIndexes([row], byExtendingSelection: false)
                outline.scrollRowToVisible(row)
                beginRename(row: row)
            }
        }
    }

    private func restoreSelection(_ handles: Set<UInt32>) {
        guard !handles.isEmpty else { return }
        var rows = IndexSet()
        for r in 0..<outline.numberOfRows {
            if let n = outline.item(atRow: r) as? Node, handles.contains(n.obj.handle) { rows.insert(r) }
        }
        outline.selectRowIndexes(rows, byExtendingSelection: false)
    }

    private func contentsChanged(_ folder: FolderRef) {
        guard case .ready = controller.state else { return }
        // Reloading ends an inline rename; catch up when editing finishes.
        if outline.editedRow >= 0 { reloadAfterEditing = true; return }
        if folder == currentFolder { reloadCurrent(); return }
        if let n = findNode(handle: folder.handle, in: roots), n.children != nil { load(n) }
    }

    private func findNode(handle: UInt32, in nodes: [Node]) -> Node? {
        for n in nodes {
            if n.obj.handle == handle { return n }
            if let kids = n.children, let f = findNode(handle: handle, in: kids) { return f }
        }
        return nil
    }

    private func updatePathControl() {
        pathControl.pathItems = path.enumerated().map { i, c in
            let item = NSPathControlItem()
            item.title = c.name
            let img = i == 0 && controller.confinedFolder == nil
                ? symbol("externaldrive") : FileTypes.folderIcon
            img?.size = NSSize(width: 16, height: 16)
            item.image = img
            return item
        }
    }

    private func updateNav() {
        navControl.setEnabled(!backStack.isEmpty, forSegment: 0)
        navControl.setEnabled(!forwardStack.isEmpty, forSegment: 1)
    }

    private func updateStatus() {
        guard rootsLoaded else { status.stringValue = ""; return }
        let n = roots.count
        status.stringValue = n == 1 ? "1 item" : "\(n) items"
    }

    @objc private func navClicked(_ sender: NSSegmentedControl) {
        if sender.selectedSegment == 0 { goBack(sender) } else { goForward(sender) }
    }

    @objc func goBack(_ sender: Any?) {
        guard let p = backStack.popLast() else { return }
        forwardStack.append(path)
        slideFrom = .fromLeft
        show(p)
    }

    @objc func goForward(_ sender: Any?) {
        guard let p = forwardStack.popLast() else { return }
        backStack.append(path)
        slideFrom = .fromRight
        show(p)
    }

    @objc func enclosingFolder(_ sender: Any?) {
        guard path.count > 1 else { return }
        navigate(to: Array(path.dropLast()))
    }

    @objc private func pathClicked(_ sender: NSPathControl) {
        guard let item = sender.clickedPathItem, let i = sender.pathItems.firstIndex(of: item) else { return }
        navigate(to: Array(path.prefix(i + 1)))
    }

    @objc private func storageChosen(_ sender: NSPopUpButton) {
        guard let s = controller.storages.first(where: { $0.id == UInt32(sender.selectedTag()) }) else { return }
        navigate(to: [Crumb(ref: FolderRef(storage: s.id, handle: MTPSession.root), name: storageName(s))])
    }

    @objc private func tryAgain(_ sender: Any?) { controller.devicesChanged() }

    @objc func reload(_ sender: Any?) {
        controller.refreshStorages()
        reloadCurrent()
    }

    /// Opens a folder row (navigates into it) by handle; used by the screenshot tool.
    public func openFolder(named name: String) {
        guard let n = roots.first(where: { $0.obj.name == name && $0.obj.isFolder }) else { return }
        enter(n)
    }

    /// Expands a folder row in place; used by the screenshot tool.
    public func expandFolder(named name: String) {
        guard let n = roots.first(where: { $0.obj.name == name && $0.obj.isFolder }) else { return }
        outline.expandItem(n)
    }

    private func enter(_ n: Node) {
        // A folder's path is the current path plus every expanded ancestor down to it.
        var chain: [Node] = [n]
        var p = outline.parent(forItem: n) as? Node
        while let x = p { chain.insert(x, at: 0); p = outline.parent(forItem: x) as? Node }
        navigate(to: path + chain.map { Crumb(ref: $0.folder, name: $0.obj.name) })
    }

    private func openSelection() {
        let nodes = selectedNodes()
        if nodes.count == 1, nodes[0].obj.isFolder { enter(nodes[0]); return }
        let files = nodes.filter { !$0.obj.isFolder }.map(\.obj)
        if !files.isEmpty { copyToMac(files, into: downloadsURL) }
    }

    @objc private func rowDoubleClicked(_ sender: Any?) {
        let row = outline.clickedRow
        guard row >= 0, let n = outline.item(atRow: row) as? Node else { return }
        if n.obj.isFolder { enter(n) } else { copyToMac([n.obj], into: downloadsURL) }
    }

    // MARK: - Data source / delegate

    private func sorted(_ nodes: [Node]) -> [Node] {
        let d = outline.sortDescriptors.first ?? NSSortDescriptor(key: "name", ascending: true)
        let asc = d.ascending
        return nodes.sorted { a, b in
            if a.obj.isFolder != b.obj.isFolder { return a.obj.isFolder }
            let byName = a.obj.name.localizedStandardCompare(b.obj.name)
            var r: ComparisonResult
            switch d.key {
            case "date": r = compare(a.obj.modified ?? .distantPast, b.obj.modified ?? .distantPast)
            case "size": r = compare(a.obj.size, b.obj.size)
            case "kind": r = FileTypes.kind(a.obj).localizedStandardCompare(FileTypes.kind(b.obj))
            default: r = byName
            }
            if r == .orderedSame { return byName == .orderedAscending }
            return asc ? r == .orderedAscending : r == .orderedDescending
        }
    }

    private func compare<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult {
        a < b ? .orderedAscending : a > b ? .orderedDescending : .orderedSame
    }

    public func outlineView(_ ov: NSOutlineView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        let selected = Set(selectedNodes().map(\.obj.handle))
        func resort(_ ns: [Node]) -> [Node] {
            sorted(ns).map { n in n.children = n.children.map(resort); return n }
        }
        roots = resort(roots)
        outline.reloadData()
        restoreSelection(selected)
    }

    public func outlineView(_ ov: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let n = item as? Node else { return roots.count }
        guard let kids = n.children else { load(n); return 0 }
        return kids.count
    }

    public func outlineView(_ ov: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? Node)?.children?[index] ?? roots[index]
    }

    public func outlineView(_ ov: NSOutlineView, typeSelectStringFor col: NSTableColumn?, item: Any) -> String? {
        col == nil || col?.identifier == .name ? (item as? Node)?.obj.name : nil
    }

    public func outlineView(_ ov: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? Node)?.obj.isFolder ?? false }

    public func outlineView(_ ov: NSOutlineView, viewFor col: NSTableColumn?, item: Any) -> NSView? {
        guard let col, let n = item as? Node else { return nil }
        let cell = ov.makeView(withIdentifier: col.identifier, owner: self) as? NSTableCellView ?? makeCell(col.identifier)
        let o = n.obj
        switch col.identifier {
        case .name:
            cell.textField?.stringValue = o.name
            cell.imageView?.image = FileTypes.icon(o)
        case .date:
            cell.textField?.stringValue = o.modified.map { dateFormatter.string(from: $0) } ?? "--"
        case .size:
            cell.textField?.stringValue = o.isFolder ? "--" : bytes(o.size)
        default:
            cell.textField?.stringValue = FileTypes.kind(o)
        }
        return cell
    }

    private func makeCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = id
        let tf = NSTextField(labelWithString: "")
        tf.translatesAutoresizingMaskIntoConstraints = false
        tf.lineBreakMode = .byTruncatingMiddle
        tf.font = .systemFont(ofSize: 13)
        cell.addSubview(tf)
        cell.textField = tf
        var cs = [tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                  tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4)]
        if id == .name {
            let iv = NSImageView()
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.imageScaling = .scaleProportionallyUpOrDown
            cell.addSubview(iv)
            cell.imageView = iv
            tf.isEditable = true
            tf.delegate = self
            cs += [iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                   iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                   iv.widthAnchor.constraint(equalToConstant: 16), iv.heightAnchor.constraint(equalToConstant: 16),
                   tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6)]
        } else {
            tf.textColor = .secondaryLabelColor
            tf.lineBreakMode = .byTruncatingTail
            if id == .size { tf.alignment = .right }
            cs.append(tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4))
        }
        NSLayoutConstraint.activate(cs)
        return cell
    }

    // MARK: Drag in (Finder -> phone)

    public func outlineView(_ ov: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?,
                            proposedChildIndex index: Int) -> NSDragOperation {
        guard case .ready = controller.state, currentFolder != nil else { return [] }
        // Only drags from other apps (Finder) copy to the phone. A drag that starts in Ferry itself, such as a file
        // being dragged out of this list to the Desktop, must never light the list up.
        if info.draggingSource != nil { return [] }
        if let n = item as? Node, n.obj.isFolder, index == NSOutlineViewDropOnItemIndex { return .copy }
        ov.setDropItem(nil, dropChildIndex: NSOutlineViewDropOnItemIndex)
        return .copy
    }

    public func outlineView(_ ov: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty, let target = (item as? Node).flatMap({ $0.obj.isFolder ? $0.folder : nil }) ?? currentFolder else { return false }
        copyToPhone(urls, into: target)
        return true
    }

    // MARK: Drag out (phone -> Finder)

    public func outlineView(_ ov: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let n = item as? Node else { return nil }
        let type: UTType = n.obj.isFolder ? .folder : (FileTypes.type(for: n.obj.name) ?? .data)
        let p = NSFilePromiseProvider(fileType: type.identifier, delegate: promiseWriter)
        p.userInfo = n.obj
        return p
    }

    fileprivate var queueForPromises: OperationQueue { promiseQueue }

    // MARK: Inline rename

    private func beginRename(row: Int) {
        window?.makeFirstResponder(outline)
        outline.editColumn(0, row: row, with: nil, select: true)
    }

    public func controlTextDidBeginEditing(_ obj: Notification) {
        editingOriginal = (obj.object as? NSTextField)?.stringValue
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.cancelOperation(_:)) {
            if let o = editingOriginal { control.stringValue = o }
            editingOriginal = nil
            control.abortEditing()
            window?.makeFirstResponder(outline)
            return true
        }
        return false
    }

    public func controlTextDidEndEditing(_ obj: Notification) {
        guard let tf = obj.object as? NSTextField else { return }
        let original = editingOriginal
        editingOriginal = nil
        if reloadAfterEditing {
            reloadAfterEditing = false
            DispatchQueue.main.async { [weak self] in self?.reloadCurrent() }
        }
        let row = outline.row(for: tf)
        guard row >= 0, let n = outline.item(atRow: row) as? Node else { return }
        let newName = tf.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard original != nil, !newName.isEmpty, newName != n.obj.name, !newName.contains("/") else {
            tf.stringValue = n.obj.name
            return
        }
        controller.rename(n.obj, to: newName) { [weak self] err in
            if let err {
                tf.stringValue = n.obj.name
                self?.showError("Couldn’t rename “\(n.obj.name)”.", err)
            }
        }
    }

    // MARK: - Selection

    private func selectedNodes() -> [Node] {
        let clicked = outline.clickedRow
        if clicked >= 0, !outline.selectedRowIndexes.contains(clicked) {
            return [outline.item(atRow: clicked) as? Node].compactMap { $0 }
        }
        return outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? Node }
    }

    /// Top-level objects of the current folder (as last listed).
    public var currentObjects: [MTPObject] { roots.map(\.obj) }

    /// Selects rows of the current folder by handle.
    public func select(_ objs: [MTPObject]) {
        restoreSelection(Set(objs.map(\.handle)))
    }

    // MARK: - Copying (the one path used by drop, menus and automation)

    /// Copies Mac files and folders into a phone folder.
    public func copyToPhone(_ urls: [URL], into folder: FolderRef) {
        guard case .ready = controller.state, !urls.isEmpty else { return }
        controller.upload(urls, to: folder)
    }

    /// Copies phone files and folders into a Mac folder.
    public func copyToMac(_ objs: [MTPObject], into dir: URL) {
        guard case .ready = controller.state, !objs.isEmpty else { return }
        controller.download(objs, into: dir)
    }

    private var downloadsURL: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
    }

    // MARK: - Menu actions

    private var isReady: Bool { if case .ready = controller.state { return currentFolder != nil }; return false }

    public func validateToolbarItem(_ item: NSToolbarItem) -> Bool { isReady }

    public func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let sel = item.action
        if sel == #selector(goBack(_:)) { return !backStack.isEmpty }
        if sel == #selector(goForward(_:)) { return !forwardStack.isEmpty }
        if sel == #selector(enclosingFolder(_:)) { return path.count > 1 }
        guard isReady else { return false }
        let count = selectedNodes().count
        if sel == #selector(downloadToDownloads(_:)) || sel == #selector(downloadTo(_:)) || sel == #selector(deleteSelection(_:)) {
            return count > 0
        }
        if sel == #selector(renameSelection(_:)) { return count == 1 }
        return true
    }

    @objc func downloadToDownloads(_ sender: Any?) {
        copyToMac(selectedNodes().map(\.obj), into: downloadsURL)
    }

    @objc func downloadTo(_ sender: Any?) {
        let objs = selectedNodes().map(\.obj)
        guard !objs.isEmpty, let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Download"
        panel.message = objs.count == 1 ? "Choose where to save “\(objs[0].name)”." : "Choose where to save \(objs.count) items."
        panel.beginSheetModal(for: window) { [weak self] r in
            guard r == .OK, let url = panel.url else { return }
            self?.copyToMac(objs, into: url)
        }
    }

    @objc func copyToPhoneChoosing(_ sender: Any?) {
        guard let window, let folder = currentFolder else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Copy"
        panel.message = "Choose files and folders to copy to “\(path.last?.name ?? "")”."
        panel.beginSheetModal(for: window) { [weak self] r in
            guard r == .OK else { return }
            self?.copyToPhone(panel.urls, into: folder)
        }
    }

    @objc func renameSelection(_ sender: Any?) {
        guard let n = selectedNodes().first else { return }
        let row = outline.row(forItem: n)
        if row >= 0 {
            outline.selectRowIndexes([row], byExtendingSelection: false)
            beginRename(row: row)
        }
    }

    @objc func deleteSelection(_ sender: Any?) {
        let objs = selectedNodes().map(\.obj)
        guard !objs.isEmpty, let window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = objs.count == 1 ? "Delete “\(objs[0].name)” from the phone? This can't be undone."
                                            : "Delete \(objs.count) items from the phone? This can't be undone."
        alert.informativeText = objs.contains(where: \.isFolder) ? "Folders are deleted with everything inside them." : ""
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] r in
            guard r == .alertFirstButtonReturn else { return }
            self?.controller.delete(objs) { err in
                if let err { self?.showError("Couldn’t delete.", err) }
            }
        }
    }

    @objc func newFolder(_ sender: Any?) {
        guard isReady, let folder = currentFolder else { return }
        let names = Set(roots.map(\.obj.name))
        var name = "untitled folder"
        var i = 2
        while names.contains(name) { name = "untitled folder \(i)"; i += 1 }
        controller.makeFolder(named: name, in: folder) { [weak self] r in
            switch r {
            case .success(let o): self?.pendingRename = o.handle
            case .failure(let e): self?.showError("Couldn’t create a folder.", e)
            }
        }
    }

    @objc func stopTransfers(_ sender: Any?) { controller.cancelAllTransfers() }

    private func showError(_ title: String, _ error: Error) {
        guard !automationMode, let window else { NSLog("%@ %@", title, "\(error)"); return }
        let a = NSAlert()
        a.messageText = title
        a.informativeText = "\(error)\n\nCheck that the phone is unlocked and still connected, then try again."
        if window.attachedSheet == nil { a.beginSheetModal(for: window) } else { a.runModal() }
    }

    private func askConflict(_ q: ConflictQuestion) -> (ConflictChoice, applyToAll: Bool) {
        if automationMode { return (.skip, true) }
        let a = NSAlert()
        a.messageText = "“\(q.name)” already exists on the \(q.toPhone ? "phone" : "Mac"). Replace it?"
        a.informativeText = q.isFolder ? "Replacing a folder replaces everything inside it." : ""
        a.addButton(withTitle: "Replace")
        a.addButton(withTitle: "Skip")
        a.showsSuppressionButton = true
        a.suppressionButton?.title = "Apply to all"
        let r = a.runModal()
        return (r == .alertFirstButtonReturn ? .replace : .skip, a.suppressionButton?.state == .on)
    }

    // MARK: - Transfer bar

    private func transfersChanged() {
        let s = controller.summary()
        if s.active {
            if !batchRunning {
                batchRunning = true
                hideWork?.cancel()
                bar.setFinished(false)
                setBarVisible(true)
            }
            if timer == nil {
                timer = Timer.scheduledTimer(timeInterval: 0.1, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
            }
            updateBar(s)
        } else if batchRunning {
            batchRunning = false
            // A copy holds Phone Files on its route; once it's done, take a better one if there is one (the phone's
            // own file mode on the USB ahead of the same phone over the link).
            controller.devicesChanged()
            timer?.invalidate()
            timer = nil
            finishBar(s)
            let files = controller.transfers.filter { !$0.isFolder }
            onBatchFinished?(s, files)
        }
    }

    private var ticks = 0
    @objc private func tick() {
        ticks += 1
        if ticks % 30 == 0 { releaseFreeMemory() }      // every 3 s while copying
        let s = controller.summary()
        if s.active { updateBar(s) } else { transfersChanged() }
    }

    /// The speed shown: the last 3 s, not the average since the start (12-13: read 500, then sank for minutes).
    private var meter = RateMeter()

    private func updateBar(_ s: TransferSummary) {
        meter.add(now: s.elapsed, moved: Int64(s.bytesDone))
        let speed = meter.rate ?? 0, left = meter.secondsLeft(remaining: Int64(s.bytesTotal) - Int64(s.bytesDone))
        let toPhone = (s.current ?? controller.transfers.first)?.direction != .toMac
        bar.icon.image = symbol(toPhone ? "arrow.up.circle" : "arrow.down.circle", size: 22)
        let dest = toPhone ? "phone" : "Mac"
        if let c = s.current {
            bar.line1.stringValue = "Copying “\(c.name)” to \(dest)"
        } else {
            bar.line1.stringValue = "Preparing to copy to \(dest)…"
        }
        var parts = ["\(bytes(s.bytesDone)) of \(bytes(s.bytesTotal))"]
        if speed > 0 { parts.append("\(bytes(UInt64(speed)))/s") }
        if let left { parts.append("about \(duration(left)) left") }
        if s.filesTotal > 1 { parts.append("file \(min(s.filesDone + 1, s.filesTotal)) of \(s.filesTotal)") }
        bar.line2.stringValue = parts.joined(separator: " · ")
        let fraction = s.bytesTotal > 0 ? Double(s.bytesDone) / Double(s.bytesTotal) : 0
        bar.progress.doubleValue = fraction
        // The island is narrower: the file count goes with the name, and the rest stays short.
        var short = ["\(bytes(s.bytesDone)) of \(bytes(s.bytesTotal))"]
        if speed > 0 { short.append("\(bytes(UInt64(speed)))/s") }
        if let left { short.append("\(duration(left)) left") }
        let count = s.filesTotal > 1 ? "  \(min(s.filesDone + 1, s.filesTotal))/\(s.filesTotal)" : ""
        island.update(fraction: fraction, title: (s.current?.name ?? "Preparing…") + count,
                      detail: short.joined(separator: " · "), toPhone: toPhone)
    }

    private func finishBar(_ s: TransferSummary) {
        releaseFreeMemorySoon()
        bar.setFinished(true)
        let files = s.filesDone == 1 ? "1 file" : "\(s.filesDone) files"
        if let f = s.failed.first {
            bar.icon.image = symbol("exclamationmark.triangle", size: 22)
            bar.icon.contentTintColor = .systemOrange
            var msg = ""
            if case .failed(let m) = f.status { msg = m }
            bar.line1.stringValue = "\(s.failed.count) didn't copy: \(msg)"
            bar.line2.stringValue = "Copied \(files) (\(bytes(s.bytesDone))). Copy the rest again."
        } else if s.cancelled > 0 {
            bar.icon.image = symbol("stop.circle", size: 22)
            bar.icon.contentTintColor = .secondaryLabelColor
            bar.line1.stringValue = "Stopped"
            bar.line2.stringValue = "Copied \(files) of \(s.filesTotal)"
        } else {
            bar.icon.image = symbol("checkmark.circle.fill", size: 22)
            bar.icon.contentTintColor = .systemGreen
            bar.line1.stringValue = "Copied \(files) (\(bytes(s.bytesDone))) in \(duration(s.elapsed))"
            bar.line2.stringValue = s.skipped > 0 ? "\(s.skipped) skipped" : ""
        }
        Motion.centreAnchor(bar.icon)
        Motion.pop(bar.icon.layer)
        island.finish(ok: s.failed.isEmpty && s.cancelled == 0, title: bar.line1.stringValue)
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.batchRunning else { return }
            self.setBarVisible(false)
            self.bar.icon.contentTintColor = .controlAccentColor
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (s.failed.isEmpty ? 4 : 8), execute: work)
    }

    private func setBarVisible(_ v: Bool) {
        status.isHidden = v
        scrollBottomToStatus.isActive = !v
        scrollBottomToBar.isActive = v
        if v {
            bar.isHidden = false          // at once: the Stop button must be usable immediately
            guard Motion.allowed else { return }
            bar.wantsLayer = true
            let slide = CASpringAnimation(keyPath: "transform.translation.y")
            slide.fromValue = -bar.bounds.height
            slide.toValue = 0
            slide.damping = 16
            slide.stiffness = 260
            slide.duration = slide.settlingDuration
            bar.layer?.add(slide, forKey: "slide")
            Motion.fade(bar, visible: true, duration: 0.2)
        } else {
            Motion.fade(bar, visible: false, duration: 0.3)
        }
    }

    private func setEmptyHintVisible(_ v: Bool) {
        guard v != !emptyHint.isHidden else { return }
        if v {
            Motion.fade(emptyHint, visible: true, duration: 0.35)
            if let icon = emptyHint.views.first, icon.layer?.animation(forKey: "float") == nil {
                icon.wantsLayer = true
                Motion.float(icon.layer)
            }
        } else {
            emptyHint.isHidden = true
        }
    }

    private func setDropGlow(_ on: Bool) {
        let accent = NSColor.controlAccentColor
        CATransaction.begin()
        CATransaction.setAnimationDuration(Motion.allowed ? 0.18 : 0)
        dropGlow.frame = scroll.bounds.insetBy(dx: 4, dy: 4)
        dropGlow.borderColor = accent.cgColor
        dropGlow.shadowColor = accent.cgColor
        dropGlow.backgroundColor = accent.withAlphaComponent(0.06).cgColor
        dropGlow.opacity = on ? 1 : 0
        CATransaction.commit()
    }

    private func duration(_ secs: Double) -> String {
        if secs < 60 { return "\(max(1, Int(secs.rounded()))) s" }
        let f = DateComponentsFormatter()
        f.unitsStyle = .short
        f.allowedUnits = secs < 3600 ? [.minute, .second] : [.hour, .minute]
        f.maximumUnitCount = 2
        return f.string(from: secs) ?? "\(Int(secs)) s"
    }

    // MARK: - Window

    public func windowWillClose(_ notification: Notification) {
        timer?.invalidate(); timer = nil
        island.close()
    }

    /// Screenshot hook: shows the notch island with the current copy, collapsed or open.
    /// For the hover test: the island's window (when on screen) and whether it is open.
    public var islandForTest: (window: NSWindow?, open: Bool, hits: String) { (island.snapshotWindow, island.isOpen, "tracking area \(island.trackerHits), global \(island.globalHits), local \(island.localHits)") }

    public func showIslandForSnapshot(expanded: Bool) -> NSWindow? {
        island.showForSnapshot(expanded: expanded)
        return island.snapshotWindow
    }
}

/// Writes drag-out file promises. Called on its own queue; the copy itself runs through PhoneController on main.
/// The storage bar. A level indicator is a control and can track the mouse; this one only shows a reading,
/// so clicks and drags on it do nothing (its tooltip still works).
final class StorageGauge: NSLevelIndicator {
    override func mouseDown(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }
}

final class PromiseWriter: NSObject, NSFilePromiseProviderDelegate {
    private weak var owner: MainWindowController?
    private let queue: OperationQueue

    init(owner: MainWindowController) {
        self.owner = owner
        self.queue = owner.queueForPromises
    }

    func filePromiseProvider(_ p: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        (p.userInfo as? MTPObject)?.name ?? "Untitled"
    }

    func operationQueue(for p: NSFilePromiseProvider) -> OperationQueue { queue }

    func filePromiseProvider(_ p: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
        guard let obj = p.userInfo as? MTPObject else { completionHandler(MTPError.noDevice); return }
        DispatchQueue.main.async { [weak owner] in
            guard let c = owner?.controller else { completionHandler(MTPError.noDevice); return }
            c.download(obj, toExactly: url) { err in completionHandler(err) }
        }
    }
}

// MARK: - Memory

/// Hands pages that malloc has freed but still holds back to macOS. Short-lived allocations (listings, labels,
/// progress updates) leave whole pages empty but dirty, and those count against the app until returned.
/// This is what the system does under memory pressure; doing it at quiet moments keeps the footprint honest.
func releaseFreeMemory() { malloc_zone_pressure_relief(nil, 0) }

/// The same, once the current burst of work (and its autorelease pool) has finished.
func releaseFreeMemorySoon() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { releaseFreeMemory() }
}
