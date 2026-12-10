import AppKit
import NemuCore
import UniformTypeIdentifiers

// MARK: - Helpers

final class DropView: NSView {
    var onFile: ((URL) -> Void)?
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let str = sender.draggingPasteboard.string(forType: .fileURL),
              let url = URL(string: str) else { return false }
        onFile?(url)
        return true
    }
}

func label(_ text: String, size: CGFloat = 12, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> NSTextField {
    let l = NSTextField(labelWithString: text)
    l.font = .systemFont(ofSize: size, weight: weight)
    l.textColor = color
    l.lineBreakMode = .byTruncatingTail
    l.translatesAutoresizingMaskIntoConstraints = false
    return l
}

func button(_ title: String, target: AnyObject, action: Selector) -> NSButton {
    let b = NSButton(title: title, target: target, action: action)
    b.bezelStyle = .rounded
    b.translatesAutoresizingMaskIntoConstraints = false
    return b
}

// MARK: - Main controller

final class MainController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate, NSMenuDelegate, NSMenuItemValidation {
    let window: NSWindow
    private let split = NSSplitView()
    private let instanceTable = NSTableView()
    private let appsTable = NSTableView()
    private let nameLabel = label("No instance", size: 20, weight: .semibold)
    private let statusLabel = label("—", size: 11, color: .secondaryLabelColor)
    private let previewBox = NSView()
    private let preview = NSImageView()
    private var previewAspect: NSLayoutConstraint?
    private let hintLabel = label("Drag an APK here to install", size: 11, color: .tertiaryLabelColor)
    private lazy var bootButton = button("Boot", target: self, action: #selector(toggleBoot))
    private lazy var installButton = button("Install APK…", target: self, action: #selector(installAPK))
    private lazy var playerButton = button("Player", target: self, action: #selector(showPlayer))
    private lazy var forceStopButton: NSButton = {
        let b = button("Force Stop", target: self, action: #selector(forceStop))
        b.toolTip = "Kill without saving; discards the snapshot"
        b.isEnabled = false
        return b
    }()
    private lazy var logsButton = button("Logs", target: self, action: #selector(showLogs))
    private lazy var coldBootButton: NSButton = {
        let b = button("Cold Boot", target: self, action: #selector(coldBoot))
        b.toolTip = "Start without the saved snapshot"
        b.isEnabled = false
        return b
    }()
    private lazy var emptyTrashButton: NSButton = {
        let b = button("Empty Trash", target: self, action: #selector(emptyTrash))
        b.toolTip = "Permanently delete Nemu AVDs from the Trash"
        return b
    }()
    private lazy var trashButton: NSButton = {
        let b = button("Open Trash", target: self, action: #selector(openTrash))
        b.toolTip = "Show deleted AVDs in the Trash"
        return b
    }()
    private lazy var deleteButton = button("Delete", target: self, action: #selector(deleteInstance))
    private lazy var undoButton: NSButton = {
        let b = button("Undo", target: self, action: #selector(undoDelete))
        b.isHidden = true
        return b
    }()
    private lazy var spinner: NSProgressIndicator = {
        let indicator = NSProgressIndicator()
        indicator.style = .spinning
        indicator.controlSize = .small
        indicator.isDisplayedWhenStopped = false
        indicator.isHidden = true
        indicator.translatesAutoresizingMaskIntoConstraints = false
        indicator.widthAnchor.constraint(equalToConstant: 16).isActive = true
        indicator.heightAnchor.constraint(equalToConstant: 16).isActive = true
        return indicator
    }()

    private var selected: Instance?
    private var apps: [String] = []
    private let queue = DispatchQueue(label: "com.mmadwn.nemu.adb")
    private var previewBusy = false
    private var stoppingId: String?
    private var stopStartedAt: Date?
    private var lastTrash: Engine.TrashRecord?
    private var undoTimer: Timer?
    private var undoExpiresAt: Date?
    private var undoSeconds: TimeInterval {
        ProcessInfo.processInfo.environment["NEMU_UNDO_SECONDS"].flatMap(Double.init) ?? 60
    }
    private var stopPhase = "stopping"
    private var activeOp: String?
    private var opStartedAt: Date?
    private var opPhase = ""
    private var statusHoldUntil: Date?
    private let cancelLock = NSLock()
    private var stopCancelRequested = false
    private let deleteCancelLock = NSLock()
    private var deleteCancelRequested = false
    private var timer: Timer?
    private var tick = 0

    override init() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1020, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        super.init()
        window.title = "Nemu"
        window.center()
        window.delegate = self
        window.minSize = NSSize(width: 780, height: 520)
        buildUI()
    }

    // MARK: UI

    private func buildUI() {
        split.isVertical = true
        split.dividerStyle = .thin
        split.translatesAutoresizingMaskIntoConstraints = false

        let left = NSView()
        let right = DropView()
        right.onFile = { [weak self] url in self?.install(url) }

        split.addArrangedSubview(left)
        split.addArrangedSubview(right)

        // Left: instance list + actions
        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        instanceTable.headerView = nil
        instanceTable.addTableColumn(NSTableColumn(identifier: .init("name")))
        instanceTable.rowHeight = 44
        instanceTable.dataSource = self
        instanceTable.delegate = self
        instanceTable.doubleAction = #selector(toggleBoot)
        instanceTable.target = self
        scroll.documentView = instanceTable
        left.addSubview(scroll)

        let addButton = button("+", target: self, action: #selector(createInstance))
        addButton.widthAnchor.constraint(equalToConstant: 34).isActive = true
        let settingsButton = button("Settings…", target: self, action: #selector(editSettings))
        settingsButton.toolTip = "Hardware settings"
        settingsButton.setAccessibilityLabel("Hardware settings")
        addButton.setAccessibilityLabel("New instance")
        let leftButtons = NSStackView(views: [addButton, settingsButton, spinner, bootButton, deleteButton, undoButton])
        leftButtons.spacing = 6
        leftButtons.translatesAutoresizingMaskIntoConstraints = false
        left.addSubview(leftButtons)

        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: left.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: left.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: left.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: leftButtons.topAnchor, constant: -8),
            leftButtons.leadingAnchor.constraint(equalTo: left.leadingAnchor, constant: 10),
            leftButtons.trailingAnchor.constraint(lessThanOrEqualTo: left.trailingAnchor, constant: -10),
            leftButtons.bottomAnchor.constraint(equalTo: left.bottomAnchor, constant: -10),
        ])
        left.widthAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true
        left.widthAnchor.constraint(lessThanOrEqualToConstant: 340).isActive = true
        split.setHoldingPriority(NSLayoutConstraint.Priority(300), forSubviewAt: 0)

        // Right: header, preview, actions, apps
        preview.translatesAutoresizingMaskIntoConstraints = false
        preview.imageScaling = .scaleProportionallyUpOrDown
        preview.setContentHuggingPriority(.init(1), for: .horizontal)
        preview.setContentHuggingPriority(.init(1), for: .vertical)
        preview.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        preview.setContentCompressionResistancePriority(.init(1), for: .vertical)
        preview.wantsLayer = true
        preview.layer?.backgroundColor = NSColor.black.cgColor
        preview.layer?.cornerRadius = 8
        preview.layer?.masksToBounds = true
        previewBox.translatesAutoresizingMaskIntoConstraints = false
        previewBox.wantsLayer = true
        previewBox.layer?.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 1).cgColor
        previewBox.layer?.cornerRadius = 8
        previewBox.layer?.masksToBounds = true
        previewBox.addSubview(preview)

        let rightButtons = NSStackView(views: [installButton, playerButton, coldBootButton, forceStopButton, logsButton, trashButton, emptyTrashButton])
        rightButtons.spacing = 8
        rightButtons.translatesAutoresizingMaskIntoConstraints = false

        let appsScroll = NSScrollView()
        appsScroll.translatesAutoresizingMaskIntoConstraints = false
        appsScroll.hasVerticalScroller = true
        appsScroll.borderType = .bezelBorder
        appsTable.headerView = nil
        appsTable.addTableColumn(NSTableColumn(identifier: .init("app")))
        appsTable.rowHeight = 22
        appsTable.dataSource = self
        appsTable.delegate = self
        appsTable.doubleAction = #selector(launchSelectedApp)
        appsTable.target = self
        appsScroll.documentView = appsTable

        right.addSubview(nameLabel)
        right.addSubview(statusLabel)
        right.addSubview(previewBox)
        right.addSubview(rightButtons)
        right.addSubview(appsScroll)
        right.addSubview(hintLabel)

        NSLayoutConstraint.activate([
            nameLabel.topAnchor.constraint(equalTo: right.topAnchor, constant: 14),
            nameLabel.leadingAnchor.constraint(equalTo: right.leadingAnchor, constant: 16),
            nameLabel.trailingAnchor.constraint(equalTo: right.trailingAnchor, constant: -16),

            statusLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 2),
            statusLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            statusLabel.trailingAnchor.constraint(equalTo: nameLabel.trailingAnchor),

            previewBox.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 10),
            previewBox.centerXAnchor.constraint(equalTo: right.centerXAnchor),
            previewBox.leadingAnchor.constraint(greaterThanOrEqualTo: right.leadingAnchor, constant: 16),
            previewBox.trailingAnchor.constraint(lessThanOrEqualTo: right.trailingAnchor, constant: -16),
            previewBox.bottomAnchor.constraint(equalTo: rightButtons.topAnchor, constant: -10),

            preview.topAnchor.constraint(equalTo: previewBox.topAnchor),
            preview.leadingAnchor.constraint(equalTo: previewBox.leadingAnchor),
            preview.trailingAnchor.constraint(equalTo: previewBox.trailingAnchor),
            preview.bottomAnchor.constraint(equalTo: previewBox.bottomAnchor),

            rightButtons.leadingAnchor.constraint(equalTo: previewBox.leadingAnchor),
            rightButtons.bottomAnchor.constraint(equalTo: appsScroll.topAnchor, constant: -8),

            appsScroll.leadingAnchor.constraint(equalTo: previewBox.leadingAnchor),
            appsScroll.trailingAnchor.constraint(equalTo: previewBox.trailingAnchor),
            appsScroll.heightAnchor.constraint(equalToConstant: 150),
            appsScroll.bottomAnchor.constraint(equalTo: hintLabel.topAnchor, constant: -6),

            hintLabel.leadingAnchor.constraint(equalTo: previewBox.leadingAnchor),
            hintLabel.bottomAnchor.constraint(equalTo: right.bottomAnchor, constant: -8),
        ])

        let root = DropView()
        root.onFile = { [weak self] url in self?.install(url) }
        root.addSubview(split)
        NSLayoutConstraint.activate([
            split.topAnchor.constraint(equalTo: root.topAnchor),
            split.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            split.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        window.contentView = root
        split.setPosition(270, ofDividerAt: 0)
        DispatchQueue.main.async { [weak self] in
            self?.split.setPosition(270, ofDividerAt: 0)
        }

        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        refreshList()
    }

    // MARK: Table data

    private var instances: [Instance] { InstanceStore.shared.all }

    func numberOfRows(in tableView: NSTableView) -> Int {
        tableView === instanceTable ? instances.count : apps.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("cell")
        let cell = tableView.makeView(withIdentifier: id, owner: self) as? NSTableCellView ?? {
            let c = NSTableCellView()
            c.identifier = id
            let t = NSTextField(labelWithString: "")
            t.translatesAutoresizingMaskIntoConstraints = false
            t.lineBreakMode = .byTruncatingTail
            c.addSubview(t)
            c.textField = t
            NSLayoutConstraint.activate([
                t.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 10),
                t.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -6),
                t.centerYAnchor.constraint(equalTo: c.centerYAnchor),
            ])
            return c
        }()

        if tableView === instanceTable {
            let inst = instances[row]
            let state = inst.isRunning ? "●" : "○"
            cell.textField?.stringValue = "\(state)  \(inst.name)\n     \(inst.width)×\(inst.height) · \(inst.cores)c"
            cell.textField?.maximumNumberOfLines = 2
            cell.textField?.font = .systemFont(ofSize: 12)
        } else {
            cell.textField?.stringValue = apps[row]
            cell.textField?.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let tv = notification.object as? NSTableView, tv === instanceTable else { return }
        let row = instanceTable.selectedRow
        guard instances.indices.contains(row) else { return }
        select(instances[row])
    }

    // MARK: Actions

    private func updateColdButton() {
        let running = selected.map { Engine.refresh($0).isRunning } ?? false
        let idle = selected != nil && activeOp == nil && stoppingId == nil
        coldBootButton.isEnabled = idle && !running
        forceStopButton.isEnabled = idle && running
    }

    private func select(_ inst: Instance) {
        selected = inst
        nameLabel.stringValue = inst.name
        previewAspect?.isActive = false
        let aspect = previewBox.widthAnchor.constraint(
            equalTo: previewBox.heightAnchor,
            multiplier: CGFloat(inst.width) / CGFloat(max(inst.height, 1))
        )
        aspect.priority = NSLayoutConstraint.Priority(999)
        aspect.isActive = true
        previewAspect = aspect
        if stoppingId != inst.id {
            bootButton.title = inst.isRunning ? "Stop" : "Boot"
        }
        updateColdButton()
        apps = []
        appsTable.reloadData()
        preview.image = nil
        if !inst.isRunning {
            statusLabel.stringValue = "stopped"
            return
        }
        refreshAppsIfBooted(inst)
        refreshPreview(inst)
    }

    @objc private func refreshList() {
        instanceTable.reloadData()
        if selected == nil, let first = instances.first {
            instanceTable.selectRowIndexes([0], byExtendingSelection: false)
            select(first)
        }
    }

    @objc private func createInstance() {
        let count = instances.count + 1
        do {
            let inst = try Engine.create(name: "Instance \(count)")
            refreshList()
            if let row = instances.firstIndex(where: { $0.id == inst.id }) {
                instanceTable.selectRowIndexes([row], byExtendingSelection: false)
                select(inst)
            }
        } catch {
            alert("Could not create instance", error.localizedDescription)
        }
    }

    @objc private func presetChanged(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem - 1
        guard index >= 0, index < ResolutionPreset.all.count, settingsFields.count == 5 else {
            return
        }
        let preset = ResolutionPreset.all[index]
        settingsFields[2].stringValue = String(preset.width)
        settingsFields[3].stringValue = String(preset.height)
        settingsFields[4].stringValue = String(preset.dpi)
    }

    @objc func editSettings() {
        guard let inst = selected else { return }
        if inst.isRunning {
            alert("Instance is running", "Stop \(inst.name) before changing hardware settings.")
            return
        }
        func field(_ value: Int) -> NSTextField {
            let f = NSTextField(string: String(value))
            f.alignment = .right
            f.widthAnchor.constraint(equalToConstant: 90).isActive = true
            return f
        }
        let coresField = field(inst.cores)
        let ramField = field(inst.memoryMB)
        let widthField = field(inst.width)
        let heightField = field(inst.height)
        let dpiField = field(inst.dpi)
        settingsFields = [coresField, ramField, widthField, heightField, dpiField]
        defer { settingsFields = [] }

        let presetPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        presetPopup.addItem(withTitle: "Custom")
        for preset in ResolutionPreset.all {
            presetPopup.addItem(withTitle: preset.label)
        }
        if let index = ResolutionPreset.all.firstIndex(where: {
            $0.width == inst.width && $0.height == inst.height && $0.dpi == inst.dpi
        }) {
            presetPopup.selectItem(at: index + 1)
        } else {
            presetPopup.selectItem(at: 0)
        }
        presetPopup.target = self
        presetPopup.action = #selector(presetChanged(_:))

        let grid = NSGridView(views: [
            [NSTextField(labelWithString: "Preset"), presetPopup],
            [NSTextField(labelWithString: "Cores"), coresField],
            [NSTextField(labelWithString: "RAM (MB)"), ramField],
            [NSTextField(labelWithString: "Width"), widthField],
            [NSTextField(labelWithString: "Height"), heightField],
            [NSTextField(labelWithString: "DPI"), dpiField],
        ])
        grid.rowSpacing = 6
        grid.columnSpacing = 12
        grid.frame = NSRect(x: 0, y: 0, width: 260, height: 170)

        let dialog = NSAlert()
        dialog.messageText = "\(inst.name) hardware"
        dialog.informativeText = "Changes apply on the next boot and reset the saved snapshot."
        dialog.accessoryView = grid
        dialog.addButton(withTitle: "Apply")
        dialog.addButton(withTitle: "Cancel")
        guard dialog.runModal() == .alertFirstButtonReturn else { return }
        do {
            let updated = try Engine.updateSettings(
                inst,
                cores: Int(coresField.stringValue),
                memoryMB: Int(ramField.stringValue),
                width: Int(widthField.stringValue),
                height: Int(heightField.stringValue),
                dpi: Int(dpiField.stringValue))
            refreshList()
            if let row = instances.firstIndex(where: { $0.id == updated.id }) {
                instanceTable.selectRowIndexes([row], byExtendingSelection: false)
                select(updated)
            }
        } catch {
            alert("Could not update settings", error.localizedDescription)
        }
    }

    private func startSpinner() {
        spinner.isHidden = false
        spinner.startAnimation(nil)
    }

    private func stopSpinner() {
        spinner.stopAnimation(nil)
        spinner.isHidden = true
    }

    private func uiDebug(_ text: String) {
        guard ProcessInfo.processInfo.environment["NEMU_UI_DEBUG"] != nil else { return }
        FileHandle.standardError.write((text + "\n").data(using: .utf8)!)
    }

    private func setStatus(_ text: String, hold: TimeInterval = 0) {
        statusLabel.stringValue = text
        statusHoldUntil = hold > 0 ? Date().addingTimeInterval(hold) : nil
    }

    private func startOperation(_ name: String) {
        activeOp = name
        opStartedAt = Date()
        opPhase = name
        bootButton.isEnabled = false
        installButton.isEnabled = false
        deleteButton.isEnabled = false
        undoButton.isEnabled = false
        coldBootButton.isEnabled = false
        forceStopButton.isEnabled = false
        startSpinner()
        statusLabel.stringValue = name
    }

    private func finishOperation() {
        activeOp = nil
        stopSpinner()
        bootButton.isEnabled = true
        installButton.isEnabled = true
        deleteButton.isEnabled = true
        undoButton.isEnabled = lastTrash != nil
        updateColdButton()
    }

    private func clearUndo() {
        undoTimer?.invalidate()
        undoTimer = nil
        undoExpiresAt = nil
        lastTrash = nil
        undoButton.isHidden = true
        undoButton.isEnabled = false
    }

    private func tickUndo() {
        guard let record = lastTrash, let expires = undoExpiresAt else { return }
        let remaining = Int(expires.timeIntervalSinceNow.rounded(.up))
        if remaining <= 0 {
            clearUndo()
            return
        }
        undoButton.toolTip = "Restore \(record.instance.name) from the Trash · \(remaining) s"
    }

    private func requestStopCancel() {
        cancelLock.lock()
        stopCancelRequested = true
        cancelLock.unlock()
    }

    private func shouldCancelStop() -> Bool {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        return stopCancelRequested
    }

    private func requestDeleteCancel() {
        deleteCancelLock.lock()
        deleteCancelRequested = true
        deleteCancelLock.unlock()
    }

    private func shouldCancelDelete() -> Bool {
        deleteCancelLock.lock()
        defer { deleteCancelLock.unlock() }
        return deleteCancelRequested
    }

    private func startStop(_ inst: Instance, discard: Bool = false) {
        uiDebug("startStop \(inst.name) discard=\(discard)")
        cancelLock.lock()
        stopCancelRequested = false
        cancelLock.unlock()
        stoppingId = inst.id
        stopStartedAt = Date()
        stopPhase = "stopping"
        bootButton.isEnabled = true
        bootButton.title = "Cancel"
        bootButton.toolTip = "Cancel the shutdown and discard the snapshot"
        statusLabel.stringValue = "stopping"
        startSpinner()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            Engine.stop(inst, progress: { phase in
                DispatchQueue.main.async {
                    guard let self, self.stoppingId == inst.id else { return }
                    self.stopPhase = phase
                }
            }, discardState: discard, shouldCancel: { [weak self] in
                self?.shouldCancelStop() ?? false
            })
            DispatchQueue.main.async {
                guard let self else { return }
                self.stoppingId = nil
                self.stopStartedAt = nil
                self.stopSpinner()
                self.bootButton.isEnabled = true
                self.bootButton.title = "Boot"
                self.bootButton.toolTip = nil
                self.setStatus(discard ? "force stopped" : "stopped", hold: discard ? 3 : 0)
                self.refreshList()
                if let live = InstanceStore.shared.get(inst.id) {
                    self.select(live)
                    if !discard { self.statusLabel.stringValue = "stopped" }
                }
            }
        }
    }

    @objc private func toggleBoot() {
        uiDebug("toggleBoot selected=\(selected?.name ?? "nil") stopping=\(stoppingId ?? "nil")")
        guard let selected else { return }
        let inst = Engine.refresh(selected)
        if let op = activeOp, op.hasPrefix("deleting ") {
            requestDeleteCancel()
            statusLabel.stringValue = "cancelling…"
            bootButton.isEnabled = false
            bootButton.title = "Cancelling…"
            return
        }
        if stoppingId != nil {
            requestStopCancel()
            statusLabel.stringValue = "cancelling…"
            bootButton.isEnabled = false
            bootButton.title = "Cancelling…"
            return
        }
        if activeOp != nil { return }
        if inst.isRunning {
            startStop(inst)
            return
        }
        boot(inst, cold: false)
    }

    @objc func renameInstance() {
        guard let inst = selected else { return }
        let box = NSAlert()
        box.messageText = "Rename \(inst.name)"
        box.informativeText = "Only the display name changes; the AVD keeps its internal name."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = inst.name
        box.accessoryView = field
        box.window.initialFirstResponder = field
        box.addButton(withTitle: "Rename")
        box.addButton(withTitle: "Cancel")
        guard box.runModal() == .alertFirstButtonReturn else { return }
        do {
            let updated = try Engine.rename(inst, to: field.stringValue)
            uiDebug("rename \(inst.name) -> \(updated.name)")
            refreshList()
            if let live = InstanceStore.shared.get(updated.id) { select(live) }
            setStatus("renamed to \(updated.name)", hold: 4)
        } catch {
            alert("Rename failed", error.localizedDescription)
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let selected else { return }
        let inst = Engine.refresh(selected)
        if menu.title == "Delete Snapshot" {
            let infos = Engine.snapshotInfos(inst)
            let usable = inst.isRunning && activeOp == nil && stoppingId == nil
            if infos.isEmpty {
                let none = NSMenuItem(title: "No saved snapshots", action: nil, keyEquivalent: "")
                none.isEnabled = false
                menu.addItem(none)
            } else {
                for info in infos {
                    let item = NSMenuItem(title: info.label,
                                          action: #selector(deleteSnapshot(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = info.name
                    item.isEnabled = usable
                    menu.addItem(item)
                }
            }
            return
        }
        let usable = activeOp == nil && stoppingId == nil && !inst.isRunning
        let cold = NSMenuItem(title: "Cold Boot (ignore snapshots)",
                              action: #selector(bootFromSnapshot(_:)), keyEquivalent: "")
        cold.target = self
        cold.isEnabled = usable
        menu.addItem(cold)
        let infos = Engine.snapshotInfos(inst)
        if infos.isEmpty {
            let none = NSMenuItem(title: "No saved snapshots", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        } else {
            menu.addItem(.separator())
            for info in infos {
                let item = NSMenuItem(title: info.label,
                                      action: #selector(bootFromSnapshot(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = info.name
                item.isEnabled = usable
                menu.addItem(item)
            }
        }
    }

    @objc func deleteSnapshot(_ sender: NSMenuItem) {
        guard let selected, let name = sender.representedObject as? String else { return }
        let inst = Engine.refresh(selected)
        let box = NSAlert()
        box.messageText = "Delete snapshot \(name)?"
        box.informativeText = "Its saved state is removed permanently."
        box.addButton(withTitle: "Delete")
        box.addButton(withTitle: "Cancel")
        guard box.runModal() == .alertFirstButtonReturn else { return }
        uiDebug("deleteSnapshot \(name)")
        startOperation("deleting snapshot")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try Engine.deleteSnapshot(inst, name: name) { phase in
                DispatchQueue.main.async {
                    guard let self, self.activeOp == "deleting snapshot" else { return }
                    self.opPhase = phase
                }
            } }
            DispatchQueue.main.async {
                guard let self else { return }
                self.finishOperation()
                switch result {
                case .success:
                    self.setStatus("deleted snapshot \(name)", hold: 4)
                case .failure(let error):
                    self.alert("Delete snapshot failed", error.localizedDescription)
                }
            }
        }
    }

    @objc func saveSnapshotAs() {
        guard let inst = selected else { return }
        let live = Engine.refresh(inst)
        guard live.isRunning, activeOp == nil, stoppingId == nil else { return }
        let box = NSAlert()
        box.messageText = "Save snapshot of \(live.name)"
        box.informativeText = "Saves the running guest under a name you can boot from later."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "snapshot name"
        box.accessoryView = field
        box.window.initialFirstResponder = field
        box.addButton(withTitle: "Save")
        box.addButton(withTitle: "Cancel")
        guard box.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue
        uiDebug("saveSnapshot \(live.name) as \(name)")
        startOperation("saving snapshot")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try Engine.saveSnapshot(live, name: name) { phase in
                DispatchQueue.main.async {
                    guard let self, self.activeOp == "saving snapshot" else { return }
                    self.opPhase = phase
                }
            } }
            DispatchQueue.main.async {
                guard let self else { return }
                self.finishOperation()
                switch result {
                case .success:
                    self.setStatus("saved snapshot \(name)", hold: 4)
                case .failure(let error):
                    self.alert("Snapshot failed", error.localizedDescription)
                }
            }
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(saveSnapshotAs) {
            let running = selected.map { Engine.refresh($0).isRunning } ?? false
            return running && activeOp == nil && stoppingId == nil
        }
        return true
    }

    @objc func bootFromSnapshot(_ sender: NSMenuItem) {
        guard let selected else { return }
        let inst = Engine.refresh(selected)
        guard activeOp == nil, stoppingId == nil, !inst.isRunning else { return }
        if let name = sender.representedObject as? String {
            uiDebug("boot snapshot \(name) for \(inst.name)")
            boot(inst, cold: false, snapshot: name)
        } else {
            uiDebug("boot cold for \(inst.name)")
            boot(inst, cold: true)
        }
    }

    @objc func showLogs() {
        guard let inst = selected else { return }
        if let logWindow {
            logWindow.update(instance: inst)
            logWindow.showWindow(nil)
            logWindow.window?.makeKeyAndOrderFront(nil)
            return
        }
        let controller = LogWindowController(instance: inst)
        controller.onClose = { [weak self] in self?.logWindow = nil }
        logWindow = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    @objc func togglePlayerFullscreen() {
        let player = players.values.first { $0.window?.isKeyWindow == true } ?? players.values.first
        player?.toggleFullscreen()
    }

    @objc private func forceStop() {
        guard let inst = selected else { return }
        let live = Engine.refresh(inst)
        guard live.isRunning, activeOp == nil, stoppingId == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Force stop \(live.name)?"
        alert.informativeText = "The engine is killed without saving; the snapshot is discarded."
        alert.addButton(withTitle: "Force Stop")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        uiDebug("forceStop \(live.name)")
        startStop(live, discard: true)
    }

    @objc private func coldBoot() {
        guard let selected else { return }
        let inst = Engine.refresh(selected)
        guard activeOp == nil, stoppingId == nil, !inst.isRunning else { return }
        uiDebug("coldBoot \(inst.name)")
        boot(inst, cold: true)
    }

    private func boot(_ inst: Instance, cold: Bool, snapshot: String? = nil) {
        do {
            startSpinner()
            _ = try Engine.boot(inst, cold: cold, snapshot: snapshot)
            bootButton.title = "Stop"
            if cold {
                statusLabel.stringValue = "cold booting…"
            } else if let snapshot {
                statusLabel.stringValue = "booting from \(snapshot)…"
            } else {
                statusLabel.stringValue = "booting…"
            }
            updateColdButton()
            let adbSerial = inst.serial
            queue.async {
                let adb = Adb(serial: adbSerial)
                let ok = adb?.waitForBootBlocking(timeout: 240) ?? false
                DispatchQueue.main.async {
                    self.stopSpinner()
                    self.statusLabel.stringValue = ok ? "running · \(inst.serial)" : "boot timeout"
                    self.refreshAppsIfBooted(inst)
                    self.refreshPreview(inst)
                    self.updateColdButton()
                }
            }
        } catch {
            stopSpinner()
            alert("Boot failed", error.localizedDescription)
            updateColdButton()
        }
    }

    @objc private func deleteInstance() {
        guard let inst = selected else { return }
        let alert = NSAlert()
        alert.messageText = "Delete \(inst.name)?"
        alert.informativeText = "Its disk moves to the Trash, and Undo restores it for a minute."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            guard activeOp == nil, stoppingId == nil else { return }
            uiDebug("delete \(inst.name)")
            clearUndo()
            startOperation("deleting \(inst.name)")
            deleteCancelLock.lock()
            deleteCancelRequested = false
            deleteCancelLock.unlock()
            bootButton.isEnabled = true
            bootButton.title = "Cancel"
            bootButton.toolTip = "Cancel before the files are removed"
            let name = inst.name
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let deleted = (try? Engine.delete(inst, progress: { phase in
                    DispatchQueue.main.async {
                        guard let self, self.activeOp == "deleting \(name)" else { return }
                        self.opPhase = phase
                        if phase == "moving to Trash" || phase == "deleted" {
                            self.bootButton.isEnabled = false
                            self.bootButton.title = "Deleting…"
                            self.bootButton.toolTip = nil
                        }
                    }
                }, shouldCancel: { [weak self] in
                    self?.shouldCancelDelete() ?? false
                }))
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.finishOperation()
                    self.bootButton.toolTip = nil
                    if let record = deleted {
                        self.lastTrash = record
                        self.undoButton.isHidden = false
                        self.undoButton.isEnabled = true
                        self.undoExpiresAt = Date().addingTimeInterval(self.undoSeconds)
                        self.undoButton.toolTip = "Restore \(name) from the Trash · \(Int(self.undoSeconds)) s"
                        self.undoTimer?.invalidate()
                        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                            self?.tickUndo()
                        }
                        self.undoTimer = timer
                        RunLoop.main.add(timer, forMode: .common)
                        self.selected = nil
                        self.nameLabel.stringValue = "No instance"
                        self.setStatus("deleted \(name)", hold: 4)
                        self.preview.image = nil
                        self.apps = []
                        self.appsTable.reloadData()
                        self.refreshList()
                    } else {
                        self.refreshList()
                        if let live = InstanceStore.shared.get(inst.id) {
                            self.select(live)
                        }
                        self.setStatus("delete cancelled", hold: 4)
                    }
                }
            }
        }
    }

    @objc private func emptyTrash() {
        let alert = NSAlert()
        alert.messageText = "Empty Nemu items from the Trash?"
        alert.informativeText = "Deleted AVDs are removed permanently. Other files in the Trash are kept."
        alert.addButton(withTitle: "Empty")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard activeOp == nil, stoppingId == nil else { return }
        statusLabel.stringValue = "emptying Trash…"
        emptyTrashButton.isEnabled = false
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try Engine.emptyTrash() }
            DispatchQueue.main.async {
                guard let self else { return }
                self.emptyTrashButton.isEnabled = true
                switch result {
                case .success(let count):
                    self.clearUndo()
                    self.setStatus(count == 0 ? "nothing to empty in the Trash"
                                              : "emptied \(count) Nemu items", hold: 4)
                case .failure:
                    self.setStatus("cannot read the Trash", hold: 4)
                }
            }
        }
    }

    @objc private func openTrash() {
        let fm = FileManager.default
        NSWorkspace.shared.open(fm.homeDirectoryForCurrentUser.appendingPathComponent(".Trash"))
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder")
            .first?.activate(options: [])
    }

    @objc private func undoDelete() {
        guard let record = lastTrash, activeOp == nil, stoppingId == nil else { return }
        uiDebug("undo delete \(record.instance.name)")
        statusLabel.stringValue = "restoring…"
        undoButton.isEnabled = false
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let restored = (try? Engine.restore(record)) ?? false
            DispatchQueue.main.async {
                guard let self else { return }
                if restored {
                    self.clearUndo()
                    self.refreshList()
                    if let live = InstanceStore.shared.get(record.instance.id) {
                        self.select(live)
                    }
                    self.setStatus("restored \(record.instance.name)", hold: 4)
                } else {
                    self.undoButton.isEnabled = true
                    self.setStatus("restore failed: instance already exists", hold: 4)
                }
            }
        }
    }

    @objc private func installAPK() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "apk") ?? .data]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { install(url) }
    }

    private func install(_ url: URL) {
        guard let inst = selected, let adb = Engine.adb(inst) else {
            alert("No instance", "Select an instance first.")
            return
        }
        guard url.pathExtension.lowercased() == "apk" else {
            alert("Not an APK", url.lastPathComponent)
            return
        }
        guard activeOp == nil, stoppingId == nil else { return }
        uiDebug("install \(url.lastPathComponent)")
        startOperation("installing \(url.lastPathComponent)")
        queue.async {
            let result = (try? adb.install(apk: url))?.combined ?? "install failed"
            DispatchQueue.main.async {
                self.finishOperation()
                let text = result.contains("Success")
                    ? "installed \(url.lastPathComponent)"
                    : result.trimmingCharacters(in: .whitespacesAndNewlines)
                self.setStatus(text, hold: 4)
                self.refreshAppsIfBooted(inst)
            }
        }
    }

    @objc private func launchSelectedApp() {
        guard let inst = selected, let adb = Engine.adb(inst) else { return }
        let row = appsTable.clickedRow
        guard apps.indices.contains(row) else { return }
        let pkg = apps[row]
        queue.async {
            _ = try? adb.launch(package: pkg)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.refreshPreview(inst) }
        }
    }

    private var players: [String: PlayerWindowController] = [:]
    private var logWindow: LogWindowController?
    private var settingsFields: [NSTextField] = []

    @objc private func showPlayer() {
        guard let inst = selected else {
            alert("No instance", "Select an instance first.")
            return
        }
        openPlayer(inst)
    }

    func openPlayer(_ inst: Instance) {
        let inst = Engine.refresh(inst)
        guard inst.isRunning else {
            alert("Not running", "Boot \(inst.name) first.")
            return
        }
        if let existing = players[inst.id] {
            existing.show()
            return
        }
        let player = PlayerWindowController(instance: inst)
        player.onClose = { [weak self] in self?.players.removeValue(forKey: inst.id) }
        players[inst.id] = player
        player.show()
    }

    // MARK: Refresh

    private func refresh() {
        tick += 1
        updateColdButton()
        if tick % 5 == 0 { instanceTable.reloadData() }
        guard let inst = selected else { return }
        if activeOp != nil {
            let elapsed = Int(Date().timeIntervalSince(opStartedAt ?? Date()))
            statusLabel.stringValue = "\(opPhase) · \(elapsed)s"
            return
        }
        if stoppingId == inst.id {
            let elapsed = Int(Date().timeIntervalSince(stopStartedAt ?? Date()))
            statusLabel.stringValue = "\(stopPhase) · \(elapsed)s"
            return
        }
        var live = Engine.refresh(InstanceStore.shared.get(inst.id) ?? inst)
        if live.isRunning != inst.isRunning { bootButton.title = live.isRunning ? "Stop" : "Boot" }
        if live.isRunning && tick % 3 == 0 { refreshPreview(live) }
        if live.isRunning && tick % 15 == 0 { refreshAppsIfBooted(live) }
    }

    private func refreshAppsIfBooted(_ inst: Instance) {
        guard inst.isRunning, let adb = Engine.adb(inst) else { return }
        queue.async {
            guard adb.isBooted() else { return }
            let pkgs = (try? adb.thirdPartyPackages()) ?? []
            DispatchQueue.main.async {
                self.apps = pkgs
                self.appsTable.reloadData()
                if self.statusHoldUntil.map({ Date() < $0 }) != true {
                    self.statusLabel.stringValue = "running · \(inst.serial) · \(pkgs.count) apps"
                }
            }
        }
    }

    private func refreshPreview(_ inst: Instance) {
        guard inst.isRunning, !previewBusy, let adb = Engine.adb(inst) else { return }
        previewBusy = true
        queue.async {
            let data = try? adb.screenshotPNG()
            DispatchQueue.main.async {
                if let data, let image = NSImage(data: data) {
                    self.preview.image = image
                    if self.statusHoldUntil.map({ Date() < $0 }) != true {
                        self.statusLabel.stringValue = "running · \(inst.serial) · \(inst.width)×\(inst.height)"
                    }
                }
                self.previewBusy = false
            }
        }
    }

    var hasPendingUndo: Bool { lastTrash != nil }

    private func alert(_ title: String, _ message: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = message
        a.runModal()
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    var controller: MainController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        controller = MainController()
        buildMenu()
        if let menu = NSApp.mainMenu?.item(withTitle: "Instance")?.submenu,
           let item = menu.item(withTitle: "Hardware Settings…") {
            item.target = controller
        }
        if let menu = NSApp.mainMenu?.item(withTitle: "Instance")?.submenu,
           let item = menu.item(withTitle: "Rename…") {
            item.target = controller
        }
        if let menu = NSApp.mainMenu?.item(withTitle: "Instance")?.submenu,
           let item = menu.item(withTitle: "Show Log") {
            item.target = controller
        }
        if let menu = NSApp.mainMenu?.item(withTitle: "Instance")?.submenu,
           let item = menu.item(withTitle: "Save Snapshot As…") {
            item.target = controller
        }
        if let menu = NSApp.mainMenu?.item(withTitle: "View")?.submenu,
           let item = menu.item(withTitle: "Toggle Fullscreen") {
            item.target = controller
        }
        controller?.window.makeKeyAndOrderFront(nil)
        controller?.window.setContentSize(NSSize(width: 1020, height: 700))
        NSApp.activate(ignoringOtherApps: true)

        if let idx = CommandLine.arguments.firstIndex(of: "--player"),
           idx + 1 < CommandLine.arguments.count,
           let inst = InstanceStore.shared.get(CommandLine.arguments[idx + 1]) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.controller?.openPlayer(inst)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard controller?.hasPendingUndo == true else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Quit Nemu?"
        alert.informativeText = "Deleted AVDs in the Trash are removed permanently when Nemu quits."
        alert.addButton(withTitle: "Quit and Empty")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Quitting is the last chance to reclaim deleted AVDs, so drop only the
        // Nemu-owned Trash entries; other Trash files stay.
        if let removed = try? Engine.emptyTrash() {
            FileHandle.standardError.write(
                "emptied \(removed) Nemu items from the Trash on quit\n".data(using: .utf8)!)
        }
    }

    private func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appItem.submenu = appMenu
        appMenu.addItem(withTitle: "About Nemu", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Nemu", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let instanceItem = NSMenuItem(title: "Instance", action: nil, keyEquivalent: "")
        main.addItem(instanceItem)
        let instanceMenu = NSMenu(title: "Instance")
        let settingsItem = NSMenuItem(title: "Hardware Settings…",
                                      action: #selector(MainController.editSettings), keyEquivalent: ",")
        instanceMenu.addItem(settingsItem)
        let renameItem = NSMenuItem(title: "Rename…",
                                    action: #selector(MainController.renameInstance), keyEquivalent: "r")
        instanceMenu.addItem(renameItem)
        let logItem = NSMenuItem(title: "Show Log",
                                 action: #selector(MainController.showLogs), keyEquivalent: "l")
        instanceMenu.addItem(logItem)
        let saveItem = NSMenuItem(title: "Save Snapshot As…",
                                  action: #selector(MainController.saveSnapshotAs), keyEquivalent: "s")
        saveItem.keyEquivalentModifierMask = [.command, .shift]
        instanceMenu.addItem(saveItem)
        let deleteSnapItem = NSMenuItem(title: "Delete Snapshot", action: nil, keyEquivalent: "")
        let deleteSnapMenu = NSMenu(title: "Delete Snapshot")
        deleteSnapMenu.autoenablesItems = false
        deleteSnapMenu.delegate = controller
        deleteSnapItem.submenu = deleteSnapMenu
        instanceMenu.addItem(deleteSnapItem)
        let snapshotItem = NSMenuItem(title: "Boot From Snapshot", action: nil, keyEquivalent: "")
        let snapshotMenu = NSMenu(title: "Boot From Snapshot")
        snapshotMenu.autoenablesItems = false
        snapshotMenu.delegate = controller
        snapshotItem.submenu = snapshotMenu
        instanceMenu.addItem(snapshotItem)
        instanceItem.submenu = instanceMenu
        let viewItem = NSMenuItem(title: "View", action: nil, keyEquivalent: "")
        let viewMenu = NSMenu(title: "View")
        let fsItem = NSMenuItem(title: "Toggle Fullscreen",
                                action: #selector(MainController.togglePlayerFullscreen),
                                keyEquivalent: "f")
        fsItem.keyEquivalentModifierMask = [.command, .control]
        viewMenu.addItem(fsItem)
        viewItem.submenu = viewMenu
        main.addItem(viewItem)
        NSApp.mainMenu = main

        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        editItem.submenu = edit
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
