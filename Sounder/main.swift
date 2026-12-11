import AppKit
import AVFoundation
import QuartzCore

/// Reject invalid edits before they enter the shared AppKit field editor.
/// Keep the text representation so intermediate signs and decimal separators
/// remain editable; each dialog still validates its numeric range on Save.
final class NumericInputFormatter: Formatter {
    enum Kind { case unsignedDecimal, signedDecimal, integer, trackNumber }
    let kind: Kind
    init(_ kind: Kind) { self.kind = kind; super.init() }
    required init?(coder: NSCoder) { return nil }
    private func accepts(_ text: String) -> Bool {
        var separator = false
        for (index, scalar) in text.unicodeScalars.enumerated() {
            if (48...57).contains(scalar.value) { continue }
            if kind == .signedDecimal && index == 0 && (scalar == "-" || scalar == "+") { continue }
            if !separator && ((kind == .trackNumber && scalar == "/") ||
                ((kind == .signedDecimal || kind == .unsignedDecimal) && (scalar == "." || scalar == ","))) {
                separator = true; continue
            }
            return false
        }
        return true
    }
    override func isPartialStringValid(_ partialString: String, newEditingString newString: AutoreleasingUnsafeMutablePointer<NSString?>?, errorDescription error: AutoreleasingUnsafeMutablePointer<NSString?>?) -> Bool {
        accepts(partialString)
    }
    override func string(for obj: Any?) -> String? {
        guard let obj else { return "" }
        if let text = obj as? String {
            // Programmatic %g values can use exponents for tiny fade durations.
            if text.lowercased().contains("e"), let number = Double(text), number.isFinite { return Self.text(number) }
            return text
        }
        if let number = obj as? NSNumber { return Self.text(number.doubleValue) }
        return nil
    }
    override func getObjectValue(_ obj: AutoreleasingUnsafeMutablePointer<AnyObject?>?, for string: String, errorDescription error: AutoreleasingUnsafeMutablePointer<NSString?>?) -> Bool {
        guard accepts(string) else { return false }
        obj?.pointee = string as NSString; return true
    }
    static func text(_ value: Double) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false; formatter.maximumFractionDigits = 16
        return formatter.string(from: NSNumber(value: value)) ?? "0"
    }
}

/// AppKit forwards unhandled cursor updates here, including updates caused by
/// scrolling under a stationary mouse. Do not reinstall the default cursor.
final class EditorContentView: NSView {
    var canvasCursor: (() -> NSCursor?)?
    override func cursorUpdate(with event: NSEvent) {
        let cursor = canvasCursor?() ?? NSCursor.arrow
        if NSCursor.current !== cursor { cursor.set() }
    }
}

final class EditorWindow: NSWindow {
    var prepareForPointerEvent: (() -> Void)?
    private var consumesTitlebarMouseUp = false
    private func isTitlebarBackground(_ point: NSPoint) -> Bool {
        guard !styleMask.contains(.fullScreen), point.y >= contentLayoutRect.maxY,
              let frameView = contentView?.superview else { return false }
        var hit = frameView.hitTest(frameView.convert(point, from: nil))
        while let view = hit {
            // Keep native controls and inline project-name editing independent.
            if view is NSControl || view is NSTextView || view is ProjectNameView { return false }
            hit = view.superview
        }
        return true
    }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseUp, consumesTitlebarMouseUp {
            consumesTitlebarMouseUp = false
            return
        }
        if event.type == .leftMouseDown {
            consumesTitlebarMouseUp = false
            if event.clickCount == 2, isTitlebarBackground(event.locationInWindow) {
                consumesTitlebarMouseUp = true
                performZoom(nil)
                return
            }
        }
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged,
             .rightMouseDragged, .otherMouseDragged, .scrollWheel:
            prepareForPointerEvent?()
        default: break
        }
        super.sendEvent(event)
    }
}

/// Keep the editor visibly unavailable for the lifetime of a blocking dialog.
enum EditorModalBackdrop {
    private static var depth = 0
    private static var overlays: [NSView] = []

    static func run<T>(_ action: () -> T) -> T {
        if depth == 0 {
            for window in NSApp.windows where window is EditorWindow && window.isVisible {
                guard let surface = window.contentView?.superview ?? window.contentView else { continue }
                let overlay: NSView
                if #available(macOS 26.0, *), !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
                    // Liquid Glass samples the live editor behind this sibling.
                    // A popover material adds a largely opaque fill here instead.
                    let glass = NSGlassEffectView(frame: surface.bounds)
                    glass.style = .regular
                    glass.cornerRadius = 0
                    overlay = glass
                } else {
                    let shade = NSView(frame: surface.bounds)
                    shade.wantsLayer = true
                    shade.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.30).cgColor
                    overlay = shade
                }
                overlay.autoresizingMask = [.width, .height]
                surface.addSubview(overlay, positioned: .above, relativeTo: nil)
                overlays.append(overlay)
                window.displayIfNeeded()
            }
        }
        depth += 1
        defer {
            depth -= 1
            if depth == 0 {
                overlays.forEach { $0.removeFromSuperview() }
                overlays.removeAll()
            }
        }
        return action()
    }
}

class PointerButton: NSButton {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // Use the same borderless cell as the mixer controls. System rounded
        // bezels can move their title during Glass hover transitions.
        isBordered = false
    }
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        isBordered = false
    }
    private var pointerTracking: NSTrackingArea?
    private(set) var isHovering = false
    var contentPadding = NSSize.zero { didSet { invalidateIntrinsicContentSize() } }
    override var intrinsicContentSize: NSSize {
        let size: NSSize
        if drawsMixerFace && contentPadding != .zero {
            let textSize = (title as NSString).size(withAttributes: [.font: font ?? NSFont.systemFont(ofSize: 11)])
            let iconSize = imagePosition == .imageLeft ? image?.size ?? .zero : .zero
            size = NSSize(width: textSize.width + (iconSize.width > 0 ? iconSize.width + 4 : 0), height: max(textSize.height, iconSize.height))
        } else {
            size = super.intrinsicContentSize
        }
        return NSSize(width: ceil(size.width) + contentPadding.width * 2, height: ceil(size.height) + contentPadding.height * 2)
    }
    private func drawHover() {
        let rect: NSRect
        let path: NSBezierPath
        if imagePosition == .imageOnly {
            let size = max(0, min(bounds.width, bounds.height) - 2)
            rect = NSRect(x: bounds.midX - size / 2, y: bounds.midY - size / 2, width: size, height: size)
            path = NSBezierPath(ovalIn: rect)
        } else {
            rect = bounds.insetBy(dx: 0.5, dy: 1)
            path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
        }
        NSColor.labelColor.withAlphaComponent(isBordered ? 0.06 : 0.10).setFill(); path.fill()
        if isBordered { NSColor.labelColor.withAlphaComponent(0.16).setStroke(); path.lineWidth = 0.7; path.stroke() }
    }
    var activeAppearanceColor: NSColor? { didSet { needsDisplay = true } }
    var faceColor: NSColor? { didSet { needsDisplay = true } }
    var drawsMixerFace = false { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    func useStandardTextStyle() {
        setButtonType(.momentaryPushIn)
        isBordered = false
        font = .systemFont(ofSize: 11)
        contentPadding = NSSize(width: 12, height: 6)
        drawsMixerFace = true
    }
    override func draw(_ dirtyRect: NSRect) {
        let hover = isHovering && isEnabled && window?.isKeyWindow == true
        if drawsMixerFace {
            let rect = bounds.insetBy(dx: 0.5, dy: 1)
            let active = state == .on && activeAppearanceColor != nil
            let color = activeAppearanceColor ?? .secondaryLabelColor
            ButtonStyle.drawFace(rect, activeColor: faceColor ?? (active ? color : nil), hovered: hover)
            if isHighlighted { fill(rect, NSColor.white.withAlphaComponent(0.08), radius: 5) }
            let textColor: NSColor = !isEnabled ? .disabledControlTextColor : (faceColor ?? (active ? color : .secondaryLabelColor))
            let attributes: [NSAttributedString.Key: Any] = [.font: font ?? NSFont.systemFont(ofSize: 11), .foregroundColor: textColor]
            let size = (title as NSString).size(withAttributes: attributes)
            let icon = imagePosition == .imageLeft ? image : nil
            let iconWidth = icon.map { $0.size.width + 4 } ?? 0
            let startX = bounds.midX - (size.width + iconWidth) / 2
            if let icon {
                let tinted = NSImage(size: icon.size, flipped: false) { rect in
                    icon.draw(in: rect)
                    textColor.setFill(); rect.fill(using: .sourceAtop)
                    return true
                }
                tinted.draw(in: NSRect(x: startX, y: bounds.midY - icon.size.height / 2, width: icon.size.width, height: icon.size.height))
            }
            (title as NSString).draw(at: NSPoint(x: startX + iconWidth, y: bounds.midY - size.height / 2), withAttributes: attributes)
            return
        }
        defer { if hover { drawHover() } }
        guard state == .on, isEnabled, let color = activeAppearanceColor else { super.draw(dirtyRect); return }
        if imagePosition == .imageOnly, let image {
            let tinted = NSImage(size: image.size, flipped: false) { rect in
                image.draw(in: rect)
                color.setFill(); rect.fill(using: .sourceAtop)
                return true
            }
            let scale = min(1, (bounds.width - 2) / image.size.width, (bounds.height - 2) / image.size.height)
            let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
            tinted.draw(in: NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height))
        } else {
            color.setFill(); NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 1), xRadius: 5, yRadius: 5).fill()
            let attributes: [NSAttributedString.Key: Any] = [.font: font ?? NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.black]
            let size = (title as NSString).size(withAttributes: attributes)
            (title as NSString).draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2), withAttributes: attributes)
        }
    }
    var interactionCursor: NSCursor = .arrow {
        didSet { window?.invalidateCursorRects(for: self) }
    }
    override var isEnabled: Bool {
        didSet {
            if isEnabled != oldValue {
                if !isEnabled { isHovering = false }
                needsDisplay = true; window?.invalidateCursorRects(for: self)
            }
        }
    }
    override func resetCursorRects() {
        super.resetCursorRects()
        if isEnabled { addCursorRect(bounds, cursor: interactionCursor) }
    }
    override func updateTrackingAreas() {
        if let pointerTracking { removeTrackingArea(pointerTracking) }
        super.updateTrackingAreas()
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area); pointerTracking = area
    }
    override func mouseEntered(with event: NSEvent) { isHovering = isEnabled; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { isHovering = false; needsDisplay = true }
    override func cursorUpdate(with event: NSEvent) {
        // Native toolbar tracking can supersede the custom view's cursor rectangles.
        let cursor = isEnabled ? interactionCursor : NSCursor.arrow
        if NSCursor.current !== cursor { cursor.set() }
    }
}

final class ProjectNameLabel: NSTextField {
    override func mouseDown(with event: NSEvent) {
        if isEnabled { sendAction(action, to: target) }
    }
    override func resetCursorRects() {
        super.resetCursorRects()
        if isEnabled { addCursorRect(bounds, cursor: .iBeam) }
    }
}

// Both display and editing occupy the same text geometry; no stack-view swap.
final class ProjectNameView: NSView {
    let label: ProjectNameLabel
    let field: InlineNameField
    private let dirtyMark = NSTextField(labelWithString: "  •")
    private var nameWidth: NSLayoutConstraint!
    var maximumWidth: CGFloat = 640
    init(label: ProjectNameLabel, field: InlineNameField) {
        self.label = label; self.field = field
        super.init(frame: .zero)
        addSubview(label); addSubview(field); addSubview(dirtyMark)
        dirtyMark.font = label.font; dirtyMark.textColor = label.textColor; dirtyMark.isHidden = true
        nameWidth = widthAnchor.constraint(equalToConstant: intrinsicContentSize.width)
        nameWidth.isActive = true
        field.textChanged = { [weak self] in self?.updateSize() }
    }
    required init?(coder: NSCoder) { fatalError() }
    var isDocumentEdited = false { didSet { needsLayout = true } }
    private var editingWidth: CGFloat {
        let measurement = NSTextField(labelWithString: field.stringValue)
        measurement.font = field.font
        return measurement.intrinsicContentSize.width + 4
    }
    override var intrinsicContentSize: NSSize {
        let display = NSTextField(labelWithString: label.stringValue)
        display.font = label.font
        // Keep the indicator's slot even after Save hides its dot, so the
        // neighboring file buttons retain the same titlebar positions.
        let width = (field.isRenaming ? editingWidth : display.intrinsicContentSize.width + 4) + dirtyMark.intrinsicContentSize.width
        return NSSize(width: min(maximumWidth, max(4, width)), height: display.intrinsicContentSize.height)
    }
    func updateSize() { nameWidth.constant = intrinsicContentSize.width; invalidateIntrinsicContentSize(); needsLayout = true }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }
    override func layout() {
        super.layout()
        let suffix = dirtyMark.intrinsicContentSize.width
        label.frame = NSRect(x: 0, y: 0, width: max(4, bounds.width - suffix), height: bounds.height)
        field.frame = label.frame
        dirtyMark.isHidden = !isDocumentEdited
        dirtyMark.frame = NSRect(x: field.frame.maxX, y: 0, width: suffix, height: bounds.height)
    }
}

/// Shared app-owned popup surface, matching the compact Export audio dialog.
/// Borderless windows must explicitly accept focus for native fields and plug-in editors.
final class PopupBackgroundView: NSView {
    override var acceptsFirstResponder: Bool { true }
}

class PopupWindow: NSWindow {
    private weak var heading: NSTextField?
    private var protectsHostedContent = false
    private var backgroundHasFocus = false
    private var hasPresentedPopup = false
    var acceptsEditorShortcuts: Bool {
        backgroundHasFocus && contentView is PopupBackgroundView && firstResponder === contentView
    }
    override func makeKeyAndOrderFront(_ sender: Any?) {
        let newlyPresented = !hasPresentedPopup || !isVisible
        if newlyPresented, contentView is PopupBackgroundView { initialFirstResponder = contentView }
        super.makeKeyAndOrderFront(sender)
        if newlyPresented, let root = contentView as? PopupBackgroundView {
            backgroundHasFocus = makeFirstResponder(root)
            hasPresentedPopup = true
        }
    }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown { prepareKeyboardFocus(at: event.locationInWindow) }
        if event.type == .rightMouseDown || event.type == .otherMouseDown {
            if acceptsEditorShortcuts { makeFirstResponder(nil) }
            backgroundHasFocus = false
        }
        super.sendEvent(event)
    }
    func prepareKeyboardFocus(at point: NSPoint) {
        guard let root = contentView else { return }
        let hit = root.hitTest(root.convert(point, from: nil))
        let background = hit === root || hit === heading || (!protectsHostedContent && hit === closeButtonBody)
        if background {
            backgroundHasFocus = makeFirstResponder(root)
        } else {
            if acceptsEditorShortcuts { makeFirstResponder(nil) }
            backgroundHasFocus = false
        }
    }
    private weak var closeButtonBody: NSView?
    init(contentRect: NSRect) {
        super.init(contentRect: contentRect, styleMask: [.borderless], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isMovableByWindowBackground = true
        hasShadow = true
        isOpaque = false
        backgroundColor = .clear
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override var contentView: NSView? {
        didSet {
            contentView?.wantsLayer = true
            contentView?.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            contentView?.layer?.cornerRadius = 10
            contentView?.layer?.masksToBounds = true
        }
    }
    override func performClose(_ sender: Any?) {
        // Preserve each controller's cleanup/cancellation path without a system close button.
        guard delegate?.windowShouldClose?(self) != false else { return }
        close()
    }
    override func setContentSize(_ size: NSSize) {
        guard let body = closeButtonBody else { super.setContentSize(size); return }
        // Native VST editors resize their host body and then the window. Keep
        // the header outside the dimensions requested by the plug-in.
        super.setContentSize(NSSize(width: size.width, height: size.height + 50))
        body.frame = NSRect(x: 0, y: 0, width: size.width, height: size.height)
    }
    /// App-owned heading and dismissal, outside the hosted content dimensions.
    func installHeader(protectsHostedContent: Bool = false) {
        self.protectsHostedContent = protectsHostedContent
        guard let body = contentView else { return }
        let size = body.frame.size
        let root = PopupBackgroundView(frame: NSRect(x: 0, y: 0, width: size.width, height: size.height + 50))
        body.removeFromSuperview()
        body.frame = NSRect(x: 0, y: 0, width: size.width, height: size.height)
        body.autoresizingMask = [.width, .height]
        root.addSubview(body)
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.toolTip = title
        let headingHeight = titleLabel.intrinsicContentSize.height
        titleLabel.frame = NSRect(x: 52, y: size.height + 27 - headingHeight / 2, width: max(0, size.width - 72), height: headingHeight)
        titleLabel.autoresizingMask = [.width, .minYMargin]
        root.addSubview(titleLabel)
        heading = titleLabel
        let button = PointerButton(title: "", target: self, action: #selector(performClose(_:)))
        button.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close")
        button.imagePosition = .imageOnly
        button.isBordered = false
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = "Close"
        button.setAccessibilityLabel("Close")
        button.keyEquivalent = "\u{1b}"
        button.frame = NSRect(x: 16, y: titleLabel.frame.midY - 14, width: 28, height: 28)
        button.autoresizingMask = [.maxXMargin, .minYMargin]
        root.addSubview(button)
        let popupSize = root.frame.size
        contentView = root
        super.setContentSize(popupSize)
        body.frame = NSRect(x: 0, y: 0, width: size.width, height: size.height)
        body.layer?.cornerRadius = 0
        closeButtonBody = body
    }
}


final class RecentProjectsWindow: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private let editor: Editor
    let window = PopupWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 460))
    private let search = NSSearchField()
    private let table = NSTableView()
    private var matches: [RecentProjectHistory.Entry] = []

    init(editor: Editor) {
        self.editor = editor
        super.init()
        window.title = "Projects"
        let body = NSView(frame: NSRect(x: 0, y: 0, width: 540, height: 460))
        window.contentView = body
        let open = PointerButton(title: "Open project", target: self, action: #selector(openProject))
        open.useStandardTextStyle()
        open.frame = NSRect(x: 20, y: 410, width: 500, height: 30)
        body.addSubview(open)
        search.frame = NSRect(x: 20, y: 370, width: 500, height: 28)
        search.placeholderString = "Search projects"
        search.font = .systemFont(ofSize: 12)
        search.delegate = self
        search.sendsSearchStringImmediately = true
        search.setAccessibilityLabel("Search projects")
        body.addSubview(search)
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("project"))
        column.width = 494
        table.addTableColumn(column)
        table.headerView = nil; table.rowHeight = 44
        table.usesAlternatingRowBackgroundColors = false
        table.backgroundColor = .clear
        table.allowsEmptySelection = true
        table.dataSource = self; table.delegate = self
        table.target = self; table.action = #selector(openSelected)
        table.setAccessibilityLabel("Recent projects")
        let scroll = NSScrollView(frame: NSRect(x: 20, y: 20, width: 500, height: 338))
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.drawsBackground = false; scroll.documentView = table
        body.addSubview(scroll)
        window.installHeader()
        window.initialFirstResponder = search
        editor.recentProjects.changed = { [weak self] in self?.reload() }
        reload()
    }
    func show() {
        reload(); window.center(); window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(search)
    }
    private func reload() {
        let words = search.stringValue.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        matches = editor.recentProjects.entries.filter { entry in
            words.allSatisfy { word in
                entry.name.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) != nil ||
                entry.path.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
        }
        table.reloadData()
        if !matches.isEmpty { table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false) }
    }
    func controlTextDidChange(_ obj: Notification) { reload() }
    func numberOfRows(in tableView: NSTableView) -> Int { matches.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard matches.indices.contains(row) else { return nil }
        let entry = matches[row]
        let cell = NSTableCellView()
        let name = NSTextField(labelWithString: entry.name)
        name.font = .systemFont(ofSize: 12)
        name.lineBreakMode = .byTruncatingTail
        let path = NSTextField(labelWithString: entry.path)
        path.font = .systemFont(ofSize: 10); path.textColor = .secondaryLabelColor
        path.lineBreakMode = .byTruncatingMiddle
        for field in [name, path] { field.translatesAutoresizingMaskIntoConstraints = false; cell.addSubview(field) }
        NSLayoutConstraint.activate([
            name.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            name.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
            name.topAnchor.constraint(equalTo: cell.topAnchor, constant: 5),
            path.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            path.trailingAnchor.constraint(equalTo: name.trailingAnchor),
            path.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 2)
        ])
        cell.textField = name; cell.toolTip = entry.path
        return cell
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)):
            guard !matches.isEmpty else { return true }
            let step = selector == #selector(NSResponder.moveDown(_:)) ? 1 : -1
            let row = max(0, min(matches.count - 1, table.selectedRow + step))
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            table.scrollRowToVisible(row); return true
        case #selector(NSResponder.insertNewline(_:)):
            openSelected(); return true
        case #selector(NSResponder.cancelOperation(_:)):
            window.performClose(nil); return true
        default: return false
        }
    }
    @objc private func openProject() { editor.open() }
    @objc private func openSelected() {
        let row = table.selectedRow
        guard matches.indices.contains(row), !editor.busy else { return }
        let url = matches[row].url
        guard editor.confirmDiscard() else { return }
        do { try editor.startProjectOpen(from: url) }
        catch { editor.error(error) }
    }
}

// Button-only confirmations support keyboard choice regardless of the macOS
// keyboard-navigation preference. Form dialogs retain their normal field keys.
final class ActionChoiceAlert: CompactSettingsAlert {
    var cancellationIndex: Int?
    private(set) var selectedButtonIndex = 0
    private func selectButton(_ index: Int) {
        selectedButtonIndex = index
        for (i, button) in buttons.enumerated() {
            if button.keyEquivalent == "\r" { button.keyEquivalent = "" }
            if i == index { button.keyEquivalent = "\r"; button.keyEquivalentModifierMask = [] }
        }
        window.defaultButtonCell = buttons[index].cell as? NSButtonCell
        window.initialFirstResponder = buttons[index]
        window.makeFirstResponder(buttons[index])
    }
    @discardableResult func handleChoiceKey(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.window === window, NSApp.modalWindow === window,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        let enabled = buttons.indices.filter { buttons[$0].isEnabled }
        guard !enabled.isEmpty else { return false }
        switch event.keyCode {
        case 48, 123, 124, 125, 126:
            // Buttons are laid out from right to left in response order.
            let step = event.keyCode == 124 || event.keyCode == 126 || (event.keyCode == 48 && event.modifierFlags.contains(.shift)) ? -1 : 1
            let current = enabled.firstIndex(of: selectedButtonIndex) ?? 0
            selectButton(enabled[(current + step + enabled.count) % enabled.count]); return true
        case 36, 76:
            guard buttons.indices.contains(selectedButtonIndex), buttons[selectedButtonIndex].isEnabled else { return false }
            buttons[selectedButtonIndex].performClick(nil); return true
        case 53:
            guard let index = cancellationIndex, buttons.indices.contains(index), buttons[index].isEnabled else { return false }
            buttons[index].performClick(nil); return true
        default: return false
        }
    }
    override func layout() {
        super.layout()
        for (index, button) in buttons.enumerated() {
            button.keyEquivalent = index == selectedButtonIndex ? "\r" : index == cancellationIndex ? "\u{1b}" : ""
        }
    }
    override func runModal() -> NSApplication.ModalResponse {
        layout()
        if let first = buttons.indices.first(where: { buttons[$0].isEnabled }) { selectButton(first) }
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handleChoiceKey(event) == true ? nil : event
        }
        defer { if let monitor { NSEvent.removeMonitor(monitor) } }
        return super.runModal()
    }
}

// Settings use a compact form layout rather than NSAlert's reserved icon area.
class CompactSettingsAlert: NSAlert {
    var minimumWidth: CGFloat = 340
    var minimumButtonWidth: CGFloat = 96
    var buttonSpacing: CGFloat = 12
    var leadingButton: NSButton?
    var closeButtonResponseIndex: Int?
    private var prepared = false
    override func layout() {
        if !prepared { prepared = true; super.layout() }
        let panel = super.window
        let form = accessoryView
        let errorHeight: CGFloat = informativeText.isEmpty ? 0 : 38
        let buttonWidths = buttons.map { max(minimumButtonWidth, $0.intrinsicContentSize.width + 12) }
        let leadingWidth: CGFloat = leadingButton == nil ? 0 : 124
        let width = max(minimumWidth, (form?.frame.width ?? 0) + 40, buttonWidths.reduce(0, +) + CGFloat(max(0, buttons.count - 1)) * buttonSpacing + 40 + leadingWidth)
        let formY: CGFloat = 66 + errorHeight
        let titleY = formY + (form?.frame.height ?? 0) + 12
        let root = NSView(frame: NSRect(x: 0, y: 0, width: width, height: titleY + 24 + 16))
        panel.setContentSize(root.frame.size); panel.contentView = root
        let heading = NSTextField(labelWithString: messageText)
        heading.font = .systemFont(ofSize: 17, weight: .semibold)
        let showsClose = closeButtonResponseIndex.map { buttons.indices.contains($0) } ?? false
        let headingX: CGFloat = showsClose ? 52 : 20
        let headingHeight = heading.intrinsicContentSize.height
        heading.frame = NSRect(x: headingX, y: titleY + 12 - headingHeight / 2, width: width - headingX - 20, height: headingHeight); root.addSubview(heading)
        if showsClose, let index = closeButtonResponseIndex {
            let close = PointerButton(title: "", target: self, action: #selector(chosen(_:)))
            close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close")
            close.imagePosition = .imageOnly
            close.isBordered = false
            close.contentTintColor = .secondaryLabelColor
            close.toolTip = "Close"; close.setAccessibilityLabel("Close")
            close.tag = index
            close.frame = NSRect(x: 16, y: heading.frame.midY - 14, width: 28, height: 28)
            root.addSubview(close)
        }
        if let form { form.removeFromSuperview(); form.frame.origin = NSPoint(x: 20, y: formY); root.addSubview(form) }
        if !informativeText.isEmpty {
            let error = NSTextField(wrappingLabelWithString: informativeText)
            error.font = .systemFont(ofSize: 11); error.textColor = .secondaryLabelColor
            error.frame = NSRect(x: 20, y: 56, width: width - 40, height: 36); root.addSubview(error)
        }
        if let leadingButton {
            leadingButton.removeFromSuperview()
            leadingButton.frame = NSRect(x: 20, y: 16, width: 112, height: 32)
            root.addSubview(leadingButton)
        }
        var right = width - 20
        // Preserve NSAlert response order while placing the primary action at the right.
        for (index, button) in buttons.enumerated() {
            let buttonWidth = buttonWidths[index]
            right -= buttonWidth
            button.removeFromSuperview(); button.frame = NSRect(x: right, y: 16, width: buttonWidth, height: 32)
            button.target = self; button.action = #selector(chosen(_:)); button.tag = index
            button.keyEquivalent = index == 0 ? "\r" : index == 1 ? "\u{1b}" : ""
            root.addSubview(button); right -= buttonSpacing
        }
    }
    @objc private func chosen(_ sender: NSButton) {
        NSApp.stopModal(withCode: NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + sender.tag))
    }
    override func runModal() -> NSApplication.ModalResponse {
        let responder = window.initialFirstResponder
        layout(); window.center()
        if let responder { window.initialFirstResponder = responder }
        window.makeKeyAndOrderFront(nil)
        if let responder { window.makeFirstResponder(responder) }
        let response = EditorModalBackdrop.run { NSApp.runModal(for: window) }
        window.orderOut(nil)
        return response
    }
}

final class NormalizeDialog {
    let alert = CompactSettingsAlert()
    let field: NSTextField
    init(level: Double) {
        field = NSTextField(string: NumericInputFormatter.text(level))
        field.formatter = NumericInputFormatter(.signedDecimal)
        alert.messageText = "Normalize"
        let form = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 28))
        let label = NSTextField(labelWithString: "Maximum level")
        label.frame = NSRect(x: 0, y: 3, width: 130, height: 22); form.addSubview(label)
        field.frame = NSRect(x: 140, y: 1, width: 100, height: 26); field.setAccessibilityLabel("Maximum level (dBFS)"); form.addSubview(field)
        let unit = NSTextField(labelWithString: "dBFS"); unit.frame = NSRect(x: 250, y: 3, width: 50, height: 22); form.addSubview(unit)
        alert.accessoryView = form; alert.addButton(withTitle: "Process"); alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
    }
    func runModal() -> Double? {
        while alert.runModal() == .alertFirstButtonReturn {
            let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
            if let value = Double(text), (try? FragmentNormalization.validate(value)) != nil { return value }
            alert.informativeText = "Enter a maximum level between -120 and 0 dBFS."
        }
        return nil
    }
}

final class FragmentSettingsDialog: NSObject, NSTextFieldDelegate {
    let alert = CompactSettingsAlert()
    let name = NSTextField()
    let volume = NSTextField(), pan = NSTextField(), fadeIn = NSTextField(), fadeOut = NSTextField()
    let volumeSlider = NSSlider(value: 0, minValue: -48, maxValue: 24, target: nil, action: nil)
    let panSlider = NSSlider(value: 0, minValue: -90, maxValue: 90, target: nil, action: nil)
    let inCurve = NSPopUpButton(), outCurve = NSPopUpButton()
    let clip: Clip
    let store: AudioStore
    private(set) var peak: Double?
    init(clip: Clip, store: AudioStore, peak: Double? = nil) {
        self.clip = clip; self.store = store; self.peak = peak
        super.init()
        volume.formatter = NumericInputFormatter(.signedDecimal); pan.formatter = NumericInputFormatter(.signedDecimal)
        fadeIn.formatter = NumericInputFormatter(.unsignedDecimal); fadeOut.formatter = NumericInputFormatter(.unsignedDecimal)
        alert.messageText = "Edit fragment \(clip.name)"
        let form = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 234))
        name.stringValue = clip.name
        name.frame = NSRect(x: 116, y: 200, width: 362, height: 24)
        name.setAccessibilityLabel("Fragment name")
        form.addSubview(name)
        for (title, y) in [("Name", CGFloat(200)), ("Volume", 156), ("Pan", 112), ("Fade in", 56), ("Fade out", 12)] {
            let label = NSTextField(labelWithString: title); label.frame = NSRect(x: 0, y: y + 2, width: 110, height: 24); form.addSubview(label)
        }
        for (slider, field, value, y, unit) in [(volumeSlider, volume, clip.volumeDB, CGFloat(156), "dB"), (panSlider, pan, clip.pan, 112, "°")] {
            slider.frame = NSRect(x: 116, y: y, width: 216, height: 24); slider.target = self; slider.action = #selector(sliderChanged(_:)); form.addSubview(slider)
            field.stringValue = String(format: "%g", value); field.frame = NSRect(x: 344, y: y, width: 80, height: 24); field.delegate = self; form.addSubview(field)
            let label = NSTextField(labelWithString: unit); label.frame = NSRect(x: 432, y: y + 2, width: 45, height: 24); form.addSubview(label)
            slider.doubleValue = value
        }
        for (field, popup, value, curve, y) in [(fadeIn, inCurve, clip.fadeInMS, clip.fadeInCurve, CGFloat(56)), (fadeOut, outCurve, clip.fadeOutMS, clip.fadeOutCurve, 12)] {
            field.stringValue = String(format: "%g", value); field.frame = NSRect(x: 116, y: y, width: 80, height: 24); form.addSubview(field)
            let label = NSTextField(labelWithString: "ms"); label.frame = NSRect(x: 204, y: y + 2, width: 32, height: 24); form.addSubview(label)
            popup.addItems(withTitles: FadeCurve.allCases.map(\.title)); popup.selectItem(at: FadeCurve.allCases.firstIndex(of: curve)!)
            popup.frame = NSRect(x: 244, y: y - 2, width: 234, height: 28); form.addSubview(popup)
        }
        for (control, title) in [(volume, "Volume (dB)"), (pan, "Pan (degrees)"), (fadeIn, "Fade in (ms)"), (fadeOut, "Fade out (ms)")] { control.setAccessibilityLabel(title) }
        volumeSlider.setAccessibilityLabel("Volume"); panSlider.setAccessibilityLabel("Pan")
        inCurve.setAccessibilityLabel("Fade in curve"); outCurve.setAccessibilityLabel("Fade out curve")
        alert.accessoryView = form; alert.addButton(withTitle: "Save"); alert.addButton(withTitle: "Cancel")
        alert.buttons[0].isEnabled = false; alert.window.initialFirstResponder = name
        if let peak { prepare(peak) }
    }
    private func number(_ field: NSTextField) -> Double? {
        guard let value = Double(field.stringValue.replacingOccurrences(of: ",", with: ".")), value.isFinite else { return nil }; return value
    }
    private func prepare(_ peak: Double) {
        do {
            let maximum = try FragmentSettings.maximumVolume(clip: clip, peak: peak)
            self.peak = peak; volumeSlider.maxValue = maximum
            volumeSlider.toolTip = String(format: "Maximum without clipping: %.2f dB", maximum)
            volumeSlider.doubleValue = max(-48, min(number(volume) ?? clip.volumeDB, maximum))
            volume.stringValue = String(format: "%g", volumeSlider.doubleValue); alert.buttons[0].isEnabled = true
        } catch { alert.informativeText = error.localizedDescription; alert.buttons[0].isEnabled = false; alert.layout() }
    }
    @objc private func sliderChanged(_ sender: NSSlider) {
        (sender === volumeSlider ? volume : pan).stringValue = String(format: "%g", (sender.doubleValue * 100).rounded() / 100)
    }
    func controlTextDidEndEditing(_ notification: Notification) {
        if let field = notification.object as? NSTextField, let value = number(field) {
            let slider = field === volume ? volumeSlider : panSlider
            slider.doubleValue = max(slider.minValue, min(value, slider.maxValue))
            field.stringValue = String(format: "%g", slider.doubleValue)
        }
    }
    func runModal() -> FragmentSettings? {
        if peak == nil {
            let cached = store.cache[clip.source], rate = store.sampleRate
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                do {
                    let data = try cached ?? AudioStore.decode(URL(fileURLWithPath: clip.source), sampleRate: rate)
                    let measured = FragmentNormalization.peak(for: clip, data: data, sampleRate: rate)
                    DispatchQueue.main.async { [self] in
                        if store.sampleRate == rate { store.cache[clip.source] = data }
                        prepare(measured)
                    }
                } catch { DispatchQueue.main.async { [self] in alert.informativeText = error.localizedDescription; alert.layout() } }
            }
        }
        while alert.runModal() == .alertFirstButtonReturn {
            guard let peak, let volumeDB = number(volume), let panValue = number(pan), let first = number(fadeIn), let last = number(fadeOut) else { alert.informativeText = "Enter valid numeric values."; continue }
            var settings = FragmentSettings(clip)
            settings.name = name.stringValue
            settings.volumeDB = volumeDB; settings.pan = panValue; settings.fadeInMS = first; settings.fadeOutMS = last
            settings.fadeInCurve = FadeCurve.allCases[inCurve.indexOfSelectedItem]; settings.fadeOutCurve = FadeCurve.allCases[outCurve.indexOfSelectedItem]
            do { return FragmentSettings(try settings.applying(to: clip, peak: peak)) }
            catch { alert.informativeText = error.localizedDescription }
        }
        return nil
    }
}

final class ShortcutRecorder: PointerButton {
    var key = ""
    var flags: NSEvent.ModifierFlags = []
    private var monitor: Any?
    private static weak var active: ShortcutRecorder?
    static func letter(for code: UInt16) -> String? {
        [0: "a", 1: "s", 2: "d", 3: "f", 4: "h", 5: "g", 6: "z", 7: "x", 8: "c", 9: "v", 11: "b", 12: "q", 13: "w", 14: "e", 15: "r", 16: "y", 17: "t", 31: "o", 32: "u", 34: "i", 35: "p", 37: "l", 38: "j", 40: "k", 45: "n", 46: "m"][code]
    }
    func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }; refreshTitle()
    }
    override init(frame: NSRect) { super.init(frame: frame); target = self; action = #selector(recordShortcut); bezelStyle = .rounded }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func refreshTitle() {
        let names = [" ": "Space", "\r": "Return", "\u{8}": "Backspace", "\u{1b}": "Escape", "\u{f702}": "←", "\u{f703}": "→", "\u{f700}": "↑", "\u{f701}": "↓"]
        title = key.isEmpty ? "None" : (flags.contains(.control) ? "⌃" : "") + (flags.contains(.option) ? "⌥" : "") + (flags.contains(.shift) ? "⇧" : "") + (flags.contains(.command) ? "⌘" : "") + (names[key] ?? key.uppercased())
    }
    @objc private func recordShortcut() {
        Self.active?.stopRecording(); Self.active = self
        title = "Press keys"
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            self.flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
            let special: [UInt16: String] = [51: "\u{8}", 117: "\u{8}", 36: "\r", 76: "\r"]
            self.key = special[event.keyCode] ?? Self.letter(for: event.keyCode) ?? event.charactersIgnoringModifiers?.lowercased() ?? ""
            // Escape clears a binding; Escape itself can be restored with Restore Defaults.
            if event.keyCode == 53 { self.key = ""; self.flags = [] }
            if let monitor = self.monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            self.refreshTitle(); return nil
        }
    }
    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation, NSToolbarDelegate, NSMenuDelegate {
    var window: NSWindow!
    var editor: Editor!
    var timeline: Timeline!
    var notificationOverlay: ToastOverlay!
    var timeLabel: NSTextField!
    var tempoButton: NSButton!
    var bpmButton: NSButton!
    var metronomeButton: NSButton!
    var projectLabel: ProjectNameLabel!
    let projectNameField = InlineNameField(frame: .zero)
    var projectNameView: ProjectNameView!
    var qualityButton: NSButton!
    var playButton: NSButton!
    var recordButton: NSButton!
    var loopButton: NSButton!
    var audioRoutingWindow: AudioRoutingWindow?
    let performanceIndicators = PerformanceIndicators()
    var exportButton: NSButton!
    var editButtons: [NSButton] = []
    var fragmentMuteButton: NSButton!
    let masterVolumeControl = MixerVolumeControl(frame: .zero)
    var masterFXButton: MixerFXButton!
    let masterLabel = NSTextField(labelWithString: "MASTER")
    var masterGroup: NSStackView!
    private var recentProjectsWindow: RecentProjectsWindow?
    private let recentProjectsMenu = NSMenu(title: "Open recent")
    private var titlebarItems: [NSToolbarItem.Identifier: NSToolbarItem] = [:]
    private(set) var projectFileButtons: [String: NSButton] = [:]
    private let titlebarOrder: [NSToolbarItem.Identifier] = [NSToolbarItem.Identifier("project"), NSToolbarItem.Identifier("files"), .flexibleSpace, NSToolbarItem.Identifier("master"), .flexibleSpace, NSToolbarItem.Identifier("quality"), NSToolbarItem.Identifier("io"), NSToolbarItem.Identifier("export")]
    var closingConfirmed = false
    var dialogAutomation: ((NSAlert) -> Void)?
    var fragmentDialogAutomation: ((FragmentSettingsDialog) -> Void)?
    private var shortcutMonitor: Any?
    private var transportDisplayLink: CADisplayLink?
    var transportDisplayIsPaused: Bool { transportDisplayLink?.isPaused ?? true }
    private(set) var fullRefreshCount = 0
    private(set) var transportFrameCount = 0
    private func synchronizeDisplayLink() {
        if transportDisplayLink == nil {
            let link = window.displayLink(target: self, selector: #selector(displayTransportFrame(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            link.add(to: .main, forMode: .common)
            link.add(to: .main, forMode: .modalPanel)
            transportDisplayLink = link
        }
        transportDisplayLink?.isPaused = (editor.timer == nil && !timeline.isEasingPlaybackScroll && !timeline.isAudioDropScrolling && !timeline.isFragmentEdgeScrolling) || !window.isVisible || window.isMiniaturized || !window.occlusionState.contains(.visible)
    }
    @objc private func displayTransportFrame(_ link: CADisplayLink) {
        guard editor.timer != nil || timeline.isEasingPlaybackScroll || timeline.isAudioDropScrolling || timeline.isFragmentEdgeScrolling else { link.isPaused = true; return }
        editor.updateTransportFrame()
        timeline.presentTransportFrame()
        timeline.advanceAudioDropScroll()
        timeline.advanceFragmentEdgeScroll()
        updatePositionLabel()
        transportFrameCount += 1
        if editor.timer == nil && !timeline.isEasingPlaybackScroll && !timeline.isAudioDropScrolling && !timeline.isFragmentEdgeScrolling { link.isPaused = true }
    }
    func windowDidChangeOcclusionState(_ notification: Notification) { synchronizeDisplayLink() }
    private var hiddenProjectWindows: [NSWindow] = []
    private var projectAuxiliaryWindows: [NSWindow] {
        Array(editor.effectsWindows.values).compactMap { $0.window } +
        Array(editor.pluginWindows.values).compactMap { $0.window } +
        [editor.pluginInstaller?.window, editor.projectOpener?.window, editor.mediaCleaner?.window, editor.importer?.window, editor.exporter?.window, audioRoutingWindow?.window].compactMap { $0 }
    }
    func windowWillMiniaturize(_ notification: Notification) {
        guard notification.object as? NSWindow === window else { return }
        for rack in editor.effectsWindows.values { rack.plugins.popover.close() }
        let auxiliary = projectAuxiliaryWindows
        // Preserve front-to-back order and restore only windows still owned by
        // the project: closing an effect/import while hidden must stay closed.
        hiddenProjectWindows = NSApp.orderedWindows.filter { candidate in
            candidate.isVisible && auxiliary.contains(where: { $0 === candidate })
        }
        hiddenProjectWindows.forEach { $0.orderOut(nil) }
    }
    func windowDidMiniaturize(_ notification: Notification) { synchronizeDisplayLink() }
    func windowDidDeminiaturize(_ notification: Notification) {
        guard notification.object as? NSWindow === window else { return }
        let auxiliary = projectAuxiliaryWindows
        for hidden in hiddenProjectWindows.reversed() where auxiliary.contains(where: { $0 === hidden }) { hidden.orderFront(nil) }
        hiddenProjectWindows = []
        synchronizeDisplayLink()
    }
    private var lastPositionLabelUpdate = -Double.infinity
    private func updatePositionLabel() {
        // Text has no motion to interpolate. Avoid native text layout at display
        // cadence; keep the moving playhead/viewport at the full display rate.
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastPositionLabelUpdate >= 1.0 / 25 else { return }
        lastPositionLabelUpdate = now
        let time = editor.cursor
        if editor.project.tempoMode {
            let running = editor.isPlaying || editor.isRecording
            let title = running ? TempoGrid.positionLabel(time: time, bpm: editor.project.tempo) : (editor.project.tempo.rounded() == editor.project.tempo ? String(Int(editor.project.tempo)) : String(format: "%.1f", editor.project.tempo)) + " BPM"
            if bpmButton.title != title { bpmButton.title = title }
        } else {
            let text = String(format: "%02d:%02d.%03d", Int(time) / 60, Int(time) % 60, Int(time * 1000) % 1000)
            if timeLabel.stringValue != text { timeLabel.stringValue = text }
        }
    }
    private func refreshTransport() {
        synchronizeDisplayLink()
        guard window.isVisible, !window.isMiniaturized, window.occlusionState.contains(.visible) else { return }
        // The display link presents cursor + viewport atomically. Meter polling
        // must not add a second, unsynchronized scroll/position pass at 25 Hz.
        if transportDisplayIsPaused {
            timeline.presentTransportFrame()
            updatePositionLabel()
        }
        timeline.refreshTransportMeters()
        let master = editor.project.masterTrack
        masterVolumeControl.updateMeter(editor.displayedTrackMeter(master), active: editor.isMeteringAudio, recording: false,
                                        showsPeaks: true)
        // Recording peaks arrive at 25 Hz. The display link moves only the transport.
        timeline.invalidateRecordingPreview()
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "enotix.Sounder") where app.processIdentifier != ProcessInfo.processInfo.processIdentifier { app.terminate() }
        do { editor = Editor(store: try AudioStore(), preferences: CommandLine.arguments.contains("--ui-test") ? nil : .standard); editor.preparesPlaybackInBackground = !CommandLine.arguments.contains("--ui-test"); editor.keepsPluginsRunning = !CommandLine.arguments.contains("--ui-test") }
        catch { NSAlert(error: error).runModal(); NSApp.terminate(nil); return }
        SandboxFiles.restore()
        NSApp.appearance = NSAppearance(named: .darkAqua)
        let editorWindow = EditorWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 790), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window = editorWindow
        window.title = "Sounder"; window.titleVisibility = .hidden; window.titlebarAppearsTransparent = true; window.backgroundColor = panelColor; window.minSize = NSSize(width: 1000, height: 600); window.delegate = self
        let content = EditorContentView(); content.wantsLayer = true; content.layer?.backgroundColor = background.cgColor; window.contentView = content
        let stack = NSStackView(); stack.orientation = .vertical; stack.spacing = 0; stack.alignment = .leading; stack.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: content.leadingAnchor), stack.trailingAnchor.constraint(equalTo: content.trailingAnchor), stack.topAnchor.constraint(equalTo: content.safeAreaLayoutGuide.topAnchor), stack.bottomAnchor.constraint(equalTo: content.bottomAnchor)])
        installTitlebarControls()
        let toolbarTopInset: CGFloat = 10 / 1.5
        let toolbar = NSStackView(); toolbar.orientation = .horizontal; toolbar.spacing = 14; toolbar.edgeInsets = NSEdgeInsets(top: toolbarTopInset, left: 22, bottom: 12, right: 22)
        playButton = button("Play / pause · Space", "play.fill", #selector(play))
        recordButton = button("Record · R", "record.circle", #selector(record)); recordButton.contentTintColor = .systemRed
        loopButton = button("Loop", "repeat", #selector(toggleLoop))
        loopButton.setButtonType(.pushOnPushOff)
        (loopButton as? PointerButton)?.activeAppearanceColor = accent
        toolbar.addArrangedSubview(section("PLAYER", [button("Return to start", "backward.end.fill", #selector(rewind)), playButton, button("Stop and return to playback start · Escape", "stop.fill", #selector(stop)), recordButton, loopButton]))
        let split = button("Split at playhead · S", "scissors", #selector(split)); let trim = button("Trim to ruler selection", "crop", #selector(trim)); let delete = button("Delete fragments · Delete", "trash", #selector(deleteClips))
        let join = button("Join selected fragments · ⌘J", "link", #selector(join))
        let normalize = button("Normalize · N", "waveform.path", #selector(normalize))
        fragmentMuteButton = button("Mute selected fragments", "speaker.slash", #selector(muteFragments))
        let importButton = button("Import audio · ⌘I", "square.and.arrow.down.on.square", #selector(importAudio))
        toolbar.addArrangedSubview(section("FRAGMENTS", [split, trim, delete, join, normalize, fragmentMuteButton, importButton]))
        let addTrack = button("Add track · ⌘T", "plus", #selector(addTrack)); let nest = button("Add nested track", "arrow.turn.down.right", #selector(nest)); let removeTrack = button("Delete track", "minus", #selector(removeTrack))
        toolbar.addArrangedSubview(section("TRACKS", [addTrack, nest, removeTrack])); editButtons = [split, trim, delete, join, normalize, fragmentMuteButton, addTrack, nest, removeTrack, importButton]
        toolbar.addArrangedSubview(section("VIEW", [button("Zoom out", "minus.magnifyingglass", #selector(zoomOut)), button("Zoom in", "plus.magnifyingglass", #selector(zoomIn))]))
        let spacer2 = NSView(); spacer2.setContentHuggingPriority(.defaultLow, for: .horizontal); toolbar.addArrangedSubview(spacer2)
        performanceIndicators.bufferValue = { [weak self] in self?.editor.bufferPercent ?? 0 }
        performanceIndicators.bufferAverageSource = { [weak self] in self?.editor.player?.bufferFill ?? self?.editor.shuttle?.bufferFill }
        performanceIndicators.bufferDescription = { [weak self] in self?.editor.bufferDescription ?? "" }
        performanceIndicators.idleBufferText = { [weak self] in
            guard let self, self.editor.canEditPlaybackBuffer else { return nil }
            return self.editor.playbackBufferLabel
        }
        performanceIndicators.editBuffer = { [weak self] in self?.editPlaybackBuffer() }
        toolbar.addArrangedSubview(performanceIndicators)
        metronomeButton = PointerButton(image: NSImage(systemSymbolName: "metronome", accessibilityDescription: "Metronome")!, target: self, action: #selector(toggleMetronome))
        metronomeButton.setButtonType(.pushOnPushOff); metronomeButton.isBordered = false; metronomeButton.imagePosition = .imageOnly
        metronomeButton.widthAnchor.constraint(equalToConstant: 20).isActive = true
        metronomeButton.heightAnchor.constraint(equalToConstant: 24).isActive = true
        metronomeButton.setAccessibilityLabel("Metronome")
        (metronomeButton as? PointerButton)?.activeAppearanceColor = .systemOrange
        tempoButton = PointerButton(title: "Tempo", target: self, action: #selector(toggleTempo))
        (tempoButton as? PointerButton)?.useStandardTextStyle()
        tempoButton.setButtonType(.pushOnPushOff)
        (tempoButton as? PointerButton)?.activeAppearanceColor = .systemOrange
        bpmButton = textButton("120 BPM", size: 18, action: #selector(editTempo), cursor: .iBeam)
        bpmButton.contentTintColor = .systemOrange; bpmButton.toolTip = "Edit tempo (4/4)"; bpmButton.isHidden = true
        timeLabel = NSTextField(labelWithString: "00:00.000"); timeLabel.font = .monospacedDigitSystemFont(ofSize: 18, weight: .light); timeLabel.textColor = accent
        bpmButton.font = timeLabel.font
        let positionDisplay = NSStackView(views: [timeLabel, bpmButton]); positionDisplay.spacing = 6; positionDisplay.alignment = .centerY
        let tempoSpacer = NSView()
        tempoSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let tempoRow = NSStackView(views: [positionDisplay, tempoSpacer, metronomeButton, tempoButton])
        tempoRow.orientation = .horizontal; tempoRow.alignment = .centerY; tempoRow.spacing = 2
        tempoRow.setCustomSpacing(6, after: metronomeButton)
        let timelineControls = NSView()
        tempoRow.translatesAutoresizingMaskIntoConstraints = false; timelineControls.addSubview(tempoRow)
        NSLayoutConstraint.activate([
            tempoRow.leadingAnchor.constraint(equalTo: timelineControls.leadingAnchor, constant: 22),
            tempoRow.trailingAnchor.constraint(equalTo: timelineControls.trailingAnchor, constant: -22),
            tempoRow.centerYAnchor.constraint(equalTo: timelineControls.centerYAnchor)
        ])
        add(toolbar, to: stack, height: 84 - (10 - toolbarTopInset))
        let scroll = NSScrollView(); scroll.hasHorizontalScroller = true; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.drawsBackground = false
        let viewport = NSView()
        scroll.autoresizingMask = [.width, .height]; viewport.addSubview(scroll)
        timeline = Timeline(editor); scroll.documentView = timeline; timeline.installHeaderControls(timelineControls)
        timeline.installControlsOverlay(in: viewport); add(viewport, to: stack)
        editorWindow.prepareForPointerEvent = { [weak self] in self?.timeline.synchronizeScrollPresentation() }
        content.canvasCursor = { [weak self] in self?.timeline.presentationCursor }
        notificationOverlay = ToastOverlay.install(in: content, center: editor.notifications)
        timeline.scrollAnimationChanged = { [weak self] in self?.synchronizeDisplayLink() }
        editor.changed = { [weak self] in self?.refresh() }
        editor.transportChanged = { [weak self] in self?.refreshTransport() }
        buildMenu()
        shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            if self.handleShuttleShortcut(event) || self.handlePopupShortcut(event) { return nil }
            return self.handlePhysicalShortcut(event) ? nil : event
        }
        NotificationCenter.default.addObserver(self, selector: #selector(cancelShuttle), name: NSApplication.didResignActiveNotification, object: NSApp)
        NotificationCenter.default.addObserver(self, selector: #selector(cancelShuttle), name: NSWindow.didResignKeyNotification, object: nil)
        window.center(); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); refresh()
        if let index = CommandLine.arguments.firstIndex(of: "--import-ui-test"), index + 1 < CommandLine.arguments.count { importUITest(URL(fileURLWithPath: CommandLine.arguments[index + 1])); return }
        if let index = CommandLine.arguments.firstIndex(of: "--playback-cpu-ui-test"), index + 1 < CommandLine.arguments.count {
            let path = CommandLine.arguments[index + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.playbackCPUProfile(path: path) }; return
        }
        if CommandLine.arguments.contains("--ui-test") { uiTest(); return }
        let projects = RecentProjectsWindow(editor: editor)
        recentProjectsWindow = projects
        editor.projectOpened = { [weak projects] in projects?.window.orderOut(nil) }
        projects.show()
    }
    private func installTitlebarControls() {
        let icon = Bundle.main.url(forResource: "AppIcon", withExtension: "icns").flatMap { NSImage(contentsOf: $0) }
        if let icon { NSApp.applicationIconImage = icon }
        projectLabel = ProjectNameLabel(labelWithString: Editor.defaultProjectName)
        projectLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        projectLabel.textColor = .secondaryLabelColor
        projectLabel.target = self; projectLabel.action = #selector(renameProject)
        projectLabel.setAccessibilityLabel("Project name")
        projectLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        projectLabel.toolTip = "Rename project"; projectLabel.lineBreakMode = .byTruncatingTail
        projectNameField.font = projectLabel.font; projectNameField.setAccessibilityLabel("Project name")
        projectNameField.textColor = projectLabel.textColor
        projectNameView = ProjectNameView(label: projectLabel, field: projectNameField)
        qualityButton = textButton(ProjectAudioFormat().label, size: 10, action: #selector(audioSettings)); qualityButton.toolTip = "Project audio settings"
        (qualityButton as? PointerButton)?.contentPadding = NSSize(width: 10, height: 5)
        let export = PointerButton(title: "Export", target: self, action: #selector(exportAudio))
        export.useStandardTextStyle()
        export.faceColor = accent
        exportButton = export
        let io = PointerButton(title: "In | Out", target: self, action: #selector(showAudioRouting))
        io.useStandardTextStyle()
        masterVolumeControl.widthAnchor.constraint(equalToConstant: 200).isActive = true
        masterVolumeControl.heightAnchor.constraint(equalToConstant: 26).isActive = true
        masterVolumeControl.slider.target = self; masterVolumeControl.slider.action = #selector(changeMasterVolume(_:))
        masterFXButton = MixerFXButton(title: "FX", target: nil, action: nil)
        masterFXButton.widthAnchor.constraint(equalToConstant: MixerFXButton.controlWidth).isActive = true
        masterFXButton.heightAnchor.constraint(equalToConstant: 20).isActive = true
        masterLabel.font = .systemFont(ofSize: 10, weight: .semibold); masterLabel.textColor = .secondaryLabelColor
        masterGroup = NSStackView(views: [masterLabel, masterFXButton, masterVolumeControl])
        masterGroup.orientation = .horizontal; masterGroup.alignment = .centerY; masterGroup.spacing = 10
        masterGroup.widthAnchor.constraint(equalToConstant: masterLabel.intrinsicContentSize.width + MixerFXButton.controlWidth + 200 + 20).isActive = true
        masterGroup.heightAnchor.constraint(equalToConstant: 26).isActive = true
        let fileActions = [("open", "Open project", "folder", #selector(openProject)),
                           ("save", "Save project", "square.and.arrow.down", #selector(saveProject)),
                           ("reveal", "Show project in Finder", "folder.badge.gearshape", #selector(revealProjectFiles)),
                           ("cleanup", "Clean up project folder", "broom", #selector(cleanProjectFolder))]
        let fileViews = fileActions.map { id, label, image, action -> NSButton in
            let control = button(label, image, action); projectFileButtons[id] = control; return control
        }
        let files = NSStackView(views: fileViews); files.orientation = .horizontal; files.alignment = .centerY; files.spacing = 6
        files.widthAnchor.constraint(equalToConstant: CGFloat(fileViews.count) * 32 + CGFloat(fileViews.count - 1) * 6).isActive = true
        files.heightAnchor.constraint(equalToConstant: 28).isActive = true
        let controls: [(String, String, NSView)] = [
            ("project", "Project name", projectNameView),
            ("files", "Project files", files),
            ("master", "Master", masterGroup),
            ("quality", "Project audio settings", qualityButton),
            ("io", "Audio inputs and output", io),
            ("export", "Export", export)
        ]
        for (id, label, view) in controls {
            let identifier = NSToolbarItem.Identifier(id)
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.label = label; item.toolTip = label
            if ["quality", "io", "export"].contains(id) {
                let spacing = NSStackView(views: [view])
                spacing.orientation = .horizontal
                spacing.edgeInsets = NSEdgeInsets(top: 0, left: 3, bottom: 0, right: 3)
                item.view = spacing
            } else {
                item.view = view
            }
            // Custom toolbar views still receive the system glass bezel unless explicitly opted out.
            item.isBordered = false
            if ["files", "export", "io", "quality", "master", "masterFX"].contains(id) { item.autovalidates = false }
            item.visibilityPriority = .high
            titlebarItems[identifier] = item
        }
        let toolbar = NSToolbar(identifier: "Sounder.ProjectToolbar")
        toolbar.delegate = self; toolbar.displayMode = .iconOnly; toolbar.allowsUserCustomization = false
        toolbar.centeredItemIdentifiers = [NSToolbarItem.Identifier("master")]
        window.toolbarStyle = .unifiedCompact; window.toolbar = toolbar
    }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { titlebarOrder }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { titlebarOrder }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? { titlebarItems[identifier] }
    func uiTest() {
        if ["--graphics-ui-test", "--track-mix-ui-test", "--track-meters-ui-test", "--master-mix-ui-test", "--meter-layers-ui-test"].contains(where: CommandLine.arguments.contains) {
            // These integration tests require visible frames and actual pointer
            // hover; keep their editor above the app used to launch the tests.
            window.level = .floating; window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        do {
            let url = editor.audio.freshURL()
            let samples = (0..<384_000).map { i -> Float in
                let t = Double(i) / sampleRate
                let envelope = 0.1 + 0.65 * abs(sin(t * 2.3))
                return Float(sin(t * 2 * .pi * 220) * envelope)
            }
            let right = (0..<384_000).map { i -> Float in
                let t = Double(i) / sampleRate
                return Float(sin(t * 2 * .pi * 330) * (0.05 + 0.25 * abs(cos(t * 1.7))))
            }
            try editor.audio.write(AudioSignal(channels: [samples, right]), to: url)
            let a = Clip(name: "Voice · first take", source: url.path, start: 1, duration: 8, order: 1)
            let b = Clip(name: "Retake · newest on top", source: url.path, start: 5, offset: 1, duration: 4, order: 2)
            let parent = Track(name: "Voice", clips: [a, b])
            let child = Track(name: "Room tone", parent: parent.id, clips: [Clip(name: "Atmosphere", source: url.path, start: 0, duration: 8, order: 3)])
            editor.project = Project(tracks: [parent, child, Track(name: "Music")], nextOrder: 4)
            editor.selectedTrack = parent.id; editor.selection = [b.id]; editor.cursor = 5.8
            if let fxIndex = CommandLine.arguments.firstIndex(of: "--fx-ui-test"), fxIndex + 1 < CommandLine.arguments.count {
                let path = CommandLine.arguments[fxIndex + 1]
                let host = try SNPluginHost(path: path, classID: "", state: nil)
                editor.project.tracks[0].effects = [PluginEffect(name: host.pluginName, path: path, classID: host.classID, state: try host.saveState())]
                editor.project.tracks[1].effects = [PluginEffect(name: host.pluginName, path: path, classID: host.classID, state: try host.saveState(), bypassed: true)]
            }
            refresh()
            if CommandLine.arguments.contains("--playback-scroll-ui-test") { try verifyPlaybackScrollUI() }
            if CommandLine.arguments.contains("--graphics-ui-test") { try verifyGraphicsUI() }
            if CommandLine.arguments.contains("--meter-layers-ui-test") { try verifyMeterLayersUI() }
            if CommandLine.arguments.contains("--live-recording-ui-test") { try liveRecordingUITest(originalURL: url); return }
            if CommandLine.arguments.contains("--button-hover-ui-test") { try verifyButtonHoverUI() }
            if CommandLine.arguments.contains("--performance-ui-test") { try verifyPerformanceUI() }
            if CommandLine.arguments.contains("--audio-routing-ui-test") { try verifyAudioRoutingUI() }
            if CommandLine.arguments.contains("--project-file-controls-ui-test") { try verifyProjectFileControlsUI() }
            if CommandLine.arguments.contains("--fragments-system-menu-ui-test") { try verifyFragmentsSystemMenuUI() }
            if CommandLine.arguments.contains("--fragment-fades-ui-test") { try verifyFragmentFadesUI() }
            if CommandLine.arguments.contains("--track-meters-ui-test") { try verifyTrackMetersUI() }
            if CommandLine.arguments.contains("--track-solo-ui-test") { try verifyTrackSoloUI() }
            if CommandLine.arguments.contains("--tempo-snapping-ui-test") { try verifyTempoSnappingUI() }
            if CommandLine.arguments.contains("--fragment-settings-ui-test") { try verifyFragmentSettingsUI() }
            if CommandLine.arguments.contains("--numeric-input-ui-test") { try verifyNumericInputUI() }
            if CommandLine.arguments.contains("--track-mix-ui-test") { try verifyTrackMixUI() }
            if let index = CommandLine.arguments.firstIndex(of: "--effects-rack-ui-test"), index + 1 < CommandLine.arguments.count {
                try verifyEffectsRackUI(URL(fileURLWithPath: CommandLine.arguments[index + 1]))
            }
            if CommandLine.arguments.contains("--master-mix-ui-test") { try verifyMasterMixerUI() }
            if CommandLine.arguments.contains("--choice-alert-ui-test") { try verifyChoiceAlertsUI() }
            if CommandLine.arguments.contains("--loop-ui-test") { try verifyLoopUI() }
            if CommandLine.arguments.contains("--loop-recording-ui-test") { try verifyLoopRecordingUI() }
            if CommandLine.arguments.contains("--fragment-mute-ui-test") { try verifyFragmentMuteUI() }
            if CommandLine.arguments.contains("--normalize-ui-test") { try verifyNormalizationUI() }
            if CommandLine.arguments.contains("--stop-return-ui-test") { try verifyStopReturnUI() }
            if CommandLine.arguments.contains("--popup-shortcuts-ui-test") { try verifyPopupShortcutsUI() }
            if CommandLine.arguments.contains("--physical-shortcuts-ui-test") { try verifyPhysicalShortcutsUI() }
            if CommandLine.arguments.contains("--tap-tempo-ui-test") { try verifyTapTempoUI() }
            if CommandLine.arguments.contains("--tempo-ui-test") { try verifyTempoUI() }
            if CommandLine.arguments.contains("--plugin-catalog-ui-test") { try verifyPluginCatalogUI() }
            if CommandLine.arguments.contains("--export-progress-ui-test") { try verifyExportProgressUI() }
            if CommandLine.arguments.contains("--export-ui-test") { try verifyExportUI() }
            if CommandLine.arguments.contains("--restart-ui-test") { try verifyRestartUI() }
            if CommandLine.arguments.contains("--mute-ui-test") { try verifyMuteUI() }
            if CommandLine.arguments.contains("--zoom-ui-test") { try verifyZoomUI() }
            if CommandLine.arguments.contains("--project-view-ui-test") { try verifyProjectViewUI() }
            if CommandLine.arguments.contains("--range-ui-test") { try verifyRangeUI() }
            if CommandLine.arguments.contains("--shuttle-ui-test") { try verifyShuttleUI() }
            if CommandLine.arguments.contains("--boundary-seek-ui-test") { try verifyBoundarySeekUI() }
            if CommandLine.arguments.contains("--playhead-ui-test") { try verifyPlayheadUI() }
            if CommandLine.arguments.contains("--track-name-ui-test") { try verifyTrackNameUI() }
            if CommandLine.arguments.contains("--settings-ui-test") { try verifySettingsUI() }
            if CommandLine.arguments.contains("--notifications-ui-test") { try verifyNotificationInteractions(); finishNotificationUITest(audioURL: url); return }
            if CommandLine.arguments.contains("--fragment-clipboard-ui-test") { try verifyFragmentClipboardUI() }
            if CommandLine.arguments.contains("--fragment-menu-ui-test") { try verifyFragmentMenuUI() }
            if CommandLine.arguments.contains("--group-fragment-drag-ui-test") { try verifyGroupFragmentDragUI() }
            if CommandLine.arguments.contains("--import-placement-ui-test") { try verifyImportPlacementUI() }
            if CommandLine.arguments.contains("--fragment-snap-ui-test") { try verifyFragmentSnapUI() }
            if CommandLine.arguments.contains("--fragment-resize-ui-test") { try verifyFragmentResizeUI() }
            if CommandLine.arguments.contains("--marquee-ui-test") { try verifyMarqueeUI() }
            if CommandLine.arguments.contains("--track-drag-ui-test") { try verifyTrackDragUI() }
            if CommandLine.arguments.contains("--pinned-ruler-ui-test") { try verifyPinnedRulerUI() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                self.window.contentView!.layoutSubtreeIfNeeded()
                let content = self.window.contentView!
                let view = CommandLine.arguments.contains("--snapshot-window") ? (content.superview ?? content) : content
                if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    if let pathIndex = CommandLine.arguments.firstIndex(of: "--snapshot"), pathIndex + 1 < CommandLine.arguments.count {
                        try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: CommandLine.arguments[pathIndex + 1]))
                    }
                }
                if CommandLine.arguments.contains("--fx-ui-test"), let snapshotIndex = CommandLine.arguments.firstIndex(of: "--snapshot"), snapshotIndex + 1 < CommandLine.arguments.count {
                    let destination = URL(fileURLWithPath: CommandLine.arguments[snapshotIndex + 1]).deletingPathExtension().appendingPathExtension("rack.png")
                    EffectsWindow(editor: self.editor, trackID: child.id).run(snapshot: destination)
                }
                try? FileManager.default.removeItem(at: url)
                print("PASS: AppKit window and waveform timeline rendered")
                // The UI harness owns only disposable fixture data, never a user's project.
                self.closingConfirmed = true
                NSApp.terminate(nil)
            }
        } catch { fputs("UI test failed: \(error)\n", stderr); exit(1) }
    }
    func liveRecordingUITest(originalURL: URL) throws {
        let inputFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let session = try LiveRecorder(url: editor.audio.freshURL(), format: editor.project.audioFormat, inputFormat: inputFormat)
        try session.start(); editor.cursor = 1; editor.activateRecording(session)
        let initialClips = editor.project.tracks[0].clips.count
        var inputFrames = 0
        let feed = Timer(timeInterval: 0.04, repeats: true) { timer in
            if inputFrames >= 144_000 { timer.invalidate(); return }
            let count = min(1920, 144_000 - inputFrames)
            session.writer.append(captureTestBuffer(format: inputFormat, start: inputFrames, frames: count))
            inputFrames += count
        }
        RunLoop.main.add(feed, forMode: .common)
        func snapshot(later: Bool) {
            guard let index = CommandLine.arguments.firstIndex(of: "--snapshot"), index + 1 < CommandLine.arguments.count else { return }
            let original = URL(fileURLWithPath: CommandLine.arguments[index + 1])
            let path = later ? original.deletingPathExtension().appendingPathExtension("later.png") : original
            let view = window.contentView!; view.layoutSubtreeIfNeeded()
            if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: bitmap) }
                try? bitmap.representation(using: .png, properties: [:])?.write(to: path)
            }
        }
        var firstPeakCount = 0
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            guard self.editor.isRecording, self.editor.recordingPeaks.contains(where: { $0 > 0.1 }), self.editor.project.tracks[0].clips.count == initialClips else {
                fputs("FAIL: waveform is missing before Stop\n", stderr); exit(1)
            }
            firstPeakCount = self.editor.recordingPeaks.count; snapshot(later: false)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
            guard self.editor.isRecording, self.editor.recordingPeaks.count > firstPeakCount else { fputs("FAIL: live waveform did not grow\n", stderr); exit(1) }
            snapshot(later: true)
            print("PASS: recording waveform renders and grows while the take is still open")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) {
            feed.invalidate(); self.editor.stop()
            guard !self.editor.isRecording, self.editor.project.tracks[0].clips.count == initialClips + 1 else { fputs("FAIL: Stop did not save the live take\n", stderr); exit(1) }
            try? FileManager.default.removeItem(at: session.url); try? FileManager.default.removeItem(at: originalURL)
            self.editor.dirty = false; NSApp.terminate(nil)
        }
    }
    func verifyLongInlineName(_ field: InlineNameField) throws {
        guard let input = field.currentEditor() as? NSTextView else { throw SounderError.message("Name field has no text editor") }
        let original = input.string
        func replace(_ value: String) { input.selectAll(nil); input.insertText(value, replacementRange: input.selectedRange()) }
        replace(String(repeating: "W", count: 105))
        guard input.string.count == 100, field.stringValue.count == 100 else { throw SounderError.message("Name input exceeds 100 characters") }
        input.insertText("Z", replacementRange: input.selectedRange())
        guard input.string.count == 100 else { throw SounderError.message("Typing beyond 100 characters is accepted") }
        field.revealCaret()
        RunLoop.current.run(until: Date().addingTimeInterval(0.03))
        let end = NSRange(location: (input.string as NSString).length, length: 0)
        let caret = input.firstRect(forCharacterRange: end, actualRange: nil)
        let visible = window.convertToScreen(field.convert(field.bounds, to: nil))
        guard caret.minX >= visible.minX - 1 && caret.maxX <= visible.maxX + 1 else { throw SounderError.message("End caret is clipped: caret=\(caret), field=\(visible), editor=\(input.visibleRect)") }
        replace(String(repeating: "👩🏽‍💻", count: 101))
        guard input.string.count == 100, input.string == String(repeating: "👩🏽‍💻", count: 100) else { throw SounderError.message("Name limit splits composed Unicode characters") }
        replace(original)
        print("PASS: 100-character name limit, paste, typing, emoji and visible end caret in \(field.accessibilityLabel() ?? "name")")
    }
    func verifyTrackNameUI() throws {
        func event(_ type: NSEvent.EventType, _ point: NSPoint, clicks: Int = 1) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: timeline.convertDocumentPoint(point, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
        }
        func type(_ text: String, into field: InlineNameField) {
            if let input = field.currentEditor() as? NSTextView { input.selectAll(nil); input.insertText(text, replacementRange: input.selectedRange()) }
            else { field.stringValue = text }
        }
        func nameInkRows() throws -> ClosedRange<Int> {
            let nameRect = timeline.trackNameHitRect(row: 0, depth: 0)
            let view = window.contentView!
            let crop = timeline.convert(NSRect(x: nameRect.minX, y: nameRect.minY - 3, width: max(1, nameRect.width - 3), height: nameRect.height + 6), to: view)
            view.displayIfNeeded()
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: crop) else { throw SounderError.message("Could not capture the track name") }
            view.cacheDisplay(in: crop, to: bitmap)
            var rows: [Int] = []
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), color.redComponent > 0.65 && color.greenComponent > 0.65 && color.blueComponent > 0.65 {
                        rows.append(y); break
                    }
                }
            }
            guard let low = rows.min(), let high = rows.max() else { throw SounderError.message("Track-name capture contains no text") }
            return low...high
        }
        let inkBefore = try nameInkRows()
        let name = NSPoint(x: 45, y: timeline.ruler + 20)
        timeline.mouseDown(with: event(.leftMouseDown, name)); timeline.mouseUp(with: event(.leftMouseUp, name))
        guard timeline.nameField.isRenaming, NSApp.modalWindow == nil else { throw SounderError.message("Track name did not open inline: track=\(String(describing: timeline.renamingTrack)), field=\(timeline.nameField.isRenaming), frame=\(timeline.nameField.frame), visible=\(timeline.viewportRect), name=\(timeline.trackNameHitRect(row: 0, depth: 0)), modal=\(String(describing: NSApp.modalWindow))") }
        let inkDuring = try nameInkRows()
        guard inkBefore == inkDuring else { throw SounderError.message("Track-name glyphs shift when editing begins: \(inkBefore) → \(inkDuring)") }
        print("PASS: Track-name glyphs retain identical vertical pixel bounds when editing begins")
        guard let nameInput = timeline.nameField.currentEditor() as? NSTextView,
              nameInput.selectedRange().location < (nameInput.string as NSString).length else { throw SounderError.message("Track-name click moved the caret to the end") }
        type("Lead Voice", into: timeline.nameField)
        NSApp.sendEvent(event(.leftMouseDown, name, clicks: 2))
        NSApp.sendEvent(event(.leftMouseUp, name, clicks: 2))
        guard nameInput.selectedRange() == NSRange(location: 0, length: (nameInput.string as NSString).length) else { throw SounderError.message("Track-name double click did not select the entire name") }
        nameInput.insertText("Voice", replacementRange: nameInput.selectedRange())
        guard nameInput.string == "Voice" else { throw SounderError.message("Typing did not replace the whole selected track name") }
        timeline.nameField.placeCaret(with: event(.leftMouseUp, name))
        print("PASS: Track-name click places the caret at the pointer and double click selects the entire name for replacement")
        let initialNameWidth = timeline.nameField.frame.width
        guard !timeline.nameField.drawsBackground, initialNameWidth <= timeline.trackNameHitRect(row: 0, depth: 0).width + 5,
              (timeline.nameField.currentEditor() as? NSTextView)?.selectedRange().length == 0 else { throw SounderError.message("Track editor changes the label appearance or selects its text") }
        try verifyLongInlineName(timeline.nameField)
        type("Lead Voice", into: timeline.nameField)
        guard timeline.nameField.frame.width > initialNameWidth else { throw SounderError.message("Track editor does not grow with its text") }
        _ = timeline.nameField.control(timeline.nameField, textView: timeline.nameField.currentEditor() as! NSTextView, doCommandBy: #selector(NSResponder.insertNewline(_:)))
        guard editor.project.tracks[0].name == "Lead Voice", editor.dirty else { throw SounderError.message("Inline track rename did not save") }
        editor.undo(); guard editor.project.tracks[0].name == "Voice" else { throw SounderError.message("Track rename cannot be undone") }
        timeline.renameTrack(editor.project.tracks[0].id)
        type("Cancelled", into: timeline.nameField)
        _ = timeline.nameField.control(timeline.nameField, textView: timeline.nameField.currentEditor() as! NSTextView, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
        guard editor.project.tracks[0].name == "Voice" else { throw SounderError.message("Cancelling track rename changed the name") }
        timeline.renameTrack(editor.project.tracks[0].id); type("   ", into: timeline.nameField)
        guard !timeline.nameField.finish(commit: true, requireValid: true), timeline.nameField.isRenaming, editor.project.tracks[0].name == "Voice" else { throw SounderError.message("Empty track name was accepted") }
        type("Focus name", into: timeline.nameField); window.makeFirstResponder(timeline)
        guard editor.project.tracks[0].name == "Focus name", !timeline.nameField.isRenaming else { throw SounderError.message("Track rename did not commit on focus loss") }
        editor.undo()
        if let scroll = timeline.enclosingScrollView {
            scroll.contentView.scroll(to: NSPoint(x: 400, y: 0)); scroll.reflectScrolledClipView(scroll.contentView)
            timeline.renameTrack(editor.project.tracks[0].id)
            guard timeline.nameField.isRenaming, timeline.nameField.convert(timeline.nameField.bounds, to: timeline).minX >= timeline.viewportRect.minX else { throw SounderError.message("Inline editor does not follow pinned track column") }
            timeline.nameField.finish(commit: false)
            scroll.contentView.scroll(to: .zero); scroll.reflectScrolledClipView(scroll.contentView)
        }
        let childID = editor.project.tracks[1].id, targetID = editor.project.tracks[2].id
        let childName = NSPoint(x: 60, y: timeline.ruler + timeline.rowHeight + 28)
        let target = NSPoint(x: 60, y: timeline.ruler + timeline.rowHeight * 2 + 55)
        timeline.mouseDown(with: event(.leftMouseDown, childName)); timeline.mouseDragged(with: event(.leftMouseDragged, target)); timeline.mouseUp(with: event(.leftMouseUp, target))
        guard editor.project.tracks.first(where: { $0.id == childID })?.parent == targetID else { throw SounderError.message("Dragging a track name no longer nests the track") }
        editor.undo(); editor.dirty = false; refresh()
        print("PASS: inline track rename, Enter, Escape, empty-name validation, focus loss, horizontal scrolling, Undo and nesting drag")
    }
    func verifyNotificationInteractions() throws {
        func event(_ type: NSEvent.EventType, _ point: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: timeline.convertDocumentPoint(point, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        let start = NSPoint(x: 190, y: timeline.ruler + 55)
        timeline.mouseDown(with: event(.leftMouseDown, start))
        guard editor.notifications.messages.isEmpty else { throw SounderError.message("Clicking a track must not show the drag hint") }
        for _ in 0..<2 {
            timeline.mouseDragged(with: event(.leftMouseDragged, NSPoint(x: start.x + 10, y: start.y)))
            timeline.mouseUp(with: event(.leftMouseUp, NSPoint(x: start.x + 10, y: start.y)))
            timeline.mouseDown(with: event(.leftMouseDown, start))
        }
        timeline.mouseUp(with: event(.leftMouseUp, start))
        let fragment = NSPoint(x: timeline.header + editor.zoom * 2, y: timeline.ruler + 45)
        for _ in 0..<2 { timeline.mouseDown(with: event(.leftMouseDown, fragment)); timeline.mouseUp(with: event(.leftMouseUp, fragment)) }
        guard editor.notifications.messages.map(\.text) == ["Drag tracks to nest", "Shift click to multi select"] else { throw SounderError.message("UX hints must trigger exactly once at the relevant interaction") }
        print("PASS: real track drag and fragment selection trigger each UX hint once")
        guard notificationOverlay.hitTest(NSPoint(x: 10, y: 10)) == nil else { throw SounderError.message("Notifications intercept editor gestures") }
    }
    func finishNotificationUITest(audioURL: URL) {
        func snapshot(_ suffix: String = "") {
            guard let index = CommandLine.arguments.firstIndex(of: "--snapshot"), index + 1 < CommandLine.arguments.count else { return }
            let original = URL(fileURLWithPath: CommandLine.arguments[index + 1])
            let path = suffix.isEmpty ? original : original.deletingPathExtension().appendingPathExtension(suffix + ".png")
            let view = window.contentView!; view.layoutSubtreeIfNeeded()
            if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: bitmap) }
                try? bitmap.representation(using: .png, properties: [:])?.write(to: path)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            self.editor.renameProject("Studio Session")
            self.editor.error(SounderError.message("Unable to open audio file"))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            guard self.editor.notifications.messages.count == 4 else { fputs("FAIL: Expected four stacked notifications\n", stderr); exit(1) }
            let frames = self.notificationOverlay.visibleFrames
            guard zip(frames, frames.dropFirst()).allSatisfy({ $0.maxY < $1.minY }) else { fputs("FAIL: Notifications overlap\n", stderr); exit(1) }
            snapshot()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.4) {
            let messages = self.editor.notifications.messages
            let frames = self.notificationOverlay.visibleFrames
            guard messages.count == 2, messages[0].style == .success, frames.count == 2, abs(frames[0].minY - 16) < 1 else { fputs("FAIL: Notifications did not expire independently and reflow upward\n", stderr); exit(1) }
            snapshot("reflow")
            print("PASS: four-second timers expire earlier cards and move remaining cards upward")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.5) {
            guard self.editor.notifications.messages.isEmpty else { fputs("FAIL: Notifications did not expire\n", stderr); exit(1) }
            try? FileManager.default.removeItem(at: audioURL)
            self.editor.dirty = false; NSApp.terminate(nil)
        }
    }
    func showSettingsDialog(_ alert: NSAlert) -> NSApplication.ModalResponse {
        if let automate = dialogAutomation {
            let timer = Timer(timeInterval: 0.1, repeats: false) { _ in automate(alert) }
            RunLoop.main.add(timer, forMode: .modalPanel)
        }
        return EditorModalBackdrop.run { alert.runModal() }
    }
    func verifySettingsUI() throws {
        let originalDirty = editor.dirty
        editor.dirty = true; refresh()
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        let dirtyWidth = projectNameView.frame.width
        let positions = projectFileButtons.mapValues { $0.convert(NSPoint.zero, to: nil) }
        editor.dirty = false; refresh()
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        guard abs(projectNameView.frame.width - dirtyWidth) < 0.5,
              projectFileButtons.allSatisfy({ id, button in positions[id] == button.convert(NSPoint.zero, to: nil) }) else {
            throw SounderError.message("Saving shifts the project file buttons when the dirty dot disappears")
        }
        editor.dirty = originalDirty; refresh()
        print("PASS: Open/Save/Show in Finder stay fixed when the unsaved-project dot disappears")
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        let initialWidth = projectNameView.frame.width
        let qualityPosition = qualityButton.convert(NSPoint.zero, to: nil)
        projectLabel.sendAction(projectLabel.action, to: projectLabel.target)
        guard projectNameField.isRenaming, projectLabel.isHidden, NSApp.modalWindow == nil else { throw SounderError.message("Project name did not open inline") }
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        guard abs(projectNameView.frame.width - initialWidth) < 1,
              abs(qualityButton.convert(NSPoint.zero, to: nil).x - qualityPosition.x) < 1,
              !projectNameField.drawsBackground,
              (projectNameField.currentEditor() as? NSTextView)?.selectedRange().length == 0 else { throw SounderError.message("Beginning project rename changes layout or text appearance: \(initialWidth) → \(projectNameView.frame.width), quality \(qualityPosition.x) → \(qualityButton.convert(NSPoint.zero, to: nil).x), selection \(String(describing: (projectNameField.currentEditor() as? NSTextView)?.selectedRange()))") }
        if let input = projectNameField.currentEditor() as? NSTextView { input.insertText(" Extended", replacementRange: input.selectedRange()) }
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        guard projectNameView.frame.width > initialWidth else { throw SounderError.message("Project editor does not grow with its text") }
        try verifyLongInlineName(projectNameField)
        projectNameField.stringValue = "Studio Session"; projectNameField.finish(commit: true, requireValid: true)
        guard editor.projectName == "Studio Session", projectLabel.stringValue.contains("Studio Session"), !projectLabel.isHidden else { throw SounderError.message("Inline project rename did not save") }
        projectLabel.sendAction(projectLabel.action, to: projectLabel.target)
        projectNameField.stringValue = "Cancelled name"; projectNameField.finish(commit: false)
        guard editor.projectName == "Studio Session" else { throw SounderError.message("Cancelling a rename changed the project") }
        projectLabel.sendAction(projectLabel.action, to: projectLabel.target); projectNameField.stringValue = " "
        guard !projectNameField.finish(commit: true, requireValid: true), editor.projectName == "Studio Session" else { throw SounderError.message("Empty project name was accepted") }
        projectNameField.finish(commit: false)
        editor.undo(); guard editor.projectName == Editor.defaultProjectName else { throw SounderError.message("Inline project rename cannot be undone") }
        editor.redo()
        print("PASS: inline project name editing, Cancel, empty-name validation, Undo and Redo")
        dialogAutomation = { alert in
            let popups = alert.accessoryView!.subviews.compactMap { $0 as? NSPopUpButton }
            popups[0].selectItem(at: 3); popups[1].selectItem(at: 1); popups[2].selectItem(at: 1)
            NSApp.stopModal(withCode: .alertFirstButtonReturn)
        }
        qualityButton.performClick(nil)
        guard editor.project.audioFormat == ProjectAudioFormat(sampleRate: 96_000, channels: 2, bitDepth: 24), qualityButton.title.contains("96 kHz STEREO") else { throw SounderError.message("Audio settings click did not update the project") }
        dialogAutomation = nil
        editor.undo(); guard qualityButton.title.contains("48 kHz STEREO · 24 bit") else { throw SounderError.message("Undo did not update the audio label") }
        editor.redo(); editor.dirty = false; refresh()
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        guard projectNameView.frame.width >= min(640, projectLabel.intrinsicContentSize.width) - 0.5 else { throw SounderError.message("Toolbar clips the committed project name despite available space") }
        print("PASS: clicking audio label edits rate/channels; Undo/Redo updates the label")
    }
    func textButton(_ title: String, size: CGFloat, action: Selector, cursor: NSCursor = .arrow) -> NSButton {
        let button = PointerButton(title: title, target: self, action: action)
        button.interactionCursor = cursor
        button.isBordered = false; button.bezelStyle = .inline
        button.font = .systemFont(ofSize: size, weight: .semibold); button.contentTintColor = .secondaryLabelColor
        button.setAccessibilityLabel(title); button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return button
    }
    @objc func renameProject() {
        guard !editor.busy else { return }
        projectLabel.isHidden = true
        projectNameField.begin(editor.projectName, commit: { [weak self] name in self?.editor.renameProject(name) },
                               end: { [weak self] in self?.projectLabel.isHidden = false; self?.projectNameView.updateSize() })
    }
    @objc func toggleTempo() { editor.toggleTempoMode() }
    @objc func changeMasterVolume(_ sender: TrackMixerSlider) {
        let value = (sender.doubleValue * 10).rounded() / 10
        if editor.setTrackMix(Project.masterID, volumeDB: value, checkpoint: !sender.trackingGesture || !sender.checkpointed) { sender.checkpointed = true }
    }
    @objc func toggleLoop() { editor.toggleLoop() }
    @objc func toggleMetronome() { editor.toggleMetronome() }
    @objc func editTempo() {
        if let bpm = TempoDialog(bpm: editor.project.tempo).runModal() { editor.setTempo(bpm) }
    }
    private func editPlaybackBuffer() {
        do { try editor.editPlaybackBuffer { PlaybackBufferDialog(frames: $0, sampleRate: editor.project.audioFormat.sampleRate).runModal() } }
        catch { editor.error(error) }
        performanceIndicators.refresh()
    }
    @objc func showAudioRouting() {
        if let audioRoutingWindow { audioRoutingWindow.show(); return }
        let panel = AudioRoutingWindow(editor: editor)
        audioRoutingWindow = panel
        panel.closed = { [weak self] in self?.audioRoutingWindow = nil }
        panel.show()
    }
    @objc func audioSettings() {
        guard !editor.busy else { return }
        let alert = CompactSettingsAlert(); alert.messageText = "Audio settings"
        alert.closeButtonResponseIndex = 1
        alert.icon = NSImage(size: .zero)
        let form = NSView(frame: NSRect(x: 0, y: 0, width: 350, height: 122))
        let rateLabel = NSTextField(labelWithString: "Sample rate"); rateLabel.frame = NSRect(x: 0, y: 90, width: 115, height: 22); form.addSubview(rateLabel)
        let rates = NSPopUpButton(frame: NSRect(x: 124, y: 86, width: 220, height: 28)); rates.setAccessibilityLabel("Sample rate")
        rates.addItems(withTitles: ProjectAudioFormat.supportedRates.map { ProjectAudioFormat(sampleRate: $0).rateLabel })
        rates.selectItem(at: ProjectAudioFormat.supportedRates.firstIndex(of: editor.project.audioFormat.sampleRate) ?? 1); form.addSubview(rates)
        let channelLabel = NSTextField(labelWithString: "Channels"); channelLabel.frame = NSRect(x: 0, y: 50, width: 115, height: 22); form.addSubview(channelLabel)
        let channels = NSPopUpButton(frame: NSRect(x: 124, y: 46, width: 220, height: 28)); channels.setAccessibilityLabel("Channels")
        channels.addItems(withTitles: ["Mono", "Stereo"]); channels.selectItem(at: editor.project.audioFormat.channels - 1); form.addSubview(channels)
        let depthLabel = NSTextField(labelWithString: "Bit depth"); depthLabel.frame = NSRect(x: 0, y: 10, width: 115, height: 22); form.addSubview(depthLabel)
        let depths = NSPopUpButton(frame: NSRect(x: 124, y: 6, width: 220, height: 28)); depths.setAccessibilityLabel("Bit depth")
        depths.addItems(withTitles: ["16 bit", "24 bit", "32 bit (Float)"])
        depths.selectItem(at: [16, 24, 32].firstIndex(of: editor.project.audioFormat.bitDepth) ?? 1); form.addSubview(depths)
        alert.accessoryView = form; alert.addButton(withTitle: "Apply"); alert.addButton(withTitle: "Cancel")
        guard showSettingsDialog(alert) == .alertFirstButtonReturn else { return }
        do { try editor.setAudioFormat(ProjectAudioFormat(sampleRate: ProjectAudioFormat.supportedRates[rates.indexOfSelectedItem], channels: channels.indexOfSelectedItem + 1, bitDepth: [16, 24, 32][depths.indexOfSelectedItem])) }
        catch { editor.error(error) }
    }
    private static let broomIcon: NSImage = {
        // AppKit's symbol set has no broom; draw a template with matching strokes.
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            NSColor.black.setStroke()
            let handle = NSBezierPath()
            handle.lineWidth = 1.6; handle.lineCapStyle = .round
            handle.move(to: NSPoint(x: 9, y: 9)); handle.line(to: NSPoint(x: 16, y: 16)); handle.stroke()
            let head = NSBezierPath()
            head.lineWidth = 1.2; head.lineJoinStyle = .round
            head.move(to: NSPoint(x: 7, y: 10)); head.line(to: NSPoint(x: 11, y: 6))
            head.line(to: NSPoint(x: 7, y: 1)); head.line(to: NSPoint(x: 1, y: 7)); head.close(); head.stroke()
            let bristles = NSBezierPath(); bristles.lineWidth = 1; bristles.lineCapStyle = .round
            for (start, end) in [(NSPoint(x: 3, y: 5), NSPoint(x: 7, y: 8)),
                                 (NSPoint(x: 5, y: 3), NSPoint(x: 9, y: 6))] {
                bristles.move(to: start); bristles.line(to: end)
            }
            bristles.stroke(); return true
        }
        image.isTemplate = true; return image
    }()
    func button(_ title: String, _ icon: String, _ selector: Selector) -> NSButton {
        let image = icon == "broom" ? Self.broomIcon : NSImage(systemSymbolName: icon, accessibilityDescription: title) ?? NSImage()
        let button = PointerButton(image: image, target: self, action: selector)
        button.bezelStyle = .texturedRounded; button.isBordered = false; button.contentTintColor = .labelColor; button.toolTip = title; button.setAccessibilityLabel(title)
        button.widthAnchor.constraint(equalToConstant: 32).isActive = true; button.heightAnchor.constraint(equalToConstant: 28).isActive = true; return button
    }
    func section(_ title: String, _ views: [NSView], headerControl: NSView? = nil) -> NSStackView {
        let stack = NSStackView(); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
        let label = NSTextField(labelWithString: title); label.font = .systemFont(ofSize: 9, weight: .semibold); label.textColor = .secondaryLabelColor
        stack.addArrangedSubview(headerControl ?? label); let row = NSStackView(views: views); row.spacing = 6; stack.addArrangedSubview(row); return stack
    }
    func add(_ view: NSView, to stack: NSStackView, height: CGFloat? = nil) {
        stack.addArrangedSubview(view); view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        if let height { view.heightAnchor.constraint(equalToConstant: height).isActive = true }
    }
    func refresh() {
        audioRoutingWindow?.refresh()
        fullRefreshCount += 1
        timeline.refresh()
        let muted = editor.fragmentsAreMuted(editor.selection)
        fragmentMuteButton.toolTip = muted ? "Unmute selected fragments" : "Mute selected fragments"
        fragmentMuteButton.setAccessibilityLabel(muted ? "Unmute selected fragments" : "Mute selected fragments")
        fragmentMuteButton.image = NSImage(systemSymbolName: muted ? "speaker.wave.2" : "speaker.slash", accessibilityDescription: muted ? "Unmute" : "Mute")
        let time = editor.cursor; timeLabel.stringValue = String(format: "%02d:%02d.%03d", Int(time) / 60, Int(time) % 60, Int(time * 1000) % 1000)
        timeLabel.isHidden = editor.project.tempoMode; bpmButton.isHidden = !editor.project.tempoMode
        metronomeButton.isHidden = !editor.project.tempoMode
        let showingBeatPosition = editor.isPlaying || editor.isRecording
        bpmButton.title = showingBeatPosition ? TempoGrid.positionLabel(time: time, bpm: editor.project.tempo) : (editor.project.tempo.rounded() == editor.project.tempo ? String(Int(editor.project.tempo)) : String(format: "%.1f", editor.project.tempo)) + " BPM"
        bpmButton.toolTip = showingBeatPosition ? "Current bar.beat · Click to edit tempo" : "Edit tempo (4/4)"
        bpmButton.setAccessibilityLabel(showingBeatPosition ? "Current bar and beat: \(bpmButton.title)" : "Tempo: \(bpmButton.title)")
        tempoButton.state = editor.project.tempoMode ? .on : .off
        metronomeButton.state = editor.project.metronomeEnabled ? .on : .off
        metronomeButton.image = NSImage(systemSymbolName: editor.project.metronomeEnabled ? "metronome.fill" : "metronome", accessibilityDescription: "Metronome")
        metronomeButton.contentTintColor = editor.project.metronomeEnabled ? .systemOrange : .secondaryLabelColor
        metronomeButton.toolTip = editor.project.metronomeEnabled ? "Metronome on" : "Metronome off"
        tempoButton.isEnabled = !editor.isExporting && !editor.isImporting && !editor.isOpening && !editor.requestingMic
        bpmButton.isEnabled = tempoButton.isEnabled; metronomeButton.isEnabled = tempoButton.isEnabled
        loopButton.state = editor.project.loopEnabled ? .on : .off
        loopButton.contentTintColor = editor.project.loopEnabled ? accent : .labelColor
        loopButton.toolTip = editor.project.loopEnabled ? "Loop on" : "Loop off"
        loopButton.isEnabled = editor.canToggleLoop
        playButton.image = NSImage(systemSymbolName: (editor.isPlaying || editor.isPreparingPlayback) ? "pause.fill" : "play.fill", accessibilityDescription: "Play / pause")
        playButton.isEnabled = !editor.isRecording && !editor.requestingMic && !editor.isExporting && !editor.isImporting && !editor.isOpening; recordButton.isEnabled = editor.canRecord
        editButtons.forEach { $0.isEnabled = !editor.busy }
        for name in ["open", "save"] {
            projectFileButtons[name]?.isEnabled = !editor.busy
        }
        projectFileButtons["reveal"]?.isEnabled = editor.projectURL != nil
        projectFileButtons["cleanup"]?.isEnabled = editor.projectURL != nil && !editor.busy
        exportButton.isEnabled = editor.canExport
        masterVolumeControl.configure(track: editor.project.masterTrack, meter: editor.displayedTrackMeter(editor.project.masterTrack),
                                      active: editor.isMeteringAudio, recording: false, enabled: editor.canAdjustTrackMix, showsPeaks: true)
        masterFXButton.configure(editor: editor, track: editor.project.masterTrack, color: accent)
        titlebarItems[NSToolbarItem.Identifier("export")]?.isEnabled = editor.canExport
        projectLabel.stringValue = editor.projectName
        projectNameView.isDocumentEdited = editor.dirty
        updateProjectNameWidth()
        projectNameView.updateSize()
        projectLabel.isEnabled = !editor.busy; qualityButton.isEnabled = !editor.busy
        titlebarItems[NSToolbarItem.Identifier("quality")]?.isEnabled = !editor.busy
        qualityButton.attributedTitle = NSAttributedString(string: editor.project.audioFormat.label, attributes: [
            .font: NSFont.systemFont(ofSize: 10, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor
        ])
        window.title = editor.projectName + " — Sounder"
        window.isDocumentEdited = editor.dirty
        synchronizeDisplayLink()
    }
    private func updateProjectNameWidth() {
        guard let projectNameView, let qualityButton else { return }
        // Keep long names scrollable inside the left titlebar group so the
        // centered master control and project file actions stay visible.
        let masterHalfWidth = (masterGroup?.fittingSize.width ?? 310) / 2
        projectNameView.maximumWidth = max(60, min(640, window.frame.width / 2 - masterHalfWidth - qualityButton.intrinsicContentSize.width - 140))
        projectNameView.updateSize()
    }
    func windowDidResize(_ notification: Notification) { updateProjectNameWidth(); timeline?.refresh() }
    func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame newFrame: NSRect) -> NSRect {
        window.screen?.visibleFrame ?? newFrame
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if editor.isInstallingPlugin { editor.pluginInstaller?.cancel(); return false }
        if editor.isExporting { editor.exporter?.cancel(); return false }
        if editor.isImporting { editor.importer?.cancel(); editor.mediaCleaner?.cancel(); return false }
        if editor.isOpening { editor.projectOpener?.cancel(); return false }
        if editor.isRecording { editor.stop() }
        closingConfirmed = editor.confirmDiscard()
        if closingConfirmed {
            editor.shutdownLivePlugins()
            if let panel = audioRoutingWindow { _ = panel.windowShouldClose(panel.window) }
            editor.stop(); editor.closePluginWindows(capture: false)
            for panel in Array(editor.effectsWindows.values) { panel.done() }
        }
        return closingConfirmed
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if editor.isInstallingPlugin { editor.pluginInstaller?.cancel(); return .terminateCancel }
        if editor.isExporting { editor.exporter?.cancel(); return .terminateCancel }
        if editor.isImporting { editor.importer?.cancel(); editor.mediaCleaner?.cancel(); return .terminateCancel }
        if editor.isOpening { editor.projectOpener?.cancel(); return .terminateCancel }
        if closingConfirmed { editor.shutdownLivePlugins(); return .terminateNow }
        if editor.isRecording { editor.stop() }
        if editor.confirmDiscard() { editor.shutdownLivePlugins(); return .terminateNow }
        return .terminateCancel
    }
    @objc func privacyPolicy() {
        if let url = Bundle.main.url(forResource: "PrivacyPolicy", withExtension: "html") { NSWorkspace.shared.open(url) }
    }
    func buildMenu() {
        let main = NSMenu(); NSApp.mainMenu = main
        func menu(_ title: String, _ items: [(String, Selector, String)]) {
            let root = NSMenuItem(); root.title = title; let submenu = NSMenu(title: title); root.submenu = submenu; main.addItem(root)
            for (title, action, key) in items { let item = NSMenuItem(title: title, action: action, keyEquivalent: key); item.target = self; submenu.addItem(item) }
        }
        menu("Sounder", [("About Sounder", #selector(about), ""), ("Privacy policy", #selector(privacyPolicy), ""), ("Audio settings", #selector(audioSettings), ""), ("Keyboard shortcuts", #selector(keyboardShortcuts), ""), ("Quit Sounder", #selector(quit), "q")])
        menu("File", [("Rename project", #selector(renameProject), ""), ("Open project", #selector(openProject), "o"), ("Save project", #selector(saveProject), "s"), ("Save project as", #selector(saveAs), ""), ("Export", #selector(exportAudio), "e")])
        if let file = main.items.last?.submenu,
           let openIndex = file.items.firstIndex(where: { $0.action == #selector(openProject) }) {
            let recent = NSMenuItem(title: "Open recent", action: nil, keyEquivalent: "")
            recent.submenu = recentProjectsMenu
            recentProjectsMenu.delegate = self
            file.insertItem(recent, at: openIndex + 1)
        }
        menu("Edit", [("Undo", #selector(undo), "z"), ("Redo", #selector(redo), "Z"), ("Select all", #selector(selectAll(_:)), "a"), ("Copy", #selector(copy(_:)), "c"), ("Paste", #selector(paste(_:)), "v")])
        menu("Fragments", [("Import audio", #selector(importAudio), "i"), ("Split at playhead", #selector(split), "s"), ("Trim to selection", #selector(trim), ""), ("Join fragments", #selector(join), "j"), ("Normalize", #selector(normalize), "n"), ("Mute fragments", #selector(muteFragments), "m"), ("Delete fragments", #selector(deleteClips), "\u{8}")])
        if let fragments = main.items.last?.submenu { fragments.items.filter { [#selector(split), #selector(normalize), #selector(muteFragments), #selector(deleteClips)].contains($0.action) }.forEach { $0.keyEquivalentModifierMask = [] } }
        menu("Track", [("Track effects", #selector(effects), "f"), ("Add track", #selector(addTrack), "t"), ("Add nested track", #selector(nest), ""), ("Move track to root", #selector(unparent), ""), ("Delete track", #selector(removeTrack), "")])
        menu("Transport", [("Play / pause", #selector(play), " "), ("Play from last start", #selector(restartPlayback), "\r"), ("Seek backward", #selector(seekBackward), "\u{f702}"), ("Seek forward", #selector(seekForward), "\u{f703}"), ("Go to start", #selector(seekToStart), "\u{f702}"), ("Go to end", #selector(seekToEnd), "\u{f703}"), ("Record", #selector(record), "r"), ("Loop", #selector(toggleLoop), "l"), ("Stop", #selector(stop), "\u{1b}")])
        if let transport = main.items.last?.submenu { transport.items.forEach { $0.keyEquivalentModifierMask = [#selector(seekToStart), #selector(seekToEnd), #selector(toggleLoop)].contains($0.action) ? [.command] : [] } }
        menu("View", [("Zoom in", #selector(zoomIn), "\u{f700}"), ("Zoom out", #selector(zoomOut), "\u{f701}")])
        if let view = main.items.last?.submenu { view.items.forEach { $0.keyEquivalentModifierMask = [] } }
        for item in shortcutMenuItems {
            guard let action = item.action else { continue }
            let id = NSStringFromSelector(action)
            if shortcutDefaults[id] == nil { shortcutDefaults[id] = (item.keyEquivalent, item.keyEquivalentModifierMask.rawValue) }
            if let saved = UserDefaults.standard.dictionary(forKey: "keyboardShortcuts")?[id] as? [String: Any],
               let key = saved["key"] as? String, let flags = saved["flags"] as? UInt {
                item.keyEquivalent = key; item.keyEquivalentModifierMask = NSEvent.ModifierFlags(rawValue: flags)
            }
        }
    }
    private lazy var shuttleShortcutMenu: NSMenu = {
        let menu = NSMenu(title: "Transport")
        for (title, action, key) in [("Shuttle backward", #selector(shuttleBackwardShortcut), "\u{f702}"), ("Shuttle forward", #selector(shuttleForwardShortcut), "\u{f703}")] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = [.shift]; menu.addItem(item)
        }
        return menu
    }()
    @objc private func shuttleBackwardShortcut() {}
    @objc private func shuttleForwardShortcut() {}
    private var shortcutDefaults: [String: (String, UInt)] = [:]
    private var shortcutMenuItems: [NSMenuItem] {
        (NSApp.mainMenu?.items ?? []).flatMap { $0.submenu?.items ?? [] }.filter { $0.action != nil && $0.action != #selector(about) } + shuttleShortcutMenu.items
    }
    @objc func keyboardShortcuts() {
        let alert = NSAlert()
        alert.messageText = "Keyboard shortcuts"
        alert.informativeText = "Click a shortcut and press new keys. Escape clears it."
        alert.addButton(withTitle: "Save"); alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Restore defaults")
        let items = shortcutMenuItems
        let stack = NSStackView(); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 6
        var controls: [ShortcutRecorder] = []
        for item in items {
            let label = NSTextField(labelWithString: item.menu!.title + " · " + item.title)
            label.frame.size.width = 300
            let control = ShortcutRecorder(frame: .zero)
            control.key = item.keyEquivalent.lowercased(); control.flags = item.keyEquivalentModifierMask
            if item.keyEquivalent != item.keyEquivalent.lowercased() { control.flags.insert(.shift) }
            control.refreshTitle(); control.widthAnchor.constraint(equalToConstant: 150).isActive = true
            let row = NSStackView(views: [label, control]); row.spacing = 12
            label.widthAnchor.constraint(equalToConstant: 300).isActive = true
            stack.addArrangedSubview(row); controls.append(control)
        }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 490, height: 440))
        scroll.hasVerticalScroller = true
        stack.frame = NSRect(x: 0, y: 0, width: 470, height: stack.fittingSize.height)
        scroll.documentView = stack; alert.accessoryView = scroll
        while true {
            let result = alert.runModal()
            controls.forEach { $0.stopRecording() }
            if result == .alertSecondButtonReturn { return }
            if result == .alertThirdButtonReturn {
                for (item, control) in zip(items, controls) {
                    let value = shortcutDefaults[NSStringFromSelector(item.action!)]!
                    control.key = value.0.lowercased(); control.flags = NSEvent.ModifierFlags(rawValue: value.1)
                    if value.0 != value.0.lowercased() { control.flags.insert(.shift) }
                    control.refreshTitle()
                }
                continue
            }
            var seen = Set<String>(); var duplicate = false
            for control in controls where !control.key.isEmpty {
                if !seen.insert("\(control.flags.rawValue):\(control.key)").inserted { duplicate = true }
            }
            if duplicate { alert.informativeText = "Each shortcut must be unique. Change or clear duplicate shortcuts."; continue }
            var saved: [String: [String: Any]] = [:]
            for (item, control) in zip(items, controls) {
                item.keyEquivalent = control.key; item.keyEquivalentModifierMask = control.flags
                saved[NSStringFromSelector(item.action!)] = ["key": control.key, "flags": control.flags.rawValue]
            }
            UserDefaults.standard.set(saved, forKey: "keyboardShortcuts"); return
        }
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === recentProjectsMenu else { return }
        menu.removeAllItems()
        for entry in editor.recentProjects.entries {
            let item = NSMenuItem(title: entry.name, action: #selector(openRecentProject(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = entry.url
            item.toolTip = entry.path
            menu.addItem(item)
        }
        if menu.items.isEmpty {
            let empty = NSMenuItem(title: "No recent projects", action: nil, keyEquivalent: "")
            empty.isEnabled = false; menu.addItem(empty)
        }
    }
    @objc private func openRecentProject(_ sender: NSMenuItem) {
        guard !editor.busy, NSApp.modalWindow == nil, let url = sender.representedObject as? URL,
              editor.confirmDiscard() else { return }
        do { try editor.startProjectOpen(from: url) }
        catch { editor.error(error) }
    }
    private var activeShuttleModifiers: NSEvent.ModifierFlags = []
    private var shuttleKey: UInt16?
    private var releasedShuttleKey: UInt16?
    @objc private func cancelShuttle() { shuttleKey = nil; releasedShuttleKey = nil; editor.endShuttle(resume: false) }
    @discardableResult func handleShuttleShortcut(_ event: NSEvent) -> Bool {
        if event.type == .flagsChanged {
            if let key = shuttleKey, !event.modifierFlags.intersection([.command, .shift, .option, .control]).isSuperset(of: activeShuttleModifiers) {
                releasedShuttleKey = key; shuttleKey = nil
                editor.releaseShuttle(); timeline.centerOnPlayhead()
            }
            return false
        }
        let key = ShortcutRecorder.letter(for: event.keyCode) ?? event.charactersIgnoringModifiers?.lowercased() ?? ""
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let binding = shuttleShortcutMenu.items.first { !$0.keyEquivalent.isEmpty && $0.keyEquivalent == key && $0.keyEquivalentModifierMask == flags }
        guard binding != nil || shuttleKey == event.keyCode || releasedShuttleKey == event.keyCode else { return false }
        if event.type == .keyUp {
            if releasedShuttleKey == event.keyCode { releasedShuttleKey = nil; return true }
            guard shuttleKey == event.keyCode else { return false }
            shuttleKey = nil; editor.releaseShuttle(); timeline.centerOnPlayhead(); return true
        }
        if event.type == .keyDown, releasedShuttleKey == event.keyCode {
            if event.isARepeat { return true }
            releasedShuttleKey = nil
        }
        guard event.type == .keyDown, isEditorShortcutEvent(event), NSApp.modalWindow == nil,
              !(editorShortcutResponder is NSTextView), !(editorShortcutResponder is TrackMixerSlider), timeline.canSelectRange,
              binding != nil else { return false }
        if !event.isARepeat || shuttleKey != event.keyCode {
            shuttleKey = event.keyCode; activeShuttleModifiers = flags
            timeline.beginShuttle(direction: binding?.action == #selector(shuttleBackwardShortcut) ? -1 : 1)
        }
        return true
    }
    @discardableResult func handlePhysicalShortcut(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, NSApp.modalWindow == nil,
              isEditorShortcutEvent(event), !(editorShortcutResponder is NSTextView) else { return false }
        let flags = event.modifierFlags.intersection([.command, .shift, .control, .option])

        let special: [UInt16: String] = [49: " ", 36: "\r", 76: "\r", 123: "\u{f702}", 124: "\u{f703}", 126: "\u{f700}", 125: "\u{f701}", 51: "\u{8}", 117: "\u{8}", 53: "\u{1b}"]
        guard let letter = ShortcutRecorder.letter(for: event.keyCode) ?? special[event.keyCode] ?? event.charactersIgnoringModifiers?.lowercased() else { return false }
        return dispatchEditorShortcut(letter, flags: flags)
    }
    private func isEditorShortcutEvent(_ event: NSEvent) -> Bool {
        event.window === window || (event.window as? PopupWindow)?.acceptsEditorShortcuts == true
    }
    private var editorKeyboardContext: Bool {
        NSApp.keyWindow == nil || NSApp.keyWindow === window || (NSApp.keyWindow as? PopupWindow)?.acceptsEditorShortcuts == true
    }
    private var editorShortcutResponder: NSResponder? {
        (NSApp.keyWindow as? PopupWindow)?.acceptsEditorShortcuts == true ? nil : window.firstResponder
    }
    @discardableResult func handlePopupShortcut(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, NSApp.modalWindow == nil,
              (event.window as? PopupWindow)?.acceptsEditorShortcuts == true else { return false }
        let keys: [UInt16: String] = [49: " ", 36: "\r", 76: "\r", 123: "\u{f702}", 124: "\u{f703}",
                                      126: "\u{f700}", 125: "\u{f701}", 51: "\u{8}", 117: "\u{8}", 53: "\u{1b}"]
        guard let key = keys[event.keyCode] else { return false }
        return dispatchEditorShortcut(key, flags: event.modifierFlags.intersection([.command, .shift, .control, .option]))
    }
    private func dispatchEditorShortcut(_ key: String, flags: NSEvent.ModifierFlags) -> Bool {
        for root in NSApp.mainMenu?.items ?? [] {
            for item in root.submenu?.items ?? [] where item.keyEquivalent.lowercased() == key {
                var modifiers = item.keyEquivalentModifierMask.intersection([.command, .shift, .control, .option])
                if item.keyEquivalent != item.keyEquivalent.lowercased() { modifiers.insert(.shift) }
                guard flags == modifiers, let action = item.action, validateMenuItem(item) else { continue }
                return NSApp.sendAction(action, to: item.target, from: item)
            }
        }
        return false
    }
    @objc func cleanProjectFolder() { finishNameEditing(); editor.cleanProjectMedia() }
    @objc func revealProjectFiles() {
        guard let url = editor.projectURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
    @objc func openProject() { editor.open() }
    private func finishNameEditing() { projectNameField.finish(commit: true); timeline.nameField.finish(commit: true) }
    @objc func saveProject() { guard !editor.busy else { return }; finishNameEditing(); _ = editor.save() }
    @objc func saveAs() { guard !editor.busy else { return }; finishNameEditing(); _ = editor.save(as: true) }
    @objc func importAudio() { editor.importAudio() }
    @objc func exportAudio() { editor.export() }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(toggleLoop) {
            menuItem.state = editor.project.loopEnabled ? .on : .off
            return editor.canToggleLoop && NSApp.modalWindow == nil && editorKeyboardContext
        }
        if [#selector(openProject), #selector(openRecentProject(_:)), #selector(saveProject), #selector(saveAs)].contains(menuItem.action) {
            return !editor.busy && NSApp.modalWindow == nil
        }
        if [#selector(selectAll(_:)), #selector(copy(_:)), #selector(paste(_:))].contains(menuItem.action) {
            if (NSApp.keyWindow ?? window)?.firstResponder is NSTextView { return true }
            if let rack = activeEffectsRack {
                if menuItem.action == #selector(selectAll(_:)) { return !rack.effects.isEmpty }
                if menuItem.action == #selector(copy(_:)) { return rack.canCopyEffects }
                return rack.canPasteEffects
            }
            guard NSApp.modalWindow == nil, editorKeyboardContext else { return false }
            if menuItem.action == #selector(selectAll(_:)) { return timeline.canSelectRange }
            if menuItem.action == #selector(copy(_:)) { return !editor.selection.isEmpty }
            return !editor.busy && NSPasteboard.general.data(forType: Editor.fragmentPasteboardType) != nil
        }
        if [#selector(split), #selector(trim), #selector(join), #selector(normalize), #selector(muteFragments), #selector(deleteClips)].contains(menuItem.action) {
            if menuItem.action == #selector(muteFragments) { menuItem.title = editor.fragmentsAreMuted(editor.selection) ? "Unmute fragments" : "Mute fragments" }
            return NSApp.modalWindow == nil && editorKeyboardContext && !(editorShortcutResponder is NSTextView) && !editor.busy
                && editor.project.tracks.contains { $0.clips.contains { editor.selection.contains($0.id) } }
        }
        if menuItem.action == #selector(exportAudio) { return editor.canExport }
        if editorShortcutResponder is TrackMixerSlider,
           [#selector(zoomIn), #selector(zoomOut), #selector(seekBackward), #selector(seekForward), #selector(seekToStart), #selector(seekToEnd)].contains(menuItem.action) { return false }
        if [#selector(zoomIn), #selector(zoomOut)].contains(menuItem.action) {
            return NSApp.modalWindow == nil && editorKeyboardContext && !(editorShortcutResponder is NSTextView)
        }
        if menuItem.action == #selector(record) {
            return editor.canRecord && NSApp.modalWindow == nil && editorKeyboardContext && !(editorShortcutResponder is NSTextView)
        }
        if [#selector(restartPlayback), #selector(play), #selector(seekBackward), #selector(seekForward), #selector(seekToStart), #selector(seekToEnd), #selector(stop), #selector(record), #selector(rewind)].contains(menuItem.action) {
            return NSApp.modalWindow == nil && editorKeyboardContext && !(editorShortcutResponder is NSTextView)
                && (!editor.isRecording || menuItem.action == #selector(restartPlayback) || menuItem.action == #selector(play))
                && !editor.requestingMic && !editor.isExporting && !editor.isImporting && !editor.isOpening
        }
        return true
    }
    private var activeEffectsRack: EffectsWindow? {
        guard NSApp.modalWindow == nil, let key = NSApp.keyWindow,
              (key as? PopupWindow)?.acceptsEditorShortcuts != true else { return nil }
        return editor.effectsWindows.values.first {
            $0.window === key || ($0.plugins.popover.isShown && $0.plugins.search.window === key)
        }
    }
    @objc func selectAll(_ sender: Any?) {
        if let input = (NSApp.keyWindow ?? window)?.firstResponder as? NSTextView { input.selectAll(sender) }
        else if let rack = activeEffectsRack { rack.table.selectAll(sender) }
        else if timeline.canSelectRange { editor.selectAllFragments() }
    }
    @objc func copy(_ sender: Any?) {
        if let input = (NSApp.keyWindow ?? window)?.firstResponder as? NSTextView { input.copy(sender) }
        else if let rack = activeEffectsRack { rack.copyEffects(sender) }
        else { editor.copyFragments() }
    }
    @objc func paste(_ sender: Any?) {
        if let rack = activeEffectsRack, rack.canPasteEffects { rack.pasteEffects(sender); return }
        if let input = (NSApp.keyWindow ?? window)?.firstResponder as? NSTextView { input.paste(sender) }
        else if activeEffectsRack == nil { editor.pasteFragments() }
    }
    @objc func seekToStart() { timeline.seekBoundary(end: false) }
    @objc func seekToEnd() { timeline.seekBoundary(end: true) }
    @objc func seekBackward() { timeline.movePlayhead(direction: -1) }
    @objc func seekForward() { timeline.movePlayhead(direction: 1) }
    @objc func restartPlayback() { editor.restartFromLastStart() }
    @objc func play() { editor.playPause() }
    @objc func stop() { if timeline.cancelFragmentResize() || timeline.cancelMarqueeSelection() { return }; if timeline.trackDrag != nil { timeline.cancelTrackDrag() } else { editor.stopAndReturnToStart(); timeline.centerOnPlayhead() } }
    @objc func record() { editor.record() }
    @objc func rewind() { if editor.isRecording { editor.stop() }; editor.seek(to: 0) }
    func editFragment(_ id: UUID) {
        guard !editor.busy, let clip = editor.project.tracks.flatMap(\.clips).first(where: { $0.id == id }) else { return }
        let dialog = FragmentSettingsDialog(clip: clip, store: editor.audio)
        var timer: Timer?
        if let automate = fragmentDialogAutomation {
            let action = Timer(timeInterval: 0.05, repeats: true) { tick in
                guard dialog.peak != nil else { return }; tick.invalidate(); automate(dialog)
            }
            timer = action; RunLoop.main.add(action, forMode: .common)
        }
        defer { timer?.invalidate() }
        if let settings = dialog.runModal(), let peak = dialog.peak {
            do { try editor.setFragmentSettings(id, settings: settings, peak: peak) } catch { editor.error(error) }
        }
    }
    @objc func muteFragments() { editor.toggleFragmentMute() }
    @objc func normalize() {
        guard !editor.busy else { return }
        guard !editor.selection.isEmpty else { editor.notifications.show("Select fragments to normalize", style: .hint); return }
        if let level = NormalizeDialog(level: editor.project.normalizationLevel).runModal() { editor.normalize(to: level) }
    }
    @objc func split() { editor.split() }
    @objc func trim() { editor.trim() }
    @objc func join() { editor.join() }
    @objc func deleteClips() { editor.deleteClips() }
    @objc func effects() { if let id = editor.selectedTrack { editor.showEffects(for: id) } }
    @objc func addTrack() { editor.addTrack() }
    @objc func nest() { editor.addTrack(nested: true) }
    @objc func removeTrack() { editor.removeTrack() }
    @objc func unparent() { if let id = editor.selectedTrack { editor.reparent(id, to: nil) } }
    @objc func undo() { if let input = (NSApp.keyWindow ?? window)?.firstResponder as? NSTextView { input.undoManager?.undo() } else { editor.undo() } }
    @objc func redo() { if let input = (NSApp.keyWindow ?? window)?.firstResponder as? NSTextView { input.undoManager?.redo() } else { editor.redo() } }
    @objc func zoomIn() { editor.zoom = min(500, editor.zoom * 1.4); refresh(); timeline.centerOnPlayhead() }
    @objc func zoomOut() { editor.zoom = max(timeline.minimumZoom, editor.zoom / 1.4); refresh(); timeline.centerOnPlayhead() }
    @objc func quit() { NSApp.terminate(nil) }
    @objc func about() { NSApp.orderFrontStandardAboutPanel(options: [.applicationName: "Sounder", .applicationVersion: "1.1.0", .credits: NSAttributedString(string: "Audio recorder & editor\nDzmitry Sharko")]) }
}

if let index = CommandLine.arguments.firstIndex(of: "--plugin-buffer-test"), index + 1 < CommandLine.arguments.count {
    do { setbuf(stdout, nil); try runPluginBufferBoundaryTests(path: CommandLine.arguments[index + 1]); exit(0) }
    catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
}
if CommandLine.arguments.contains("--recording-anchor-test") {
    do {
        setbuf(stdout, nil)
        try runRecordingOutputAnchorTests()
        try runRecordingSynchronizationTests()
        try runRecordedTrackAlignmentTests()
        exit(0)
    } catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
}
if CommandLine.arguments.contains("--buffer-regression-test") {
    do {
        setbuf(stdout, nil)
        try runRecordingPacketTimelineTests()
        try runPlaybackCoreTests()
        try runPlaybackTransitionTests()
        try runAtomicStopPositionTests()
        try runRecordingOutputAnchorTests()
        try runRecordedTrackAlignmentTests()
        try runBlockedBufferStopTests()
        try runPerformanceTests()
        try runRecordingSynchronizationTests()
        try runStopBufferTests()
        try runLiveEffectsTests()
        try runShuttleAudioTests()
        try runTransportPositionTests()
        try runPauseContinuityTests()
        try runLoopPlaybackTests()
        try runLoopRecordingTests()
        try runLiveRecordingTests()
        try runMultitrackRecordingTests()
        try runOverdubTests()
        print("All buffer regression tests passed")
        exit(0)
    } catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
}
if CommandLine.arguments.contains("--microphone-test") {
    do { try runMicrophoneSmokeTest(); exit(0) } catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
}
if CommandLine.arguments.contains("--stop-buffer-test") {
    do { setbuf(stdout, nil); try runStopBufferTests(); exit(0) }
    catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
}
if let index = CommandLine.arguments.firstIndex(of: "--fx-clipboard-test"), index + 1 < CommandLine.arguments.count {
    do { setbuf(stdout, nil); try runEffectsClipboardTest(path: CommandLine.arguments[index + 1]); exit(0) }
    catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
}
if let index = CommandLine.arguments.firstIndex(of: "--plugin-state-history-test"), index + 1 < CommandLine.arguments.count {
    do { setbuf(stdout, nil); try runPluginStateHistoryTest(path: CommandLine.arguments[index + 1]); exit(0) }
    catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
}
if let index = CommandLine.arguments.firstIndex(of: "--plugin-persistence-test"), index + 1 < CommandLine.arguments.count {
    do { setbuf(stdout, nil); try runPluginPersistenceTest(path: CommandLine.arguments[index + 1]); exit(0) }
    catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
}
if let index = CommandLine.arguments.firstIndex(of: "--live-effects-ownership-test"), index + 1 < CommandLine.arguments.count {
    do { setbuf(stdout, nil); try runLiveEffectsOwnershipTest(path: CommandLine.arguments[index + 1]); exit(0) }
    catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
}
if let index = CommandLine.arguments.firstIndex(of: "--live-plugin-test"), index + 1 < CommandLine.arguments.count {
    let reverbIndex = CommandLine.arguments.firstIndex(of: "--live-reverb-test")
    let reverb = reverbIndex.flatMap { $0 + 1 < CommandLine.arguments.count ? CommandLine.arguments[$0 + 1] : nil }
    do { setbuf(stdout, nil); try runLiveInstrumentTest(path: CommandLine.arguments[index + 1], reverb: reverb); exit(0) }
    catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
}
if let index = CommandLine.arguments.firstIndex(of: "--plugin-test"), index + 1 < CommandLine.arguments.count {
    do { try runPluginTest(path: CommandLine.arguments[index + 1], editorTest: CommandLine.arguments.contains("--editor-test")); exit(0) }
    catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
}
if let index = CommandLine.arguments.firstIndex(of: "--playback-test"), index + 1 < CommandLine.arguments.count {
    let referenceIndex = CommandLine.arguments.firstIndex(of: "--reference")
    let reference = referenceIndex.flatMap { $0 + 1 < CommandLine.arguments.count ? CommandLine.arguments[$0 + 1] : nil }
    do { try runPlaybackContinuityTest(path: CommandLine.arguments[index + 1], reference: reference); exit(0) }
    catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
}
if let index = CommandLine.arguments.firstIndex(of: "--export-parity-test"), index + 1 < CommandLine.arguments.count {
    do {
        setbuf(stdout, nil)
        try runExportParityTest(path: CommandLine.arguments[index + 1])
        exit(0)
    } catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
}
if CommandLine.arguments.contains("--multicore-test") {
    do { setbuf(stdout, nil); try runMulticoreTests(benchmark: !CommandLine.arguments.contains("--no-benchmark")); exit(0) }
    catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
}
if CommandLine.arguments.contains("--audio-import-test") {
    do { try runAudioImportTests(); exit(0) } catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
}
if let index = CommandLine.arguments.firstIndex(of: "--recording-clock-hardware-test"), index + 1 < CommandLine.arguments.count {
    do { try runRecordingClockHardwareTest(deviceName: CommandLine.arguments[index + 1]); exit(0) }
    catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
}
if CommandLine.arguments.contains("--plugin-install-test") {
    let archiveIndex = CommandLine.arguments.firstIndex(of: "--plugin-archives")
    let directory = archiveIndex.flatMap { $0 + 1 < CommandLine.arguments.count ? URL(fileURLWithPath: CommandLine.arguments[$0 + 1]) : nil }
    do { try runPluginInstallationTests(archives: directory); exit(0) } catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
}
if CommandLine.arguments.contains("--project-name-test") {
    do { try runProjectNameSaveTests(); exit(0) } catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
}
if CommandLine.arguments.contains("--media-cleanup-test") {
    do { try runProjectMediaCleanupTests(); exit(0) } catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
}
if CommandLine.arguments.contains("--distribution-test") {
    do { setbuf(stdout, nil); try runDistributionTests(); exit(0) }
    catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
}
if CommandLine.arguments.contains("--self-test") {
    do { try runAudioTests(); exit(0) } catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
}
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
