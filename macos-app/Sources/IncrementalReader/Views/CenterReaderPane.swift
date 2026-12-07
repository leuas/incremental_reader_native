import AppKit
import SwiftUI

/// Subtle Apple HIG borderless toolbar action button: quiet at rest, soft highlight on hover.
private struct ReaderActionButton: View {
    let title: String
    let systemImage: String
    var destructive: Bool = false
    let action: () -> Void

    final class HoverState: ObservableObject {
        @Published var hovering: Bool = false
    }
    @StateObject private var hover = HoverState()

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 11.5, weight: .medium))
                Text(title)
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(hover.hovering ? hoverBgColor : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            hover.hovering = inside
        }
    }

    private var foregroundColor: Color {
        if destructive {
            return hover.hovering ? Color.red : Color.secondary
        }
        return hover.hovering ? Color.primary : Color.secondary
    }

    private var hoverBgColor: Color {
        destructive ? Color.red.opacity(0.10) : Color.primary.opacity(0.06)
    }
}

/// Invisible reading-column edge drag handle that fades in a delicate hairline only on hover or drag.
private struct EdgeResizeHandle: View {
    let sign: Double
    let maxAvail: Double
    @ObservedObject var typography: TypographySettings

    final class DragState: ObservableObject {
        @Published var hovering: Bool = false
        @Published var dragging: Bool = false
        var startWidth: Double? = nil
    }
    @StateObject private var drag = DragState()

    var body: some View {
        ZStack {
            Rectangle()
                .fill(Color.clear)
                .frame(width: 18)

            Capsule()
                .fill(drag.dragging ? Color.accentColor.opacity(0.55) : Color.secondary.opacity(0.28))
                .frame(width: drag.dragging ? 2 : 1.5, height: drag.dragging ? 96 : 64)
                .opacity((drag.hovering || drag.dragging) ? 1.0 : 0.0)
                .animation(.easeInOut(duration: 0.16), value: drag.hovering)
                .animation(.easeInOut(duration: 0.12), value: drag.dragging)
        }
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .onHover { inside in
            drag.hovering = inside
            if inside {
                NSCursor.resizeLeftRight.push()
            } else {
                NSCursor.pop()
            }
        }
        .gesture(
            DragGesture(minimumDistance: 2)
                .onChanged { val in
                    if drag.startWidth == nil {
                        drag.dragging = true
                        drag.startWidth = typography.fullWidth ? maxAvail : typography.contentWidth
                        if typography.fullWidth { typography.fullWidth = false }
                    }
                    let base = drag.startWidth ?? typography.contentWidth
                    let next = base + Double(val.translation.width) * sign
                    typography.contentWidth = min(1200, max(480, next))
                }
                .onEnded { _ in
                    drag.startWidth = nil
                    drag.dragging = false
                }
        )
        .help("拖拽调整阅读画布宽度")
    }
}

struct CenterReaderPane: View {
    @ObservedObject var store: AppStore
    @ObservedObject var typography: TypographySettings
    let timer: ActivityTimer

    final class LocalUI: ObservableObject {
        @Published var titleDraft: String = ""
    }
    @StateObject private var ui = LocalUI()
    @FocusState private var findFieldFocused: Bool

    private let grades05: [(Int, String, String, Color)] = [
        (0, "0", "Null", .red),
        (1, "1", "Bad", .red),
        (2, "2", "Fail", .orange),
        (3, "3", "Hard", .blue),
        (4, "4 / ↵", "Good", .green),
        (5, "5", "Bright", .mint),
    ]

    private let grades14: [(Int, String, String, Color)] = [
        (1, "1", "Again", .red),
        (3, "2", "Hard", .blue),
        (4, "3 / ↵", "Good", .green),
        (5, "4", "Easy", .mint),
    ]

    var body: some View {
        Group {
            if let detail = store.activeDetail {
                GeometryReader { geo in
                    let maxAvail = max(480.0, Double(geo.size.width) - 56.0)
                    let targetWidth = typography.fullWidth ? maxAvail : min(maxAvail, typography.contentWidth)

                    HStack(spacing: 0) {
                        Spacer(minLength: 0)

                        EdgeResizeHandle(sign: -2.0, maxAvail: maxAvail, typography: typography)

                        VStack(alignment: .leading, spacing: 0) {
                            // 1. Quiet Metadata Row (monochrome SF Symbol + muted secondary info, zero loud pills)
                            metadataRow(detail: detail)
                                .padding(.top, 20)
                                .padding(.bottom, 6)

                            // 2. Natural Multi-line Article Title (wraps cleanly up to 3 lines, never truncated)
                            TextField("无标题", text: $ui.titleDraft, axis: .vertical)
                                .textFieldStyle(.plain)
                                .font(.system(size: 25, weight: .bold))
                                .lineLimit(1...3)
                                .fixedSize(horizontal: false, vertical: true)
                                .onSubmit {
                                    let cleaned = ui.titleDraft.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                                    ui.titleDraft = cleaned
                                    store.saveTitle(cleaned)
                                }
                                .padding(.bottom, detail.node.node_type == "topic" ? 10 : 12)

                            // 3. Apple-style Borderless Light Action Toolbar (Topics only)
                            if detail.node.node_type == "topic" {
                                topicActionBar(detail: detail)
                                    .padding(.bottom, 10)
                            }

                            Divider()
                                .opacity(0.45)

                            // 4. Seamless Borderless Reading Body (WKWebView)
                            ReaderWebView(
                                nodeKey: "\(detail.node.node_type)-\(detail.node.id)",
                                html: detail.node.content_html,
                                highlights: detail.highlights,
                                isTopic: detail.node.node_type == "topic",
                                mediaRoot: store.mediaDirectoryURL,
                                typography: typography,
                                commandTrigger: store.readerCommandTrigger,
                                onSaveHTML: { store.saveContentHTML($0) },
                                onEditingChanged: { store.isEditingReader = $0 },
                                onSelectionChanged: { store.lastSelectedText = $0 },
                                onExtract: { store.performExtract(selectedText: $0) },
                                onCloze: { store.performCloze(selectedText: $0) },
                                onJumpChild: { store.selectNodeFromUI($0) },
                                onFindResult: { cur, tot in
                                    store.inPageFindCurrent = cur
                                    store.inPageFindTotal = tot
                                }
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity)

                            // 5. Quiet Extracted / Clozed Children Strip
                            if detail.node.node_type == "topic" && !detail.highlights.isEmpty {
                                Divider()
                                    .opacity(0.4)
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 6) {
                                        Text("已拆分 \(detail.highlights.count)")
                                            .font(.caption)
                                            .foregroundStyle(.tertiary)
                                        ForEach(detail.highlights) { h in
                                            Button {
                                                store.selectNodeFromUI(h.child_node_id)
                                            } label: {
                                                HStack(spacing: 4) {
                                                    Image(systemName: h.child_type == "item" ? "rectangle.stack" : "doc.text")
                                                        .font(.system(size: 10))
                                                        .foregroundStyle(.secondary)
                                                    Text(h.child_title)
                                                        .font(.caption)
                                                        .lineLimit(1)
                                                        .frame(maxWidth: 160)
                                                }
                                                .padding(.horizontal, 8)
                                                .padding(.vertical, 3)
                                                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                    .padding(.vertical, 8)
                                }
                            }

                            // 6. Item Answer & Grading / History Browse Area
                            if detail.node.node_type == "item" {
                                itemFooterArea(detail: detail)
                            }
                        }
                        .frame(width: targetWidth, height: geo.size.height, alignment: .topLeading)

                        EdgeResizeHandle(sign: 2.0, maxAvail: maxAvail, typography: typography)

                        Spacer(minLength: 0)
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                }
                .onChange(of: store.activeDetail?.node.id) { _ in
                    ui.titleDraft = store.activeDetail?.node.title ?? ""
                }
                .onAppear {
                    ui.titleDraft = store.activeDetail?.node.title ?? ""
                }
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 32, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("当前队列已清空")
                        .font(.title3.weight(.semibold))
                    Text("所有到期卡片与摘录已完成，可在左侧知识树选择节点或按 ⌘K 检索。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(typography.canvasBgColor)
        .overlay(alignment: .topTrailing) {
            if store.showInPageFind {
                inPageFindBar
                    .padding(.top, 12)
                    .padding(.trailing, 20)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .onChange(of: store.inPageFindFocusTrigger) { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                findFieldFocused = true
            }
        }
        .onChange(of: store.activeDetail?.node.id) { _ in
            if store.showInPageFind && !store.inPageFindQuery.isEmpty {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    store.updateInPageFindQuery(store.inPageFindQuery)
                }
            }
        }
    }

    private var inPageFindBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)

            TextField("查找当前正文…", text: Binding(
                get: { store.inPageFindQuery },
                set: { store.updateInPageFindQuery($0) }
            ))
            .textFieldStyle(.plain)
            .font(.system(size: 12.5))
            .frame(width: 170)
            .focused($findFieldFocused)
            .onSubmit {
                store.findNextInPage()
            }

            if !store.inPageFindQuery.isEmpty {
                Text(store.inPageFindTotal > 0 ? "\(store.inPageFindCurrent)/\(store.inPageFindTotal)" : "无匹配")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(store.inPageFindTotal > 0 ? Color.secondary : Color.orange)
                    .frame(minWidth: 38, alignment: .trailing)
            }

            Divider().frame(height: 14)

            Button {
                store.findPrevInPage()
            } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.plain)
            .disabled(store.inPageFindTotal == 0)
            .help("上一处匹配 (⌘⇧G)")

            Button {
                store.findNextInPage()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.plain)
            .disabled(store.inPageFindTotal == 0)
            .help("下一处匹配 (⌘G / Enter)")

            Button {
                store.closeInPageFind()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("关闭查找 (Esc)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(Color.primary.opacity(0.12), lineWidth: 0.5)
        )
        .shadow(color: Color.black.opacity(0.12), radius: 10, y: 4)
    }

    private func metadataRow(detail: NodeDetailResponse) -> some View {
        let iconName: String = detail.node.node_type == "concept"
            ? "folder"
            : (detail.node.node_type == "item" ? "rectangle.stack" : "doc.text")
        let typeLabel: String = detail.node.node_type == "concept"
            ? "Concept"
            : (detail.node.node_type == "item" ? "Item" : "Topic")

        return HStack(spacing: 6) {
            Image(systemName: iconName)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            Text(typeLabel)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            Text("·")
                .foregroundStyle(.quaternary)
            Text(String(format: "优先级 %.0f%%", detail.node.priority))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)

            if let p = detail.live_p_imm {
                Text("·")
                    .foregroundStyle(.quaternary)
                Text(String(format: "记忆概率 %.1f%%", p * 100))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else if detail.node.interval_days > 0 {
                Text("·")
                    .foregroundStyle(.quaternary)
                Text(String(format: "间隔 %.1fd", detail.node.interval_days))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if detail.node.status == "dismissed" {
                Text("·")
                    .foregroundStyle(.quaternary)
                Button("已归档 · 恢复") {
                    store.restoreCurrentNode()
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.accentColor)
            }

            Spacer()

            if store.isEditingReader {
                Button("完成 (Esc)") {
                    store.requestExitReaderEdit()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
            } else {
                Button("编辑") {
                    store.requestStartReaderEdit()
                }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(.secondary)
                .help("进入编辑模式 (E 或双击正文)")
            }

            CompactTimerBadge(timer: timer)
        }
    }

    private func topicActionBar(detail: NodeDetailResponse) -> some View {
        HStack(spacing: 2) {
            ReaderActionButton(title: "摘录", systemImage: "scissors") {
                store.triggerExtract()
            }
            .help("摘录选中文本 (⌥X)")

            ReaderActionButton(title: "挖空", systemImage: "highlighter") {
                store.triggerCloze()
            }
            .help("挖空选中文本生成卡片 (⌥Z)")

            ReaderActionButton(title: "阅读点", systemImage: "bookmark") {
                store.triggerSetReadingPoint()
            }
            .help("设置阅读点 (⌥R)")

            if detail.node.content_html.contains("ir-reading-point") {
                ReaderActionButton(title: "定位", systemImage: "arrow.down.to.line") {
                    store.triggerJumpReadingPoint()
                }
                .help("跳转到阅读点 (⌥G)")

                ReaderActionButton(title: "清除", systemImage: "bookmark.slash") {
                    store.clearReadingPoint()
                }
                .help("清除当前阅读点")
            }

            Spacer()

            ReaderActionButton(title: "推迟", systemImage: "clock") {
                store.topicAction("postpone")
            }
            .help("推迟阅读 (⌥J)")

            ReaderActionButton(title: "归档", systemImage: "archivebox", destructive: true) {
                store.topicAction("dismiss")
            }
            .help("归档 / Dismiss (⌥D)")

            Button {
                store.topicAction("next")
            } label: {
                HStack(spacing: 4) {
                    Text("下一篇")
                    Text("↵").opacity(0.75)
                }
                .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .padding(.leading, 6)
            .help("完成本次阅读并进入下一篇 (Enter)")
        }
    }

    private func itemFooterArea(detail: NodeDetailResponse) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
                .opacity(0.45)

            VStack(alignment: .leading, spacing: 6) {
                if store.showAnswer {
                    Text("答案")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                ReaderWebView(
                    nodeKey: "item-ans-\(detail.node.id)",
                    html: detail.node.answer_html,
                    highlights: [],
                    isTopic: false,
                    mediaRoot: store.mediaDirectoryURL,
                    typography: typography,
                    commandTrigger: nil,
                    onSaveHTML: { store.saveAnswerHTML($0) },
                    onEditingChanged: { store.isEditingReader = $0 },
                    onSelectionChanged: { _ in },
                    onExtract: { _ in },
                    onCloze: { _ in },
                    onJumpChild: { _ in }
                )
                .frame(height: store.showAnswer ? 148 : 0)
                .opacity(store.showAnswer ? 1 : 0)
                .allowsHitTesting(store.showAnswer)
            }

            if !store.showAnswer {
                HStack {
                    Spacer()
                    Button("显示答案  ↵") {
                        store.showAnswer = true
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    Spacer()
                }
                .padding(.vertical, 14)
            } else if store.isCurrentItemInQueue {
                let bar = store.settings.grading_mode == "0-5" ? grades05 : grades14
                HStack(spacing: 8) {
                    ForEach(bar, id: \.1) { g in
                        Button {
                            store.reviewItem(gradeRaw: g.0)
                        } label: {
                            VStack(spacing: 2) {
                                Text(g.1)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Text(g.2)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(g.3)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(g.3.opacity(0.09))
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.bottom, 16)
            } else {
                HStack {
                    Text("非队列到期卡（浏览模式 · 按 ↵ 直接进入学习队列）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if detail.node.status == "active" {
                        Button("提前评分") {
                            store.forceGradeCurrentItem = true
                        }
                        .buttonStyle(.plain)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Button("进入队列  ↵") {
                        store.goToNextQueueCard()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.bottom, 16)
            }
        }
    }
}
