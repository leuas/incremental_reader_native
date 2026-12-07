import AppKit
import SwiftUI

private let dragPasteboardType = NSPasteboard.PasteboardType("com.incrementalreader.nodeid")

/// Reference wrapper for NSOutlineView items (required for O(1) identity & 120Hz scrolling across 18,401+ nodes).
final class OutlineItem: NSObject {
    var node: TreeNode
    var children: [OutlineItem] = []

    init(node: TreeNode) {
        self.node = node
    }
}

/// Pure AppKit NSOutlineView bridge with Apple HIG monochrome SF Symbols, 27pt row height,
/// strict single-line tail truncation, ⌥C locate/expand, and 3-zone drag-drop reordering.
struct KnowledgeTreeView: NSViewRepresentable {
    let nodes: [TreeNode]
    let treeVersion: Int
    let activeNodeId: Int64?
    let searchQuery: String
    let locateTrigger: (nodeId: Int64, seq: Int)?

    var onSelectNode: (Int64) -> Void
    var onReorderNode: (Int64, Int64, String) -> Void
    var onDeleteNode: (Int64) -> Void = { _ in }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true

        let outline = NSOutlineView()
        outline.headerView = nil
        outline.style = .sourceList
        outline.rowHeight = 27
        outline.intercellSpacing = NSSize(width: 0, height: 1)
        outline.indentationPerLevel = 14
        outline.usesAlternatingRowBackgroundColors = false
        outline.allowsMultipleSelection = false
        outline.backgroundColor = .clear
        outline.registerForDraggedTypes([dragPasteboardType])
        outline.setDraggingSourceOperationMask(.move, forLocal: true)

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        col.resizingMask = .autoresizingMask
        outline.addTableColumn(col)
        outline.outlineTableColumn = col

        outline.dataSource = context.coordinator
        outline.delegate = context.coordinator
        let ctxMenu = NSMenu()
        let delItem = NSMenuItem(title: "删除节点…", action: #selector(Coordinator.contextDeleteNode(_:)), keyEquivalent: "")
        delItem.target = context.coordinator
        ctxMenu.addItem(delItem)
        outline.menu = ctxMenu
        context.coordinator.outlineView = outline

        scroll.documentView = outline
        context.coordinator.rebuildTree(nodes: nodes, query: searchQuery)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coord = context.coordinator
        coord.parent = self

        if coord.lastTreeVersion != treeVersion || coord.lastSearchQuery != searchQuery {
            coord.lastTreeVersion = treeVersion
            coord.lastSearchQuery = searchQuery
            coord.rebuildTree(nodes: nodes, query: searchQuery)
        }

        if let activeId = activeNodeId, coord.lastSelectedId != activeId {
            coord.lastSelectedId = activeId
            coord.highlightSelection(nodeId: activeId)
        }

        if let trig = locateTrigger, trig.seq != coord.lastLocateSeq {
            coord.lastLocateSeq = trig.seq
            coord.locateAndExpand(nodeId: trig.nodeId)
        }
    }

    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
        var parent: KnowledgeTreeView
        weak var outlineView: NSOutlineView?
        var roots: [OutlineItem] = []
        var itemById: [Int64: OutlineItem] = [:]
        var lastTreeVersion: Int = -1
        var lastSearchQuery: String = ""
        var lastSelectedId: Int64?
        var lastLocateSeq: Int = -1
        private var lastChecksum: Int = 0
        private var suppressSelectionCallback = false

        private let symbolConfig = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .regular)

        init(_ parent: KnowledgeTreeView) {
            self.parent = parent
        }

        func nodesVersionChanged(_ nodes: [TreeNode]) -> Bool {
            var h = nodes.count
            for n in nodes.prefix(200) {
                h = h &* 31 &+ Int(n.id & 0xFFFF) &+ n.status.hashValue &+ Int(n.priority * 10)
            }
            if h != lastChecksum {
                lastChecksum = h
                return true
            }
            return false
        }

        func rebuildTree(nodes: [TreeNode], query: String) {
            guard let outline = outlineView else { return }
            let expandedIds: Set<Int64> = {
                var s = Set<Int64>()
                for row in 0..<outline.numberOfRows {
                    if let it = outline.item(atRow: row) as? OutlineItem, outline.isItemExpanded(it) {
                        s.insert(it.node.id)
                    }
                }
                return s
            }()

            let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            itemById.removeAll(keepingCapacity: true)
            roots.removeAll(keepingCapacity: true)

            if !q.isEmpty {
                for n in nodes where n.title.lowercased().contains(q) {
                    let item = OutlineItem(node: n)
                    itemById[n.id] = item
                    roots.append(item)
                    if roots.count >= 250 { break }
                }
            } else {
                for n in nodes {
                    itemById[n.id] = OutlineItem(node: n)
                }
                for n in nodes {
                    guard let item = itemById[n.id] else { continue }
                    if let pid = n.parent_id, let pItem = itemById[pid] {
                        pItem.children.append(item)
                    } else {
                        roots.append(item)
                    }
                }
            }

            suppressSelectionCallback = true
            outline.reloadData()
            for eid in expandedIds {
                if let item = itemById[eid] {
                    outline.expandItem(item)
                }
            }
            if let aid = parent.activeNodeId {
                highlightSelection(nodeId: aid)
            }
            suppressSelectionCallback = false
        }

        func highlightSelection(nodeId: Int64) {
            guard let outline = outlineView, let item = itemById[nodeId] else { return }
            let row = outline.row(forItem: item)
            if row >= 0 {
                suppressSelectionCallback = true
                outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                suppressSelectionCallback = false
            }
        }

        func locateAndExpand(nodeId: Int64) {
            guard let outline = outlineView, let target = itemById[nodeId] else { return }
            var chain: [OutlineItem] = []
            var curPid = target.node.parent_id
            var guardCount = 0
            while let pid = curPid, let pItem = itemById[pid], guardCount < 128 {
                chain.append(pItem)
                curPid = pItem.node.parent_id
                guardCount += 1
            }
            for anc in chain.reversed() {
                outline.expandItem(anc)
            }
            let row = outline.row(forItem: target)
            if row >= 0 {
                suppressSelectionCallback = true
                outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                suppressSelectionCallback = false
                outline.scrollRowToVisible(row)
            }
        }

        // MARK: - NSOutlineViewDataSource
        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            if let it = item as? OutlineItem { return it.children.count }
            return roots.count
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            if let it = item as? OutlineItem { return it.children[index] }
            return roots[index]
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            if let it = item as? OutlineItem { return !it.children.isEmpty }
            return false
        }

        // MARK: - Drag & Drop Reordering (Before / Inside / After)
        func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
            guard let it = item as? OutlineItem else { return nil }
            let pb = NSPasteboardItem()
            pb.setString(String(it.node.id), forType: dragPasteboardType)
            return pb
        }

        func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
            guard info.draggingPasteboard.string(forType: dragPasteboardType) != nil else { return [] }
            return .move
        }

        func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
            guard let raw = info.draggingPasteboard.string(forType: dragPasteboardType),
                  let draggedId = Int64(raw) else { return false }

            if index == NSOutlineViewDropOnItemIndex, let target = item as? OutlineItem {
                if draggedId != target.node.id {
                    parent.onReorderNode(draggedId, target.node.id, "inside")
                    return true
                }
                return false
            }

            let siblings = (item as? OutlineItem)?.children ?? roots
            if index >= 0 && index < siblings.count {
                let targetId = siblings[index].node.id
                if draggedId != targetId {
                    parent.onReorderNode(draggedId, targetId, "before")
                    return true
                }
            } else if let lastSib = siblings.last, draggedId != lastSib.node.id {
                parent.onReorderNode(draggedId, lastSib.node.id, "after")
                return true
            } else if let pItem = item as? OutlineItem, draggedId != pItem.node.id {
                parent.onReorderNode(draggedId, pItem.node.id, "inside")
                return true
            }
            return false
        }

        // MARK: - NSOutlineViewDelegate
        func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
            return 27
        }

        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let it = item as? OutlineItem else { return nil }
            let node = it.node
            let cellId = NSUserInterfaceItemIdentifier("IRTreeCellHIG")
            let cell: NSTableCellView
            if let reused = outlineView.makeView(withIdentifier: cellId, owner: self) as? NSTableCellView {
                cell = reused
            } else {
                cell = NSTableCellView()
                cell.identifier = cellId

                let iconView = NSImageView()
                iconView.imageScaling = .scaleProportionallyDown
                iconView.translatesAutoresizingMaskIntoConstraints = false
                iconView.tag = 1

                let title = NSTextField(labelWithString: "")
                title.font = NSFont.systemFont(ofSize: 13, weight: .regular)
                title.lineBreakMode = .byTruncatingTail
                title.usesSingleLineMode = true
                title.maximumNumberOfLines = 1
                title.cell?.truncatesLastVisibleLine = true
                title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                title.translatesAutoresizingMaskIntoConstraints = false
                title.tag = 2

                let prio = NSTextField(labelWithString: "")
                prio.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
                prio.textColor = .tertiaryLabelColor
                prio.alignment = .right
                prio.usesSingleLineMode = true
                prio.maximumNumberOfLines = 1
                prio.setContentHuggingPriority(.required, for: .horizontal)
                prio.setContentCompressionResistancePriority(.required, for: .horizontal)
                prio.translatesAutoresizingMaskIntoConstraints = false
                prio.tag = 3

                cell.addSubview(iconView)
                cell.addSubview(title)
                cell.addSubview(prio)
                NSLayoutConstraint.activate([
                    iconView.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                    iconView.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    iconView.widthAnchor.constraint(equalToConstant: 15),
                    iconView.heightAnchor.constraint(equalToConstant: 15),

                    title.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 7),
                    title.trailingAnchor.constraint(equalTo: prio.leadingAnchor, constant: -6),
                    title.centerYAnchor.constraint(equalTo: cell.centerYAnchor),

                    prio.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                    prio.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    prio.widthAnchor.constraint(greaterThanOrEqualToConstant: 28)
                ])
            }

            let isDismissed = node.status == "dismissed"
            if let iconView = cell.viewWithTag(1) as? NSImageView {
                let symbolName: String
                switch node.node_type {
                case "concept": symbolName = "folder"
                case "item": symbolName = "rectangle.stack"
                default: symbolName = "doc.text"
                }
                iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                    .withSymbolConfiguration(symbolConfig)
                iconView.contentTintColor = isDismissed ? .tertiaryLabelColor : .secondaryLabelColor
            }
            if let title = cell.viewWithTag(2) as? NSTextField {
                let singleLineTitle = node.title
                    .replacingOccurrences(of: "\n", with: " ")
                    .replacingOccurrences(of: "\r", with: " ")
                if isDismissed {
                    title.attributedStringValue = NSAttributedString(
                        string: singleLineTitle,
                        attributes: [
                            .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                            .foregroundColor: NSColor.tertiaryLabelColor,
                            .font: NSFont.systemFont(ofSize: 13)
                        ]
                    )
                } else {
                    title.stringValue = singleLineTitle
                    title.textColor = .labelColor
                }
            }
            if let prio = cell.viewWithTag(3) as? NSTextField {
                prio.stringValue = isDismissed ? "归档" : "\(Int(node.priority.rounded()))%"
                prio.textColor = .tertiaryLabelColor
            }
            return cell
        }

        @objc func contextDeleteNode(_ sender: Any?) {
            guard let outline = outlineView else { return }
            let row = outline.clickedRow >= 0 ? outline.clickedRow : outline.selectedRow
            if row >= 0, let it = outline.item(atRow: row) as? OutlineItem {
                parent.onDeleteNode(it.node.id)
            }
        }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            if suppressSelectionCallback { return }
            guard let outline = outlineView else { return }
            let row = outline.selectedRow
            if row >= 0, let it = outline.item(atRow: row) as? OutlineItem {
                lastSelectedId = it.node.id
                parent.onSelectNode(it.node.id)
            }
        }
    }
}
