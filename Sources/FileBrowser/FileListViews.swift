import AppKit

/// Keys the list and the grid share. AppKit offers ⌘ keys to the menus first and
/// brings them here only if no menu took them; text being edited never gets here.
enum FileListKey {
    case preview, rename, open, goUp, delete, copy, paste, selectAll

    init?(_ e: NSEvent) {
        let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
        switch (e.keyCode, mods) {
        case (49, []): self = .preview
        case (36, []), (76, []): self = .rename
        case (51, .command): self = .delete
        case (125, .command): self = .open
        case (126, .command): self = .goUp
        default:
            guard mods == .command else { return nil }
            switch e.charactersIgnoringModifiers?.lowercased() {
            case "o": self = .open
            case "c": self = .copy
            case "v": self = .paste
            case "a": self = .selectAll
            default: return nil
            }
        }
    }
}

final class FileTableView: NSTableView {
    var onKey: ((FileListKey) -> Void)?

    override func keyDown(with event: NSEvent) {
        guard let key = FileListKey(event) else { return super.keyDown(with: event) }
        if !event.isARepeat { onKey?(key) }
    }
}

final class FileCollectionView: NSCollectionView {
    var onKey: ((FileListKey) -> Void)?
    var onDoubleClick: ((IndexPath) -> Void)?
    /// What the open context menu is about; nil = the empty space.
    private(set) var clickedIndexPath: IndexPath?

    override func keyDown(with event: NSEvent) {
        guard let key = FileListKey(event) else { return super.keyDown(with: event) }
        if !event.isARepeat { onKey?(key) }
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        guard event.clickCount == 2,
              let path = indexPathForItem(at: convert(event.locationInWindow, from: nil)) else { return }
        onDoubleClick?(path)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        clickedIndexPath = indexPathForItem(at: convert(event.locationInWindow, from: nil))
        window?.makeFirstResponder(self)
        // As in Finder, a right-click outside the selection moves the selection.
        if let path = clickedIndexPath, !selectionIndexPaths.contains(path) {
            deselectAll(nil)
            selectItems(at: [path], scrollPosition: [])
            delegate?.collectionView?(self, didSelectItemsAt: [path])
        }
        return super.menu(for: event)
    }
}

/// A file name that turns into an edit field while renaming.
final class FileNameField: NSTextField, NSTextFieldDelegate {
    private var original = ""
    private var finished: ((String?) -> Void)?

    convenience init(centered: Bool) {
        self.init(labelWithString: "")
        delegate = self
        allowsExpansionToolTips = true
        cell?.truncatesLastVisibleLine = true
        if centered {
            alignment = .center
            maximumNumberOfLines = 2
            lineBreakMode = .byCharWrapping
            cell?.wraps = true
        } else {
            lineBreakMode = .byTruncatingMiddle
        }
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    /// `done` gets the new name, or nil if the user backed out.
    func beginRename(isDir: Bool, done: @escaping (String?) -> Void) {
        original = stringValue
        finished = done
        isEditable = true
        drawsBackground = true
        backgroundColor = .textBackgroundColor
        guard window?.makeFirstResponder(self) == true, let editor = currentEditor() else {
            finish(nil)
            return
        }
        // Leave the extension out of the selection, as Finder does.
        let name = original as NSString
        let stem = isDir ? name.length : (name.deletingPathExtension as NSString).length
        editor.selectedRange = NSRange(location: 0, length: stem)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(cancelOperation(_:)), finished != nil else { return false }
        abortEditing()
        finish(nil)
        return true
    }

    func controlTextDidEndEditing(_ note: Notification) {
        finish(stringValue)
    }

    private func finish(_ name: String?) {
        guard let done = finished else { return }
        finished = nil
        isEditable = false
        isSelectable = false
        drawsBackground = false
        stringValue = original
        done(name == original ? nil : name)
    }
}

final class FileNameCellView: NSTableCellView {
    let nameField = FileNameField(centered: false)
    private let icon = NSImageView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        icon.imageScaling = .scaleProportionallyUpOrDown
        for v in [icon, nameField] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        imageView = icon
        textField = nameField
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 22),
            icon.heightAnchor.constraint(equalToConstant: 22),
            nameField.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 7),
            nameField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            nameField.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }
}

final class FileTextCellView: NSTableCellView {
    init(alignment: NSTextAlignment) {
        super.init(frame: .zero)
        let label = NSTextField(labelWithString: "")
        label.alignment = alignment
        label.textColor = .secondaryLabelColor
        label.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// One grid cell. The whole cell is clickable and draggable, not just what it draws.
final class FileGridItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("FileGridItem")
    let nameField = FileNameField(centered: true)
    private let icon = NSImageView()

    private final class Background: NSView {
        var fill: NSColor? { didSet { needsDisplay = true } }
        override var wantsUpdateLayer: Bool { true }
        override func updateLayer() {
            layer?.cornerRadius = 8
            layer?.backgroundColor = fill?.cgColor
        }
    }

    override func loadView() {
        let root = Background()
        root.wantsLayer = true
        icon.imageScaling = .scaleProportionallyUpOrDown
        for v in [icon, nameField] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        imageView = icon
        textField = nameField
        NSLayoutConstraint.activate([
            icon.topAnchor.constraint(equalTo: root.topAnchor, constant: 6),
            icon.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            icon.widthAnchor.constraint(equalToConstant: 72),
            icon.heightAnchor.constraint(equalToConstant: 68),
            nameField.topAnchor.constraint(equalTo: icon.bottomAnchor, constant: 5),
            nameField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 5),
            nameField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -5),
            nameField.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -4),
        ])
        view = root
    }

    override var isSelected: Bool { didSet { updateFill() } }
    override var highlightState: NSCollectionViewItem.HighlightState { didSet { updateFill() } }

    private func updateFill() {
        let on = (isSelected && highlightState != .forDeselection)
            || highlightState == .forSelection || highlightState == .asDropTarget
        (view as? Background)?.fill = on ? .controlAccentColor.withAlphaComponent(0.25) : nil
    }
}

/// Outline shown while dropped files would land in the folder being viewed.
final class DropOutlineView: NSView {
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.borderWidth = 3
        layer?.cornerRadius = 8
        layer?.borderColor = NSColor.controlAccentColor.cgColor
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
