import SwiftUI

/// Native macOS Settings-style grouped Inspector (`Form` + `.formStyle(.grouped)`).
struct InspectorPane: View {
    @ObservedObject var store: AppStore
    let timer: ActivityTimer

    final class LocalUI: ObservableObject {
        @Published var sliderPriority: Double = 50.0
        @Published var topicQuotaStr: String = ""
        @Published var itemQuotaStr: String = ""
    }
    @StateObject private var ui = LocalUI()

    var body: some View {
        Group {
            if let detail = store.activeDetail {
                Form {
                    Section("节点状态") {
                        LabeledContent("节点编号") {
                            Text("#\(detail.node.id)")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        LabeledContent("状态") {
                            Text(detail.node.status == "dismissed" ? "已归档" : (store.isEditingReader ? "编辑中" : "阅读中"))
                                .foregroundStyle(store.isEditingReader ? Color.accentColor : Color.secondary)
                        }
                        LabeledContent("活跃计时") {
                            InspectorTimerValue(timer: timer)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("优先级 (⌥P)")
                                Spacer()
                                Text(String(format: "%.1f%%", ui.sliderPriority))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                            Slider(value: $ui.sliderPriority, in: 0...100, step: 0.5) { editing in
                                if !editing {
                                    store.savePriority(ui.sliderPriority)
                                }
                            }
                        }
                    }

                    Section("RWKV 调度") {
                        LabeledContent("实时记忆概率") {
                            Text(detail.live_p_imm.map { String(format: "%.1f%%", $0 * 100) } ?? "—")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        LabeledContent("复习 / 遗忘") {
                            Text("\(detail.node.repetitions) / \(detail.node.lapses)")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        LabeledContent("间隔 / A-Factor") {
                            Text(String(format: "%.1fd / %.2f", detail.node.interval_days, detail.node.a_factor))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        LabeledContent("目标留存模式") {
                            Text(store.settings.dynamic_retention_enabled ? "动态 R(P)" : "固定 R")
                                .foregroundStyle(.secondary)
                        }
                    }

                    if detail.node.node_type == "concept" {
                        Section("Concept 每日配额") {
                            TextField("每日 Topic", text: $ui.topicQuotaStr, prompt: Text("默认"))
                                .onSubmit { applyConceptQuotas(detail.node.id) }
                            TextField("每日 Item", text: $ui.itemQuotaStr, prompt: Text("默认"))
                                .onSubmit { applyConceptQuotas(detail.node.id) }
                        }
                    }

                    Section("血缘与定位") {
                        Button {
                            store.locateCurrentInTree()
                        } label: {
                            Label("在知识树中定位 (⌥C)", systemImage: "scope")
                        }
                        .buttonStyle(.plain)

                        if let p = detail.lineage.parent_id {
                            Button {
                                store.selectNodeFromUI(p.id)
                            } label: {
                                Label {
                                    Text(p.title).lineLimit(1)
                                } icon: {
                                    Image(systemName: "arrow.turn.left.up")
                                }
                            }
                            .buttonStyle(.plain)
                            .help("父节点：\(p.title) (⌥↑)")
                        }

                        if let rt = detail.lineage.root_topic_id, rt.id != detail.lineage.parent_id?.id {
                            Button {
                                store.selectNodeFromUI(rt.id)
                            } label: {
                                Label {
                                    Text(rt.title).lineLimit(1)
                                } icon: {
                                    Image(systemName: "doc.text")
                                }
                            }
                            .buttonStyle(.plain)
                            .help("根文章：\(rt.title)")
                        }

                        if let c = detail.lineage.concept_id, c.id != detail.lineage.parent_id?.id {
                            Button {
                                store.selectNodeFromUI(c.id)
                            } label: {
                                Label {
                                    Text(c.title).lineLimit(1)
                                } icon: {
                                    Image(systemName: "folder")
                                }
                            }
                            .buttonStyle(.plain)
                            .help("所属 Concept：\(c.title)")
                        }
                    }

                    Section {
                        Button(role: .destructive) {
                            store.requestDeleteNode(detail.node.id)
                        } label: {
                            Label("删除当前节点 (⌘⌫)", systemImage: "trash")
                                .foregroundStyle(Color.red)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
                .controlSize(.small)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "sidebar.right")
                        .font(.title2)
                        .foregroundStyle(.tertiary)
                    Text("未选中节点")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: store.activeDetail?.node.id) { _ in syncFromDetail() }
        .onChange(of: store.activeDetail?.node.priority) { _ in syncFromDetail() }
        .onAppear { syncFromDetail() }
    }

    private func syncFromDetail() {
        guard let n = store.activeDetail?.node else { return }
        ui.sliderPriority = n.priority
        ui.topicQuotaStr = n.daily_topic_quota.map(String.init) ?? ""
        ui.itemQuotaStr = n.daily_item_quota.map(String.init) ?? ""
    }

    private func applyConceptQuotas(_ nid: Int64) {
        let tq: Int64? = Int64(ui.topicQuotaStr.trimmingCharacters(in: .whitespaces))
        let iq: Int64? = Int64(ui.itemQuotaStr.trimmingCharacters(in: .whitespaces))
        Task {
            _ = try? store.bridge.patchNode(nid, updates: PatchNodePayload(daily_topic_quota: .some(tq), daily_item_quota: .some(iq)))
            store.refreshQueueFast(selectHead: false)
            store.notify("✓ Concept 每日配额已更新")
        }
    }
}
