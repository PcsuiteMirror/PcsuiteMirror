import AppKit
import Combine
import QuickLookUI
import SwiftUI

/// The phone file browser page. AppKit throughout: Finder-like selection, whole-row
/// dragging, multi-file promises, dropping onto a folder, in-place renaming and
/// Quick Look all come with NSTableView / NSCollectionView and the responder chain.
struct FileBrowserContentView: NSViewControllerRepresentable {
    let app: AppModel
    let model: FileBrowserModel
    @Binding var showTransferPanel: Bool

    func makeNSViewController(context: Context) -> FileBrowserViewController {
        FileBrowserViewController(app: app, model: model)
    }

    func updateNSViewController(_ vc: FileBrowserViewController, context: Context) {
        vc.onTransfers = { toggle in showTransferPanel = toggle ? !showTransferPanel : true }
    }

    /// Take the space offered; the bars' own widths must not push the window wider.
    func sizeThatFits(_ proposal: ProposedViewSize, nsViewController: FileBrowserViewController,
                      context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 700, height: 500))
    }
}

final class FileBrowserViewController: NSViewController {
    private enum SortField: String, CaseIterable {
        case name, size, date
        var title: String {
            switch self {
            case .name: return L("Name")
            case .size: return L("Size")
            case .date: return L("Date Modified")
            }
        }
    }

    let app: AppModel
    let model: FileBrowserModel
    /// true = toggle the transfer panel, false = show it.
    var onTransfers: ((Bool) -> Void)?

    // What is on screen: `model.files`, filtered and sorted, folders first.
    private var rows: [PhoneFile] = []
    private var sourceFiles: [PhoneFile] = []
    private var selectedIDs = Set<PhoneFile.ID>()
    private var filter = ""
    private var shownPlace: BrowserPlace?
    private var wasConnected = false
    private var lastPush = 0
    /// Programmatic selection changes must not be read back as the user's.
    private var applying = false
    private var renaming = false
    /// Folder just left by going up or back: selected again once its parent loads.
    private var cameFrom: PhoneFile.ID?
    private var subscriptions = Set<AnyCancellable>()
    private lazy var promises = PhoneFilePromises(model: model)

    private let defaults = UserDefaults.standard
    private var isGrid: Bool { defaults.string(forKey: "fileBrowser.viewMode") == "grid" }
    private var sortField: SortField {
        SortField(rawValue: defaults.string(forKey: "fileBrowser.sort") ?? "") ?? .name
    }
    private var sortAscending: Bool { defaults.object(forKey: "fileBrowser.sortAscending") as? Bool ?? true }

    // Views
    private let table = FileTableView()
    private let grid = FileCollectionView()
    private let tableScroll = NSScrollView()
    private let gridScroll = NSScrollView()
    private let dropOutline = DropOutlineView()
    private let spinner = NSProgressIndicator()
    private let emptyLabel = NSTextField(labelWithString: L("Empty"))
    private var messageHost = NSHostingView(rootView: AnyView(EmptyView()))
    private var noticeHost = NSHostingView(rootView: AnyView(EmptyView()))
    private var shownMessage: String?
    private let pathControl = NSPathControl()
    private let searchField = NSSearchField()
    private let viewSwitch = NSSegmentedControl()
    private let summaryLabel = NSTextField(labelWithString: "")
    private let storageLabel = NSTextField(labelWithString: "")
    private let progressBar = NSProgressIndicator()
    private let progressButton = NSButton()
    private lazy var backButton = iconButton("chevron.left", L("Back"), #selector(goBack), key: "[")
    private lazy var forwardButton = iconButton("chevron.right", L("Forward"), #selector(goForward), key: "]")
    private lazy var refreshButton = iconButton("arrow.clockwise", L("Refresh"), #selector(refresh), key: "r")
    private lazy var newFolderButton = iconButton("folder.badge.plus", L("New Folder"), #selector(newFolder), key: "n", shift: true)
    private lazy var copyButton = iconButton("doc.on.doc", L("Copy (paste in Finder)"), #selector(copy(_:)))
    private lazy var downloadButton = iconButton("arrow.down.circle", L("Download to a chosen folder…"), #selector(download))
    private lazy var deleteButton = iconButton("trash", L("Delete"), #selector(delete(_:)))
    private lazy var transfersButton = iconButton("arrow.up.arrow.down", L("Transfers"), #selector(toggleTransfers))
    private let sendButton = NSButton()

    // Quick Look
    private var previewItems: [PreviewItem] = []
    private var previewObservation: NSKeyValueObservation?
    private weak var previewPanel: QLPreviewPanel?

    init(app: AppModel, model: FileBrowserModel) {
        self.app = app
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: Building

    private func iconButton(_ symbol: String, _ help: String, _ action: Selector,
                            key: String = "", shift: Bool = false) -> NSButton {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: help) ?? NSImage()
        let b = NSButton(image: image, target: self, action: action)
        b.isBordered = false
        b.toolTip = help
        b.setAccessibilityLabel(help)
        b.keyEquivalent = key
        b.keyEquivalentModifierMask = shift ? [.command, .shift] : .command
        b.widthAnchor.constraint(equalToConstant: 24).isActive = true
        return b
    }

    private func bar(_ leading: [NSView], _ trailing: [NSView], height: CGFloat, spacing: CGFloat) -> NSView {
        let stack = NSStackView()
        stack.spacing = spacing
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        stack.setViews(leading, in: .leading)
        stack.setViews(trailing, in: .trailing)
        stack.heightAnchor.constraint(equalToConstant: height).isActive = true
        stack.setClippingResistancePriority(.defaultLow, for: .horizontal)
        return stack
    }

    private func fill(_ child: NSView, in parent: NSView, inset: CGFloat = 0) {
        child.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(child)
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: inset),
            child.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -inset),
            child.topAnchor.constraint(equalTo: parent.topAnchor, constant: inset),
            child.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -inset),
        ])
    }

    override func loadView() {
        buildTable()
        buildGrid()

        pathControl.pathStyle = .standard
        pathControl.isEditable = false
        pathControl.target = self
        pathControl.action = #selector(pathClicked)
        pathControl.setContentHuggingPriority(.init(1), for: .horizontal)
        pathControl.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        searchField.placeholderString = L("Filter current folder")
        searchField.target = self
        searchField.action = #selector(filterChanged)
        searchField.sendsSearchStringImmediately = true
        searchField.widthAnchor.constraint(equalToConstant: 186).isActive = true
        viewSwitch.segmentCount = 2
        for (i, symbol, title) in [(0, "list.bullet", L("List")), (1, "square.grid.2x2", L("Grid"))] {
            viewSwitch.setImage(NSImage(systemSymbolName: symbol, accessibilityDescription: title), forSegment: i)
            viewSwitch.setToolTip(title, forSegment: i)
        }
        viewSwitch.selectedSegment = isGrid ? 1 : 0
        viewSwitch.target = self
        viewSwitch.action = #selector(viewModeChanged)
        let pathBar = bar([backButton, forwardButton, pathControl], [searchField, viewSwitch], height: 40, spacing: 8)

        sendButton.title = L("Send Files")
        sendButton.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: nil)
        sendButton.imagePosition = .imageLeading
        sendButton.bezelStyle = .rounded
        sendButton.controlSize = .small
        sendButton.bezelColor = .controlAccentColor
        sendButton.keyEquivalent = "u"
        sendButton.keyEquivalentModifierMask = [.command, .shift]
        sendButton.target = self
        sendButton.action = #selector(sendFiles)
        let actionBar = bar([refreshButton, newFolderButton, copyButton, downloadButton, sendButton],
                            [deleteButton, transfersButton], height: 38, spacing: 12)

        for label in [summaryLabel, storageLabel] {
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            label.textColor = .secondaryLabelColor
        }
        progressBar.controlSize = .small
        progressBar.minValue = 0
        progressBar.maxValue = 1
        progressBar.widthAnchor.constraint(equalToConstant: 70).isActive = true
        progressButton.isBordered = false
        progressButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        progressButton.lineBreakMode = .byTruncatingMiddle
        progressButton.toolTip = L("Open transfers")
        progressButton.target = self
        progressButton.action = #selector(showTransfers)
        progressButton.widthAnchor.constraint(lessThanOrEqualToConstant: 220).isActive = true
        let statusBar = bar([summaryLabel, storageLabel], [progressBar, progressButton], height: 26, spacing: 12)

        let content = NSView()
        fill(tableScroll, in: content)
        fill(gridScroll, in: content)
        dropOutline.wantsLayer = true
        dropOutline.isHidden = true
        fill(dropOutline, in: content, inset: 4)
        spinner.style = .spinning
        spinner.isDisplayedWhenStopped = false
        emptyLabel.textColor = .secondaryLabelColor
        for v in [spinner, emptyLabel, messageHost] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
            v.centerXAnchor.constraint(equalTo: content.centerXAnchor).isActive = true
            v.centerYAnchor.constraint(equalTo: content.centerYAnchor).isActive = true
        }
        messageHost.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor, constant: -32).isActive = true

        let column = NSStackView(views: [pathBar, actionBar, separator(), content, noticeHost, separator(), statusBar])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 0
        column.detachesHiddenViews = true
        for v in column.arrangedSubviews {
            v.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        }
        content.setContentHuggingPriority(.init(1), for: .vertical)
        content.setContentCompressionResistancePriority(.init(1), for: .vertical)
        noticeHost.isHidden = true
        view = column
    }

    private func separator() -> NSView {
        let box = NSBox()
        box.boxType = .separator
        return box
    }

    private func buildTable() {
        for (id, title, width, minWidth) in [(SortField.name, L("Name"), 380.0, 160.0),
                                             (.size, L("Size"), 90, 60), (.date, L("Date Modified"), 170, 110)] {
            let c = NSTableColumn(identifier: .init(id.rawValue))
            c.title = title
            c.width = width
            c.minWidth = minWidth
            c.sortDescriptorPrototype = NSSortDescriptor(key: id.rawValue, ascending: true)
            c.resizingMask = id == .name ? [.autoresizingMask, .userResizingMask] : .userResizingMask
            if id == .size { c.headerCell.alignment = .right }
            table.addTableColumn(c)
        }
        table.style = .inset
        table.rowHeight = 28
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.autosaveName = "PhoneFiles"
        table.autosaveTableColumns = true
        table.sortDescriptors = [NSSortDescriptor(key: sortField.rawValue, ascending: sortAscending)]
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(tableDoubleClicked)
        table.onKey = { [weak self] in self?.handle($0) }
        table.registerForDraggedTypes([.fileURL])
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.setDraggingSourceOperationMask([], forLocal: true)
        table.menu = contextMenu()
        tableScroll.documentView = table
        tableScroll.hasVerticalScroller = true
        tableScroll.autohidesScrollers = true
    }

    private func buildGrid() {
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = NSSize(width: 118, height: 116)
        layout.minimumInteritemSpacing = 10
        layout.minimumLineSpacing = 12
        layout.sectionInset = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        grid.collectionViewLayout = layout
        grid.isSelectable = true
        grid.allowsMultipleSelection = true
        grid.allowsEmptySelection = true
        grid.register(FileGridItem.self, forItemWithIdentifier: FileGridItem.identifier)
        grid.dataSource = self
        grid.delegate = self
        grid.onKey = { [weak self] in self?.handle($0) }
        grid.onDoubleClick = { [weak self] in self?.openRow($0.item) }
        grid.registerForDraggedTypes([.fileURL])
        grid.setDraggingSourceOperationMask(.copy, forLocal: false)
        grid.setDraggingSourceOperationMask([], forLocal: true)
        grid.menu = contextMenu()
        gridScroll.documentView = grid
        gridScroll.hasVerticalScroller = true
        gridScroll.autohidesScrollers = true
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        wasConnected = app.isConnected
        lastPush = app.pushGeneration
        // objectWillChange fires before the change, and progress ticks constantly.
        model.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.modelChanged() }
            .store(in: &subscriptions)
        app.objectWillChange
            .throttle(for: .milliseconds(150), scheduler: DispatchQueue.main, latest: true)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.appChanged() }
            .store(in: &subscriptions)
        model.thumbnails.$images
            .throttle(for: .milliseconds(100), scheduler: DispatchQueue.main, latest: true)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateVisibleThumbnails() }
            .store(in: &subscriptions)
        modelChanged()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if model.files.isEmpty { model.reload() }
        if model.albums.isEmpty { model.reloadAlbums() }
        focusList()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        if let previewPanel { previewPanel.orderOut(nil) }
    }

    // MARK: State → views

    private var activeList: NSView { isGrid ? grid : table }
    private func focusList() { view.window?.makeFirstResponder(activeList) }

    private func appChanged() {
        if app.isConnected != wasConnected {
            wasConnected = app.isConnected
            selectedIDs = []
            model.reload()
            model.reloadAlbums()
        }
        if app.pushGeneration != lastPush {
            lastPush = app.pushGeneration
            model.reload()
        }
        updateContentState()
        updateControls()
    }

    private func modelChanged() {
        if shownPlace != model.place {
            if case .folder(let old)? = shownPlace, case .folder(let new) = model.place,
               new == BrowserPlace.storageRoot || old.hasPrefix(new + "/") {
                // Going up more than one level selects the folder on the way down.
                let below = new == BrowserPlace.storageRoot ? BrowserPlace.storagePrefix : new
                cameFrom = old.dropFirst(below.count).split(separator: "/").first.map { "\(below)/\($0)" }
            } else {
                cameFrom = nil
            }
            shownPlace = model.place
            selectedIDs = []
            filter = ""
            searchField.stringValue = ""
            updatePath()
        }
        if model.files != sourceFiles, !renaming {
            sourceFiles = model.files
            applyRows()
        }
        updateContentState()
        updateControls()
    }

    private func applyRows() {
        let q = filter.trimmingCharacters(in: .whitespaces)
        let shown = q.isEmpty ? sourceFiles : sourceFiles.filter { $0.displayName.localizedCaseInsensitiveContains(q) }
        rows = shown.filter(\.isDir).sorted(by: before) + shown.filter { !$0.isDir }.sorted(by: before)
        var reveal = false
        if let id = cameFrom, rows.contains(where: { $0.id == id }) {
            selectedIDs = [id]
            cameFrom = nil
            reveal = true
        }
        selectedIDs.formIntersection(rows.map(\.id))
        applying = true
        table.reloadData()
        grid.reloadData()
        applying = false
        applySelection(reveal: reveal)
    }

    private func applySelection(reveal: Bool = false) {
        let indexes = IndexSet(rows.indices.filter { selectedIDs.contains(rows[$0].id) })
        applying = true
        table.selectRowIndexes(indexes, byExtendingSelection: false)
        grid.selectionIndexPaths = Set(indexes.map { IndexPath(item: $0, section: 0) })
        applying = false
        if reveal, let first = indexes.first {
            if isGrid {
                grid.layoutSubtreeIfNeeded()
                grid.scrollToItems(at: [IndexPath(item: first, section: 0)], scrollPosition: .nearestHorizontalEdge)
            } else {
                table.scrollRowToVisible(first)
            }
        }
        selectionChanged()
    }

    private func before(_ a: PhoneFile, _ b: PhoneFile) -> Bool {
        switch sortField {
        case .size where a.size != b.size: return sortAscending == (a.size < b.size)
        case .date where a.date != b.date: return sortAscending == (a.date < b.date)
        default: break
        }
        let order = a.displayName.localizedStandardCompare(b.displayName)
        if order == .orderedSame { return a.path < b.path }
        return sortField == .name && !sortAscending ? order == .orderedDescending : order == .orderedAscending
    }

    private func setSort(_ field: SortField, ascending: Bool) {
        defaults.set(field.rawValue, forKey: "fileBrowser.sort")
        defaults.set(ascending, forKey: "fileBrowser.sortAscending")
        applyRows()
    }

    private var selectedFiles: [PhoneFile] { rows.filter { selectedIDs.contains($0.id) } }

    private func userSelected(_ indexes: some Sequence<Int>) {
        selectedIDs = Set(indexes.filter(rows.indices.contains).map { rows[$0].id })
        selectionChanged()
    }

    private func selectionChanged() {
        updateControls()
        refreshPreview()
    }

    /// NSPathControl stretches an item's image to a square, which squashes the wide
    /// symbols; so give it a square one with the symbol centred at its own shape.
    private static func pathIcon(_ symbol: String) -> NSImage? {
        guard let glyph = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .regular)) else { return nil }
        let side = max(16, ceil(max(glyph.size.width, glyph.size.height)))
        let icon = NSImage(size: NSSize(width: side, height: side), flipped: false) { box in
            glyph.draw(in: NSRect(x: (box.width - glyph.size.width) / 2, y: (box.height - glyph.size.height) / 2,
                                  width: glyph.size.width, height: glyph.size.height))
            return true
        }
        icon.isTemplate = true
        return icon
    }

    private func updatePath() {
        pathControl.pathItems = model.breadcrumbs.enumerated().map { i, crumb in
            let item = NSPathControlItem()
            item.title = crumb.title
            item.image = Self.pathIcon(i == 0 ? "internaldrive" : "folder")
            return item
        }
    }

    private func updateControls() {
        let on = app.isConnected, some = on && !selectedIDs.isEmpty
        backButton.isEnabled = model.canGoBack
        forwardButton.isEnabled = model.canGoForward
        refreshButton.isEnabled = on
        newFolderButton.isEnabled = on && model.isFolderView
        copyButton.isEnabled = some
        downloadButton.isEnabled = some
        deleteButton.isEnabled = some
        sendButton.isEnabled = on && model.isFolderView
        sendButton.toolTip = model.isFolderView ? L("Upload to this folder…") : L("Choose a folder to upload into")
        summaryLabel.stringValue = selectedIDs.isEmpty
            ? String(format: L("%lld items"), rows.count)
            : String(format: L("%lld of %lld selected"), selectedIDs.count, rows.count)
        storageLabel.stringValue = app.deviceInfo.map {
            String(format: L("Available %@ / %@ GB"), $0.availableStorageGB, $0.totalStorageGB)
        } ?? ""

        let active = app.transfers.activeItems
        progressBar.isHidden = active.isEmpty
        progressButton.isHidden = active.isEmpty
        if let first = active.first {
            let fraction = first.progressFraction
            progressBar.isIndeterminate = fraction == nil
            if let fraction { progressBar.doubleValue = fraction } else { progressBar.startAnimation(nil) }
            let name = first.currentName.isEmpty ? first.title : first.currentName
            progressButton.title = active.count > 1 ? "\(name)  +\(active.count - 1)" : name
        }
    }

    private func updateContentState() {
        let connected = app.isConnected
        let failure = connected ? model.error : nil
        let blocked = !connected || (failure != nil && model.files.isEmpty)
        tableScroll.isHidden = blocked || isGrid
        gridScroll.isHidden = blocked || !isGrid
        emptyLabel.isHidden = blocked || model.loading || !rows.isEmpty
        if !blocked && model.loading && model.files.isEmpty { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }

        let key = !connected ? "offline" : failure.map { "\(blocked)\(model.canGoBack)\($0)" }
        guard key != shownMessage else { return }
        shownMessage = key
        messageHost.isHidden = !blocked
        noticeHost.isHidden = blocked || failure == nil
        let model = self.model, app = self.app
        if !connected {
            messageHost.rootView = AnyView(VStack(spacing: 12) {
                ContentUnavailableViewCompat(title: L("Phone not connected"), symbol: "iphone.slash",
                                             detail: L("Connect a phone to browse and send files."))
                Button(L("Connect Phone")) { app.requestMainWindow(page: "connect") }
                    .buttonStyle(.borderedProminent)
            })
        } else if blocked, let failure {
            messageHost.rootView = AnyView(VStack(spacing: 12) {
                TipBanner(L("Couldn't load this folder"), details: failure, kind: .error).frame(width: 440)
                HStack {
                    Button(L("Retry")) { model.reload() }
                    if model.canGoBack { Button(L("Go Back")) { model.goBack() } }
                }
            })
        } else if let failure {
            noticeHost.rootView = AnyView(TipBanner(failure, kind: .error).padding(8))
        }
    }

    // MARK: Cells

    private func image(for file: PhoneFile) -> NSImage {
        model.thumbnails.images[file.path] ?? NSWorkspace.shared.icon(for: file.type)
    }

    private func updateVisibleThumbnails() {
        if isGrid {
            for path in grid.indexPathsForVisibleItems() where rows.indices.contains(path.item) {
                grid.item(at: path)?.imageView?.image = image(for: rows[path.item])
            }
        } else {
            let visible = table.rows(in: table.visibleRect)
            for row in visible.location..<NSMaxRange(visible) where rows.indices.contains(row) {
                (table.view(atColumn: nameColumn, row: row, makeIfNecessary: false) as? FileNameCellView)?
                    .imageView?.image = image(for: rows[row])
            }
        }
    }

    private var nameColumn: Int { table.column(withIdentifier: .init(SortField.name.rawValue)) }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    // MARK: Actions

    private func handle(_ key: FileListKey) {
        switch key {
        case .preview: togglePreview()
        case .rename: if let f = selectedFiles.first, selectedIDs.count == 1 { rename(f) }
        case .open: openFiles(selectedFiles)
        case .goUp:
            let crumbs = model.breadcrumbs
            if crumbs.count > 1 { model.go(crumbs[crumbs.count - 2].place) }
        case .delete: delete(nil)
        case .copy: copy(nil)
        case .paste: paste(nil)
        case .selectAll: activeList.tryToPerform(#selector(selectAll(_:)), with: nil)
        }
    }

    @objc private func tableDoubleClicked() { openRow(table.clickedRow) }

    private func openRow(_ row: Int) {
        guard rows.indices.contains(row) else { return }
        openFiles([rows[row]])
    }

    /// One folder is entered; of several items only the files are opened.
    private func openFiles(_ files: [PhoneFile]) {
        guard app.isConnected else { return }
        if files.count == 1 { model.open(files[0]) } else { files.filter { !$0.isDir }.forEach(model.open) }
    }

    @objc private func goBack() { model.goBack() }
    @objc private func goForward() { model.goForward() }
    @objc private func refresh() { model.reload() }
    @objc private func sendFiles() { model.pickAndUpload() }
    @objc private func toggleTransfers() { onTransfers?(true) }
    @objc private func showTransfers() { onTransfers?(false) }
    @objc private func download() { model.downloadToFolder(targets) }

    @objc private func pathClicked() {
        let crumbs = model.breadcrumbs
        guard let clicked = pathControl.clickedPathItem,
              let i = pathControl.pathItems.firstIndex(where: { $0 === clicked }), crumbs.indices.contains(i) else { return }
        model.go(crumbs[i].place)
    }

    @objc private func filterChanged() {
        filter = searchField.stringValue
        applyRows()
        updateContentState()
    }

    @objc private func viewModeChanged() {
        defaults.set(viewSwitch.selectedSegment == 1 ? "grid" : "list", forKey: "fileBrowser.viewMode")
        updateContentState()
        applySelection(reveal: true)
        updateVisibleThumbnails()
        focusList()
    }

    // Edit menu, reached through the responder chain. In a text field the field
    // editor answers these first.
    @objc func copy(_ sender: Any?) {
        guard app.isConnected else { return }
        model.copyToPasteboard(targets)
    }

    @objc func paste(_ sender: Any?) {
        guard app.isConnected else { return }
        if !model.pasteFiles() { NSSound.beep() }
    }

    @objc func delete(_ sender: Any?) {
        let files = targets
        guard app.isConnected, !files.isEmpty else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = files.count == 1
            ? String(format: L("Delete “%@”?"), files[0].displayName)
            : String(format: L("Delete %lld items?"), files.count)
        alert.informativeText = L("This deletes them on the phone. It can't be undone here.")
        alert.addButton(withTitle: L("Delete")).hasDestructiveAction = true
        alert.addButton(withTitle: L("Cancel"))
        present(alert) { [model] in model.delete(files) }
    }

    @objc private func newFolder() {
        let alert = NSAlert()
        alert.messageText = L("New Folder")
        let field = NSTextField(string: L("untitled folder"))
        field.frame = NSRect(x: 0, y: 0, width: 230, height: 24)
        field.setAccessibilityLabel(L("Name"))
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: L("Create"))
        alert.addButton(withTitle: L("Cancel"))
        present(alert) { [model] in model.createFolder(named: field.stringValue) }
    }

    private func present(_ alert: NSAlert, confirmed: @escaping () -> Void) {
        guard let window = view.window else { return }
        alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { confirmed() } }
    }

    private func rename(_ file: PhoneFile) {
        guard app.isConnected, !renaming, let row = rows.firstIndex(of: file) else { return }
        let field: FileNameField?
        if isGrid {
            let path = IndexPath(item: row, section: 0)
            grid.scrollToItems(at: [path], scrollPosition: .nearestHorizontalEdge)
            field = (grid.item(at: path) as? FileGridItem)?.nameField
        } else {
            table.scrollRowToVisible(row)
            field = (table.view(atColumn: nameColumn, row: row, makeIfNecessary: true) as? FileNameCellView)?.nameField
        }
        guard let field else { return }
        renaming = true
        field.beginRename(isDir: file.isDir) { [weak self] name in
            guard let self else { return }
            self.renaming = false
            if let name { self.model.rename(file, to: name) }
            // Return or Esc gives the list its keys back; a click elsewhere keeps its own.
            DispatchQueue.main.async {
                if self.view.window?.firstResponder === self.view.window { self.focusList() }
                self.modelChanged()   // anything that arrived while editing
            }
        }
    }

    // MARK: Context menu

    /// What the open context menu (or, without one, any other command) applies to.
    private var menuTargets: [PhoneFile]?
    private var targets: [PhoneFile] { menuTargets ?? selectedFiles }

    private func contextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        return menu
    }

    // MARK: Drops

    /// Where files dropped at `row` go: into that folder, or the one being viewed.
    private func dropTarget(_ info: NSDraggingInfo, row: Int?) -> (dir: String, onRow: Bool)? {
        guard app.isConnected, info.draggingSource as? NSView !== activeList,
              info.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        else { return nil }
        if let row, rows.indices.contains(row), rows[row].isDir { return (rows[row].path, true) }
        return model.place.uploadDir.map { ($0, false) }
    }

    private func accept(_ info: NSDraggingInfo, into dir: String) -> Bool {
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                       options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else { return false }
        app.pushFiles(urls, phoneDir: dir, origin: .dragDrop)
        return true
    }
}

// MARK: - List

extension FileBrowserViewController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let id = column?.identifier, rows.indices.contains(row) else { return nil }
        let file = rows[row]
        if id.rawValue == SortField.name.rawValue {
            let cell = tableView.makeView(withIdentifier: id, owner: nil) as? FileNameCellView ?? FileNameCellView()
            cell.identifier = id
            cell.nameField.stringValue = file.displayName
            cell.imageView?.image = image(for: file)
            model.thumbnails.request(file)
            return cell
        }
        let isSize = id.rawValue == SortField.size.rawValue
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? FileTextCellView
            ?? FileTextCellView(alignment: isSize ? .right : .left)
        cell.identifier = id
        if isSize {
            cell.textField?.stringValue = file.isDir ? "—"
                : ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file)
        } else {
            cell.textField?.stringValue = file.date > 0
                ? Self.dateFormatter.string(from: Date(timeIntervalSince1970: Double(file.date) / 1000)) : "—"
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, typeSelectStringFor column: NSTableColumn?, row: Int) -> String? {
        column?.identifier.rawValue == SortField.name.rawValue && rows.indices.contains(row) ? rows[row].displayName : nil
    }

    func tableViewSelectionDidChange(_ note: Notification) {
        if !applying { userSelected(table.selectedRowIndexes) }
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange old: [NSSortDescriptor]) {
        guard let d = tableView.sortDescriptors.first, let field = SortField(rawValue: d.key ?? "") else { return }
        if field != sortField || d.ascending != sortAscending { setSort(field, ascending: d.ascending) }
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        rows.indices.contains(row) ? promises.provider(for: rows[row]) : nil
    }

    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation op: NSTableView.DropOperation) -> NSDragOperation {
        // The table proposes "between rows" near a row's edges; go by the row under the mouse.
        let row = tableView.row(at: tableView.convert(info.draggingLocation, from: nil))
        guard let target = dropTarget(info, row: row) else { return [] }
        tableView.setDropRow(target.onRow ? row : -1, dropOperation: .on)
        return .copy
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int,
                   dropOperation: NSTableView.DropOperation) -> Bool {
        dropTarget(info, row: row).map { accept(info, into: $0.dir) } ?? false
    }
}

// MARK: - Grid

extension FileBrowserViewController: NSCollectionViewDataSource, NSCollectionViewDelegate {
    func collectionView(_ view: NSCollectionView, numberOfItemsInSection section: Int) -> Int { rows.count }

    func collectionView(_ view: NSCollectionView, itemForRepresentedObjectAt path: IndexPath) -> NSCollectionViewItem {
        let item = view.makeItem(withIdentifier: FileGridItem.identifier, for: path)
        guard let item = item as? FileGridItem, rows.indices.contains(path.item) else { return item }
        let file = rows[path.item]
        item.nameField.stringValue = file.displayName
        item.imageView?.image = image(for: file)
        model.thumbnails.request(file)
        return item
    }

    func collectionView(_ view: NSCollectionView, didSelectItemsAt paths: Set<IndexPath>) { gridSelected() }
    func collectionView(_ view: NSCollectionView, didDeselectItemsAt paths: Set<IndexPath>) { gridSelected() }
    private func gridSelected() {
        if !applying { userSelected(grid.selectionIndexPaths.map(\.item)) }
    }

    func collectionView(_ view: NSCollectionView, pasteboardWriterForItemAt path: IndexPath) -> NSPasteboardWriting? {
        rows.indices.contains(path.item) ? promises.provider(for: rows[path.item]) : nil
    }

    func collectionView(_ view: NSCollectionView, validateDrop info: NSDraggingInfo,
                        proposedIndexPath path: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
                        dropOperation op: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
        let under = view.indexPathForItem(at: view.convert(info.draggingLocation, from: nil))
        let target = dropTarget(info, row: under?.item)
        dropOutline.isHidden = target == nil || target?.onRow == true
        guard let target else { return [] }
        if target.onRow, let under {
            path.pointee = under as NSIndexPath
            op.pointee = .on
        } else {
            // Past the last item: nothing in the grid itself lights up.
            path.pointee = IndexPath(item: rows.count, section: 0) as NSIndexPath
            op.pointee = .before
        }
        return .copy
    }

    func collectionView(_ view: NSCollectionView, acceptDrop info: NSDraggingInfo, indexPath path: IndexPath,
                        dropOperation op: NSCollectionView.DropOperation) -> Bool {
        dropTarget(info, row: op == .on ? path.item : nil).map { accept(info, into: $0.dir) } ?? false
    }

    func collectionView(_ view: NSCollectionView, updateDraggingItemsForDrag info: NSDraggingInfo) {}
}

// MARK: - Menus

extension FileBrowserViewController: NSMenuDelegate, NSMenuItemValidation {
    func menuNeedsUpdate(_ menu: NSMenu) {
        let clicked = menu === grid.menu ? grid.clickedIndexPath?.item ?? -1 : table.clickedRow
        let files: [PhoneFile]
        if !rows.indices.contains(clicked) { files = [] }
        else if selectedIDs.contains(rows[clicked].id) { files = selectedFiles }
        else { files = [rows[clicked]] }

        menu.removeAllItems()
        func add(_ title: String, enabled: Bool = true, _ action: @escaping () -> Void) {
            let item = ClosureMenuItem(title: title, run: action)
            item.isEnabled = enabled && app.isConnected
            menu.addItem(item)
        }
        /// The shared commands read `targets`; hand them this menu's files.
        func with(_ command: @escaping (FileBrowserViewController) -> Void) -> () -> Void {
            { [weak self] in
                guard let self else { return }
                self.menuTargets = files
                command(self)
                self.menuTargets = nil
            }
        }
        if !files.isEmpty {
            add(L("Open"), with { $0.openFiles(files) })
            if files.contains(where: { !$0.isDir }) {
                add(L("Quick Look")) { [weak self] in
                    guard let self else { return }
                    self.selectedIDs = Set(files.map(\.id))
                    self.applySelection()
                    self.openPreview()
                }
            }
            menu.addItem(.separator())
            add(L("Download to Folder…"), with { $0.download() })
            add(L("Copy (paste in Finder)"), with { $0.copy(nil) })
            if files.count == 1 {
                add(L("Rename…"), with { $0.rename(files[0]) })
            }
            menu.addItem(.separator())
        }
        if model.isFolderView {
            add(L("Paste"), enabled: FileBrowserModel.pasteboardHasFiles, with { $0.paste(nil) })
            add(L("New Folder…"), with { $0.newFolder() })
        }
        if files.isEmpty {
            add(L("Refresh"), with { $0.refresh() })
            let sort = NSMenu()
            sort.autoenablesItems = false
            for field in SortField.allCases {
                let item = ClosureMenuItem(title: field.title) { [weak self] in
                    guard let self else { return }
                    // Picking the current order again reverses it, like the column header.
                    let ascending = field == self.sortField ? !self.sortAscending : true
                    self.setSort(field, ascending: ascending)
                    self.table.sortDescriptors = [NSSortDescriptor(key: field.rawValue, ascending: ascending)]
                }
                item.state = field == sortField ? .on : .off
                sort.addItem(item)
            }
            let item = NSMenuItem(title: L("Sort By"), action: nil, keyEquivalent: "")
            item.submenu = sort
            menu.addItem(item)
        } else {
            menu.addItem(.separator())
            add(L("Delete…"), with { $0.delete(nil) })
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)), #selector(delete(_:)): return app.isConnected && !selectedIDs.isEmpty
        case #selector(paste(_:)): return app.isConnected && FileBrowserModel.pasteboardHasFiles
        default: return true
        }
    }
}

private final class ClosureMenuItem: NSMenuItem {
    private let run: () -> Void

    init(title: String, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func fire() { run() }
}

// MARK: - Quick Look

/// A phone file in the preview panel. While `url` is nil the panel shows its own
/// loading view, so it can open before the download has finished.
private final class PreviewItem: NSObject, QLPreviewItem {
    let file: PhoneFile
    var url: URL?
    var cancel: (() -> Void)?

    init(_ file: PhoneFile, url: URL?) {
        self.file = file
        self.url = url
    }

    var previewItemURL: URL! { url }
    var previewItemTitle: String! { file.displayName }
}

extension FileBrowserViewController: QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    private func togglePreview() {
        if let previewPanel, previewPanel.isVisible { previewPanel.orderOut(nil) } else { openPreview() }
    }

    private func openPreview() {
        guard app.isConnected, selectedFiles.contains(where: { !$0.isDir }) else { return }
        // The panel looks for its controller from the first responder up.
        focusList()
        QLPreviewPanel.shared()?.makeKeyAndOrderFront(nil)
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        previewPanel = panel
        panel.dataSource = self
        panel.delegate = self
        refreshPreview(delay: 0)
        previewObservation = panel.observe(\.currentPreviewItemIndex) { [weak self] _, _ in
            DispatchQueue.main.async { self?.loadCurrentPreview(delay: 0.25) }
        }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        previewObservation = nil
        previewPanel = nil
        previewItems.forEach { $0.cancel?() }
        previewItems = []
        panel.dataSource = nil
        panel.delegate = nil
    }

    /// Show the current selection in the panel, if it is open.
    private func refreshPreview(delay: TimeInterval = 0.25) {
        guard let panel = previewPanel else { return }
        let files = selectedFiles.filter { !$0.isDir }
        guard files != previewItems.map(\.file) else { return }
        previewItems.forEach { $0.cancel?() }
        previewItems = files.map { PreviewItem($0, url: model.cachedCopy(of: $0)) }
        panel.reloadData()
        if !previewItems.isEmpty { panel.currentPreviewItemIndex = 0 }
        loadCurrentPreview(delay: delay)
    }

    /// Download what the panel is showing, and only that. The delay keeps a held
    /// arrow key from fetching every file on the way.
    private func loadCurrentPreview(delay: TimeInterval) {
        guard let panel = previewPanel, previewItems.indices.contains(panel.currentPreviewItemIndex) else { return }
        let item = previewItems[panel.currentPreviewItemIndex]
        for other in previewItems where other !== item {
            other.cancel?()
            other.cancel = nil
        }
        guard item.url == nil, item.cancel == nil else { return }
        var abandoned = false
        var stop: (() -> Void)?
        item.cancel = {
            abandoned = true
            stop?()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak item] in
            guard !abandoned, let self, let item else { return }
            stop = self.model.fetchForPreview(item.file) { [weak self] result in
                guard !abandoned, let self else { return }
                item.cancel = nil
                switch result {
                case .success(let url):
                    item.url = url
                    self.previewPanel?.refreshCurrentPreviewItem()
                case .failure:
                    // The model shows why; an endless spinner would say nothing.
                    self.previewPanel?.orderOut(nil)
                }
            }
        }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { previewItems.count }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        previewItems.indices.contains(index) ? previewItems[index] : nil
    }

    /// Arrow keys the panel has no use for move the selection behind it.
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard let event, event.type == .keyDown, (123...126).contains(event.keyCode) else { return false }
        activeList.keyDown(with: event)
        return true
    }

    /// The panel grows out of, and shrinks back into, the file's icon.
    func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: QLPreviewItem!) -> NSRect {
        guard let file = (item as? PreviewItem)?.file, let icon = iconView(of: file), let window = view.window,
              !icon.visibleRect.isEmpty else { return .zero }
        return window.convertToScreen(icon.convert(icon.bounds, to: nil))
    }

    func previewPanel(_ panel: QLPreviewPanel!, transitionImageFor item: QLPreviewItem!,
                      contentRect: UnsafeMutablePointer<NSRect>!) -> Any! {
        (item as? PreviewItem).map { image(for: $0.file) }
    }

    private func iconView(of file: PhoneFile) -> NSView? {
        guard let row = rows.firstIndex(of: file) else { return nil }
        if isGrid { return grid.item(at: IndexPath(item: row, section: 0))?.imageView }
        return (table.view(atColumn: nameColumn, row: row, makeIfNecessary: false) as? FileNameCellView)?.imageView
    }
}
