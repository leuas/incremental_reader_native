import AppKit
import Foundation
import SwiftUI

enum ActiveModal: Equatable {
    case none
    case quickJump
    case priorityHUD
    case newArticle
    case importSheet
    case benchmark
    case references
    case settings
    case statistics
    case exportSheet
    case kopiaBackup
    case about
}

enum ReaderCommand: Equatable {
    case startEdit
    case exitEdit
    case extract
    case cloze
    case setReadingPoint
    case jumpReadingPoint
    case findInPage(String)
    case findNext
    case findPrev
    case clearFind
    case tagPendingMark(kind: String, childId: Int64)
}

@MainActor
final class AppStore: ObservableObject {
    let bridge: IRCoreBridge
    let timer: ActivityTimer

    @Published var appStatus: AppStatus?
    @Published var treeNodes: [TreeNode] = []
    var treeVersion: Int = 0
    @Published var conceptQuotas: [String: ConceptQuota] = [:]
    @Published var queueData: QueueResponse?
    @Published var activeDetail: NodeDetailResponse?
    @Published var settings: AppSettingsModel = AppSettingsModel()

    @Published var showAnswer: Bool = false
    @Published var isHistoryBrowse: Bool = false
    @Published var forceGradeCurrentItem: Bool = false

    /// SuperMemo rule: only due cards in the learning queue are gradable by default.
    var isCurrentItemInQueue: Bool {
        guard let node = activeDetail?.node, node.node_type == "item", node.status == "active" else {
            return false
        }
        if forceGradeCurrentItem { return true }
        if isHistoryBrowse { return false }
        return queueData?.queue.contains(where: { $0.node_id == node.id }) ?? false
    }

    var isCurrentTopicInQueue: Bool {
        guard let node = activeDetail?.node, node.node_type == "topic", node.status == "active" else {
            return false
        }
        if isHistoryBrowse { return false }
        return queueData?.queue.contains(where: { $0.node_id == node.id }) ?? false
    }
    @Published var isEditingReader: Bool = false
    @Published var activeModal: ActiveModal = .none
    @Published var treeSearchQuery: String = ""
    @Published var treeSearchFocusTrigger: Int = 0
    @Published var locateNodeTrigger: (nodeId: Int64, seq: Int)? = nil
    @Published var readerCommandTrigger: (cmd: ReaderCommand, seq: Int)? = nil
    var lastSelectedText: String = ""

    // In-page Find (Cmd+F)
    @Published var showInPageFind: Bool = false
    @Published var inPageFindQuery: String = ""
    @Published var inPageFindFocusTrigger: Int = 0
    @Published var inPageFindCurrent: Int = 0
    @Published var inPageFindTotal: Int = 0

    @Published var toastMessage: String = ""
    @Published var busyMessage: String = ""

    // Navigation history stack (Alt+Left / Alt+Right)
    private var navHistory: [Int64] = []
    private var navIndex: Int = -1
    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false

    private var prefetchedDetail: NodeDetailResponse?
    private var commandSeq: Int = 0
    private var toastWorkItem: DispatchWorkItem?
    private let bgQueue = DispatchQueue(label: "com.incrementalreader.core", qos: .userInitiated)

    init(bridge: IRCoreBridge, timer: ActivityTimer) {
        self.bridge = bridge
        self.timer = timer
        bootstrap()
    }

    var todayDone: (items: Int64, topics: Int64) {
        var i: Int64 = 0
        var t: Int64 = 0
        for q in conceptQuotas.values {
            i += q.items_done_today
            t += q.topics_done_today
        }
        return (i, t)
    }

    var mediaDirectoryURL: URL {
        if let m = appStatus?.media_dir, !m.isEmpty {
            return URL(fileURLWithPath: m, isDirectory: true)
        }
        return FileManager.default.temporaryDirectory
    }

    func notify(_ msg: String) {
        toastWorkItem?.cancel()
        toastMessage = msg
        let item = DispatchWorkItem { [weak self] in
            if self?.toastMessage == msg {
                self?.toastMessage = ""
            }
        }
        toastWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: item)
    }

    private func runCore<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            bgQueue.async {
                do {
                    cont.resume(returning: try work())
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    func bootstrap() {
        Task {
            do {
                let st = try await runCore { [bridge] in try bridge.getAppStatus() }
                self.appStatus = st
                if st.ready {
                    await self.refreshAll(selectHead: true)
                }
            } catch {
                self.notify("启动失败: \(error.localizedDescription)")
            }
        }
    }

    func configureModelDir(_ path: String) {
        busyMessage = "正在加载 RWKV-Big fp32 权重并初始化引擎..."
        Task {
            defer { self.busyMessage = "" }
            do {
                let st = try await runCore { [bridge] in try bridge.configureWorkspace(modelDir: path) }
                self.appStatus = st
                if st.ready {
                    await self.refreshAll(selectHead: true)
                    self.notify("✓ RWKV-Big 原生引擎已就绪")
                }
            } catch {
                self.notify("初始化失败: \(error.localizedDescription)")
            }
        }
    }

    func refreshAll(selectHead: Bool) async {
        do {
            let (tree, queue, cfg) = try await runCore { [bridge] in
                (try bridge.getTree(), try bridge.getQueue(limit: 30, forceRecompute: false), try bridge.getSettings())
            }
            self.treeNodes = tree.nodes
                self.treeVersion += 1
            self.conceptQuotas = tree.concept_quotas
            self.queueData = queue
            self.settings = cfg
            if selectHead {
                if let first = queue.queue.first {
                    await self.loadNode(first.node_id, baselineMs: 0, fromHistory: false)
                } else {
                    self.activeDetail = nil
                }
            }
        } catch {
            self.notify("加载失败: \(error.localizedDescription)")
        }
    }

    func refreshQueueFast(selectHead: Bool = true) {
        Task {
            do {
                let queue = try await runCore { [bridge] in
                    try bridge.getQueue(limit: 30, forceRecompute: false)
                }
                self.queueData = queue
                self.conceptQuotas = queue.concept_quotas
                if selectHead {
                    if let first = queue.queue.first {
                        await self.loadNode(first.node_id, baselineMs: 0, fromHistory: false)
                    } else {
                        self.activeDetail = nil
                    }
                }
            } catch {
                self.notify("队列刷新失败: \(error.localizedDescription)")
            }
        }
    }

    private func syncNavFlags() {
        canGoBack = navIndex > 0
        canGoForward = navIndex >= 0 && navIndex < navHistory.count - 1
    }

    private func prefetchNext(currentId: Int64) {
        guard let nextItem = queueData?.queue.first(where: { $0.node_id != currentId }) else { return }
        if prefetchedDetail?.node.id == nextItem.node_id { return }
        let targetId = nextItem.node_id
        Task {
            if let d = try? await runCore({ [bridge] in try bridge.getNode(targetId) }) {
                self.prefetchedDetail = d
            }
        }
    }

    func loadNode(_ nodeId: Int64, baselineMs: Int64 = 0, fromHistory: Bool = false, recordHistory: Bool? = nil) async {
        do {
            let detail: NodeDetailResponse
            if let pre = prefetchedDetail, pre.node.id == nodeId {
                detail = pre
                prefetchedDetail = nil
            } else {
                detail = try await runCore { [bridge] in try bridge.getNode(nodeId) }
            }
            let shouldRecord = recordHistory ?? !fromHistory
            if shouldRecord {
                if navIndex < 0 || navHistory[navIndex] != nodeId {
                    if navIndex >= 0 && navIndex + 1 < navHistory.count {
                        navHistory = Array(navHistory.prefix(navIndex + 1))
                    }
                    navHistory.append(nodeId)
                    if navHistory.count > 200 { navHistory.removeFirst() }
                    navIndex = navHistory.count - 1
                    syncNavFlags()
                }
            }
            self.isEditingReader = false
            self.activeDetail = detail
            self.forceGradeCurrentItem = false
            let inQueue = self.queueData?.queue.contains(where: { $0.node_id == detail.node.id }) ?? false
            let browseItem = detail.node.node_type == "item" && (fromHistory || detail.node.status != "active" || !inQueue)
            self.isHistoryBrowse = fromHistory
            self.showAnswer = browseItem
            self.timer.reset(baselineMs: baselineMs)
            self.prefetchNext(currentId: nodeId)
        } catch {
            self.notify("加载节点失败: \(error.localizedDescription)")
        }
    }

    func selectNodeFromUI(_ nodeId: Int64) {
        Task { await self.loadNode(nodeId, baselineMs: 0, fromHistory: false) }
    }

    func navigateBack() {
        guard navIndex > 0 else {
            notify("已经在历史最前面")
            return
        }
        navIndex -= 1
        syncNavFlags()
        let tid = navHistory[navIndex]
        Task { await self.loadNode(tid, baselineMs: 0, fromHistory: true) }
    }

    func navigateForward() {
        guard navIndex >= 0 && navIndex < navHistory.count - 1 else {
            notify("已经在历史最后面")
            return
        }
        navIndex += 1
        syncNavFlags()
        let tid = navHistory[navIndex]
        let returningToHead = (navIndex == navHistory.count - 1)
        Task { await self.loadNode(tid, baselineMs: 0, fromHistory: !returningToHead, recordHistory: false) }
    }

    func goToParent() {
        if let pid = activeDetail?.lineage.parent_id?.id {
            selectNodeFromUI(pid)
        } else {
            notify("当前已是顶层节点")
        }
    }

    func locateCurrentInTree() {
        guard let nid = activeDetail?.node.id else { return }
        commandSeq += 1
        treeSearchQuery = ""
        locateNodeTrigger = (nid, commandSeq)
    }

    func focusTreeSearch() {
        treeSearchFocusTrigger += 1
    }

    // MARK: - Reader Commands
    private func emitReaderCommand(_ cmd: ReaderCommand) {
        commandSeq += 1
        readerCommandTrigger = (cmd, commandSeq)
    }

    func requestStartReaderEdit() {
        guard let t = activeDetail?.node.node_type, t == "topic" || t == "item" else { return }
        emitReaderCommand(.startEdit)
    }

    func requestExitReaderEdit() {
        emitReaderCommand(.exitEdit)
    }

    func triggerExtract() {
        guard activeDetail?.node.node_type == "topic" else { return }
        emitReaderCommand(.extract)
    }

    func triggerCloze() {
        guard activeDetail?.node.node_type == "topic" else { return }
        emitReaderCommand(.cloze)
    }

    func triggerSetReadingPoint() {
        guard activeDetail?.node.node_type == "topic" else { return }
        emitReaderCommand(.setReadingPoint)
    }

    func triggerJumpReadingPoint() {
        guard activeDetail?.node.node_type == "topic" else { return }
        emitReaderCommand(.jumpReadingPoint)
    }

    // MARK: - Mutations
    func saveTitle(_ newTitle: String) {
        guard let nid = activeDetail?.node.id else { return }
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != activeDetail?.node.title else { return }
        Task {
            do {
                let updated = try await runCore { [bridge] in
                    try bridge.patchNode(nid, updates: PatchNodePayload(title: trimmed))
                }
                self.activeDetail?.node = updated
                if let idx = self.treeNodes.firstIndex(where: { $0.id == nid }) {
                    self.treeNodes[idx].title = updated.title
                self.treeVersion += 1
                }
                self.notify("✓ 标题已保存")
            } catch {
                self.notify("保存标题失败: \(error.localizedDescription)")
            }
        }
    }

    func saveContentHTML(_ html: String) {
        guard let nid = activeDetail?.node.id else { return }
        Task {
            do {
                let updated = try await runCore { [bridge] in
                    try bridge.patchNode(nid, updates: PatchNodePayload(content_html: html))
                }
                self.activeDetail?.node = updated
                self.notify("✓ 内容已保存")
            } catch {
                self.notify("保存失败: \(error.localizedDescription)")
            }
        }
    }

    func saveAnswerHTML(_ html: String) {
        guard let nid = activeDetail?.node.id else { return }
        Task {
            do {
                let updated = try await runCore { [bridge] in
                    try bridge.patchNode(nid, updates: PatchNodePayload(answer_html: html))
                }
                self.activeDetail?.node = updated
                self.notify("✓ 答案已保存")
            } catch {
                self.notify("保存答案失败: \(error.localizedDescription)")
            }
        }
    }

    func savePriority(_ priority: Double) {
        guard let nid = activeDetail?.node.id else { return }
        let clamped = min(100.0, max(0.0, priority))
        Task {
            do {
                let updated = try await runCore { [bridge] in
                    try bridge.patchNode(nid, updates: PatchNodePayload(priority: clamped))
                }
                self.activeDetail?.node = updated
                if let idx = self.treeNodes.firstIndex(where: { $0.id == nid }) {
                    self.treeNodes[idx].priority = updated.priority
                self.treeVersion += 1
                }
                self.notify(String(format: "✓ 优先级已设为 %.1f%%", clamped))
            } catch {
                self.notify("更新优先级失败: \(error.localizedDescription)")
            }
        }
    }

    func clearReadingPoint() {
        guard activeDetail?.node.id != nil,
              let raw = activeDetail?.node.content_html,
              raw.contains("ir-reading-point") else {
            notify("当前文章无阅读点")
            return
        }
        // Unwrap <span class="ir-reading-point"...>...</span>
        let cleaned = raw.replacingOccurrences(
            of: #"<span[^>]*class="[^"]*ir-reading-point[^"]*"[^>]*>(.*?)</span>"#,
            with: "$1",
            options: .regularExpression
        )
        saveContentHTML(cleaned)
        notify("已清除阅读点")
    }

    func performExtract(selectedText: String) {
        guard let curId = activeDetail?.node.id, activeDetail?.node.node_type == "topic" else { return }
        let sel = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sel.isEmpty else {
            notify("请先选中一段文本再按 ⌥X 摘录")
            return
        }
        Task {
            do {
                let (child, refreshed) = try await runCore { [bridge] in
                    let c = try bridge.createExtract(nodeId: curId, selectedText: sel)
                    let d = try bridge.getNode(curId)
                    return (c, d)
                }
                self.treeNodes.append(child.toTreeNode())
                self.treeVersion += 1
                // Insert new child right before current Topic so Alt+Left jumps straight to it!
                let head = self.navIndex > 0 ? Array(self.navHistory.prefix(self.navIndex)) : []
                self.navHistory = head + [child.id, curId]
                self.navIndex = self.navHistory.count - 1
                self.syncNavFlags()
                self.activeDetail = refreshed
                self.emitReaderCommand(.tagPendingMark(kind: "extract", childId: child.id))
                self.notify("✓ 已摘录为子 Topic #\(child.id)（按 ⌥← 可直接查看）")
            } catch {
                self.notify("Extract 失败: \(error.localizedDescription)")
            }
        }
    }

    func performCloze(selectedText: String) {
        guard let curId = activeDetail?.node.id, activeDetail?.node.node_type == "topic" else { return }
        let sel = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sel.isEmpty else {
            notify("请先选中一段文本再按 ⌥Z 挖空")
            return
        }
        Task {
            do {
                let (child, refreshed) = try await runCore { [bridge] in
                    let c = try bridge.createCloze(nodeId: curId, selectedText: sel)
                    let d = try bridge.getNode(curId)
                    return (c, d)
                }
                self.treeNodes.append(child.toTreeNode())
                self.treeVersion += 1
                let head = self.navIndex > 0 ? Array(self.navHistory.prefix(self.navIndex)) : []
                self.navHistory = head + [child.id, curId]
                self.navIndex = self.navHistory.count - 1
                self.syncNavFlags()
                self.activeDetail = refreshed
                self.emitReaderCommand(.tagPendingMark(kind: "cloze", childId: child.id))
                self.notify("✓ 已生成挖空卡片 Item #\(child.id)（按 ⌥← 可直接查看）")
            } catch {
                self.notify("Cloze 失败: \(error.localizedDescription)")
            }
        }
    }

    func reorderNode(nodeId: Int64, targetId: Int64, position: String) {
        Task {
            do {
                let tree = try await runCore { [bridge] in
                    try bridge.reorderNode(nodeId: nodeId, targetId: targetId, position: position)
                    return try bridge.getTree()
                }
                self.treeNodes = tree.nodes
                self.treeVersion += 1
                self.conceptQuotas = tree.concept_quotas
                self.notify("✓ 已更新知识树顺序")
            } catch {
                self.notify("排序失败: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Review & Topic Flow
    func goToNextQueueCard() {
        if let first = queueData?.queue.first, first.node_id != activeDetail?.node.id {
            Task { await self.loadNode(first.node_id, baselineMs: 0, fromHistory: false) }
        } else {
            refreshQueueFast(selectHead: true)
        }
    }

    func handleEnterKey() {
        guard let node = activeDetail?.node else {
            goToNextQueueCard()
            return
        }
        if node.node_type == "topic" {
            if isCurrentTopicInQueue {
                topicAction("next")
            } else {
                goToNextQueueCard()
            }
        } else if node.node_type == "item" {
            if !isCurrentItemInQueue {
                // SuperMemo style: pressing Enter on any non-queue/browsed card jumps straight to the Learning Queue!
                goToNextQueueCard()
            } else if !showAnswer {
                showAnswer = true
            } else {
                reviewItem(gradeRaw: 4)
            }
        } else {
            // Concept folder: Enter jumps straight to the Learning Queue
            goToNextQueueCard()
        }
    }

    private func applyOptimisticPrefetch(excluding currentId: Int64) -> Bool {
        guard let pre = prefetchedDetail, pre.node.id != currentId else { return false }
        prefetchedDetail = nil
        if navIndex < 0 || navHistory[navIndex] != pre.node.id {
            if navIndex >= 0 && navIndex + 1 < navHistory.count {
                navHistory = Array(navHistory.prefix(navIndex + 1))
            }
            navHistory.append(pre.node.id)
            if navHistory.count > 200 { navHistory.removeFirst() }
            navIndex = navHistory.count - 1
            syncNavFlags()
        }
        self.isEditingReader = false
        self.activeDetail = pre
        self.forceGradeCurrentItem = false
        self.isHistoryBrowse = false
        self.showAnswer = false
        self.timer.reset(baselineMs: 0)
        return true
    }

    func reviewItem(gradeRaw: Int) {
        guard let nid = activeDetail?.node.id, activeDetail?.node.node_type == "item" else { return }
        let dur = timer.currentElapsedMs()
        let durLabel = timer.formatted
        let isQueueHead = true
        let switchedImmediately = isQueueHead ? applyOptimisticPrefetch(excluding: nid) : false
        if isQueueHead {
            self.notify("已评分 \(gradeRaw)（\(durLabel)）")
        }
        Task {
            do {
                let (res, queue, refreshedSelf) = try await runCore { [bridge] in
                    let r = try bridge.reviewItem(nodeId: nid, gradeRaw: Int32(gradeRaw), durationMs: dur)
                    let q = try bridge.getQueue(limit: 30, forceRecompute: false)
                    let d: NodeDetailResponse? = isQueueHead ? nil : (try? bridge.getNode(nid))
                    return (r, q, d)
                }
                self.queueData = queue
                self.conceptQuotas = queue.concept_quotas
                if !isQueueHead {
                    if let d = refreshedSelf, self.activeDetail?.node.id == nid {
                        self.activeDetail = d
                    }
                    let pct = String(format: "%.1f%%", res.p_imm_after * 100)
                    self.notify("✓ 已提前评分 \(gradeRaw)（新记忆概率 \(pct) · ⌥Q 回队列）")
                } else if queue.queue.isEmpty {
                    self.activeDetail = nil
                    self.prefetchedDetail = nil
                } else if !switchedImmediately {
                    if let first = queue.queue.first {
                        await self.loadNode(first.node_id, baselineMs: 0, fromHistory: false)
                    }
                } else if let curId = self.activeDetail?.node.id {
                    self.prefetchNext(currentId: curId)
                }
            } catch {
                self.notify("评分失败: \(error.localizedDescription)")
            }
        }
    }

    func topicAction(_ action: String) {
        guard let node = activeDetail?.node, node.node_type == "topic" else { return }
        if action == "next" && node.status == "dismissed" {
            refreshQueueFast(selectHead: true)
            return
        }
        let dur = timer.currentElapsedMs()
        let nid = node.id
        let switchedImmediately = (action != "dismiss") ? applyOptimisticPrefetch(excluding: nid) : false
        Task {
            do {
                let (res, queue) = try await runCore { [bridge] in
                    let r = try bridge.topicAction(nodeId: nid, action: action, durationMs: dur)
                    let q = try bridge.getQueue(limit: 30, forceRecompute: false)
                    return (r, q)
                }
                self.queueData = queue
                self.conceptQuotas = queue.concept_quotas
                if action == "dismiss" {
                    self.activeDetail?.node.status = "dismissed"
                    if let idx = self.treeNodes.firstIndex(where: { $0.id == nid }) {
                        self.treeNodes[idx].status = "dismissed"
                        self.treeVersion += 1
                    }
                    self.notify("✓ 已 Dismiss（停留在当前文章 · 按 Enter 去队列下一篇）")
                    return
                }
                if action == "next" {
                    let ivlStr = String(format: "%.1f", res.interval_days)
                    if res.was_decomposed == true {
                        self.notify("✓ 已精读拆解，温和间隔 \(ivlStr) 天后快速回访")
                    } else {
                        self.notify("✓ 已推进至下一篇（下次间隔 \(ivlStr) 天）")
                    }
                } else {
                    self.notify("Topic 已执行 \(action)")
                }
                if queue.queue.isEmpty {
                    self.activeDetail = nil
                    self.prefetchedDetail = nil
                } else if !switchedImmediately {
                    if let first = queue.queue.first {
                        await self.loadNode(first.node_id, baselineMs: 0, fromHistory: false)
                    }
                } else if let curId = self.activeDetail?.node.id {
                    self.prefetchNext(currentId: curId)
                }
            } catch {
                self.notify("操作失败: \(error.localizedDescription)")
            }
        }
    }

    func dismissCurrent() {
        guard let node = activeDetail?.node else { return }
        if node.node_type == "topic" {
            topicAction("dismiss")
        } else if node.node_type == "item" {
            let nid = node.id
            Task {
                do {
                    let updated = try await runCore { [bridge] in
                        try bridge.patchNode(nid, updates: PatchNodePayload(status: "dismissed"))
                    }
                    self.activeDetail?.node = updated
                    if let idx = self.treeNodes.firstIndex(where: { $0.id == nid }) {
                        self.treeNodes[idx].status = "dismissed"
                self.treeVersion += 1
                    }
                    self.refreshQueueFast(selectHead: false)
                    self.notify("✓ Item 已 Dismiss（停留在当前卡片 · 按 Enter 去下一张）")
                } catch {
                    self.notify("Dismiss 失败: \(error.localizedDescription)")
                }
            }
        }
    }

    func restoreCurrentNode() {
        guard let nid = activeDetail?.node.id else { return }
        Task {
            do {
                let updated = try await runCore { [bridge] in
                    try bridge.patchNode(nid, updates: PatchNodePayload(status: "active"))
                }
                self.activeDetail?.node = updated
                if let idx = self.treeNodes.firstIndex(where: { $0.id == nid }) {
                    self.treeNodes[idx].status = "active"
                self.treeVersion += 1
                }
                self.notify("✓ 已恢复为 Active 活跃状态")
            } catch {
                self.notify("恢复失败: \(error.localizedDescription)")
            }
        }
    }

    func requestDeleteNode(_ targetId: Int64? = nil) {
        let nid: Int64?
        let title: String
        if let tid = targetId, let found = treeNodes.first(where: { $0.id == tid }) {
            nid = tid
            title = found.title
        } else if let cur = activeDetail?.node {
            nid = cur.id
            title = cur.title
        } else {
            return
        }
        guard let deleteId = nid else { return }

        // Collect descendants so deleting a folder/topic doesn't leave orphan nodes in the tree
        var toDelete: [Int64] = [deleteId]
        var idx = 0
        while idx < toDelete.count {
            let pid = toDelete[idx]
            idx += 1
            for n in treeNodes where n.parent_id == pid {
                toDelete.append(n.id)
            }
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "确定删除「\(title)」？"
        if toDelete.count > 1 {
            alert.informativeText = "该节点下包含 \(toDelete.count - 1) 个子节点，删除后会一并从知识树、复习队列和检索结果中移除。"
        } else {
            alert.informativeText = "删除后将从知识树、复习队列和检索结果中移除。"
        }
        let delBtn = alert.addButton(withTitle: "删除")
        delBtn.keyEquivalent = "\r"
        let cancelBtn = alert.addButton(withTitle: "取消")
        cancelBtn.keyEquivalent = "\u{1b}"
        if alert.runModal() == .alertFirstButtonReturn {
            performDeleteNodes(ids: toDelete, primaryTitle: title)
        }
    }

    private func performDeleteNodes(ids: [Int64], primaryTitle: String) {
        let idSet = Set(ids)
        let deletingCurrent = activeDetail.map { idSet.contains($0.node.id) } ?? false
        Task {
            do {
                try await runCore { [bridge] in
                    for id in ids {
                        _ = try bridge.patchNode(id, updates: PatchNodePayload(status: "deleted"))
                    }
                }
                self.treeNodes.removeAll { idSet.contains($0.id) }
                self.treeVersion += 1
                self.navHistory.removeAll { idSet.contains($0) }
                if self.navIndex >= self.navHistory.count {
                    self.navIndex = self.navHistory.count - 1
                }
                self.syncNavFlags()
                if deletingCurrent {
                    self.activeDetail = nil
                    self.showAnswer = false
                    self.isHistoryBrowse = false
                    self.refreshQueueFast(selectHead: true)
                } else {
                    self.refreshQueueFast(selectHead: false)
                }
                self.notify("已删除「\(primaryTitle)」")
            } catch {
                self.notify("删除失败: \(error.localizedDescription)")
            }
        }
    }

    func undoLast() {
        Task {
            do {
                let (res, queue) = try await runCore { [bridge] in
                    let r = try bridge.undoLast()
                    let q = try bridge.getQueue(limit: 30, forceRecompute: false)
                    return (r, q)
                }
                self.queueData = queue
                self.conceptQuotas = queue.concept_quotas
                await self.loadNode(res.node_id, baselineMs: res.restored_duration_ms, fromHistory: false, recordHistory: false)
                self.forceGradeCurrentItem = true
                self.isHistoryBrowse = false
                self.showAnswer = false
                self.notify("✓ 已撤销（继承原耗时 \(res.restored_duration_ms / 1000)s，可直接重新评分）")
            } catch {
                self.notify("无法撤销: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - In-Page Find (Cmd+F)
    func openInPageFind() {
        showInPageFind = true
        inPageFindFocusTrigger += 1
        if !inPageFindQuery.isEmpty {
            emitReaderCommand(.findInPage(inPageFindQuery))
        }
    }

    func closeInPageFind() {
        showInPageFind = false
        inPageFindCurrent = 0
        inPageFindTotal = 0
        emitReaderCommand(.clearFind)
    }

    func updateInPageFindQuery(_ q: String) {
        inPageFindQuery = q
        if q.isEmpty {
            inPageFindCurrent = 0
            inPageFindTotal = 0
            emitReaderCommand(.clearFind)
        } else {
            emitReaderCommand(.findInPage(q))
        }
    }

    func findNextInPage() {
        guard showInPageFind, !inPageFindQuery.isEmpty else { return }
        emitReaderCommand(.findNext)
    }

    func findPrevInPage() {
        guard showInPageFind, !inPageFindQuery.isEmpty else { return }
        emitReaderCommand(.findPrev)
    }

    // MARK: - Modals
    func openQuickJump() { activeModal = .quickJump }
    func openPriorityHUD() { if activeDetail != nil { activeModal = .priorityHUD } }
    func openNewArticle() { activeModal = .newArticle }
    func openImport() { activeModal = .importSheet }
    func openBenchmark() { activeModal = .benchmark }
    func openReferences() { if activeDetail != nil { activeModal = .references } }
    func openSettings() { activeModal = .settings }
    func openStatistics() { activeModal = .statistics }
    func openExport() { activeModal = .exportSheet }
    func openKopiaBackup() { activeModal = .kopiaBackup }
    func openAbout() { activeModal = .about }

    func saveSettings(_ newSettings: AppSettingsModel) {
        Task {
            do {
                let saved = try await runCore { [bridge] in try bridge.updateSettings(newSettings) }
                self.settings = saved
                self.notify("✓ 调度与排序设置已生效")
                self.refreshQueueFast(selectHead: true)
            } catch {
                self.notify("保存设置失败: \(error.localizedDescription)")
            }
        }
    }
}
