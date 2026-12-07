import Foundation

struct FFIEnvelope<T: Decodable>: Decodable {
    let ok: Bool
    let data: T?
    let error: String?
}

struct AppStatus: Codable {
    let ready: Bool
    let error: String?
    let db_path: String
    let media_dir: String
    let model_dir: String?
}

struct TreeNode: Codable, Identifiable, Hashable {
    let id: Int64
    let sm_element_id: Int64?
    let node_type: String // "concept" | "topic" | "item"
    var parent_id: Int64?
    let root_topic_id: Int64?
    let concept_id: Int64?
    let note_group_id: Int64
    let sort_order: Int64
    var title: String
    var priority: Double
    var status: String // "active" | "dismissed" | "postponed" | "deleted"
    let interval_days: Double
    let repetitions: Int64
    let lapses: Int64
    let a_factor: Double
    let daily_topic_quota: Int64?
    let daily_item_quota: Int64?
    let cached_p_imm: Double?
}

struct NodeFull: Codable, Identifiable {
    let id: Int64
    let sm_element_id: Int64?
    let node_type: String
    var parent_id: Int64?
    let root_topic_id: Int64?
    let concept_id: Int64?
    let note_group_id: Int64
    let sort_order: Int64
    var title: String
    var content_html: String
    var answer_html: String
    var priority: Double
    var status: String
    let interval_days: Double
    let repetitions: Int64
    let lapses: Int64
    let a_factor: Double
    let last_review_at: String?
    let next_review_at: String?
    var daily_topic_quota: Int64?
    var daily_item_quota: Int64?
    var cached_p_imm: Double?

    func toTreeNode() -> TreeNode {
        TreeNode(
            id: id,
            sm_element_id: sm_element_id,
            node_type: node_type,
            parent_id: parent_id,
            root_topic_id: root_topic_id,
            concept_id: concept_id,
            note_group_id: note_group_id,
            sort_order: sort_order,
            title: title,
            priority: priority,
            status: status,
            interval_days: interval_days,
            repetitions: repetitions,
            lapses: lapses,
            a_factor: a_factor,
            daily_topic_quota: daily_topic_quota,
            daily_item_quota: daily_item_quota,
            cached_p_imm: cached_p_imm
        )
    }
}

struct LineageRef: Codable {
    let id: Int64
    let node_type: String
    let title: String
}

struct LineageInfo: Codable {
    let parent_id: LineageRef?
    let root_topic_id: LineageRef?
    let concept_id: LineageRef?
}

struct HighlightInfo: Codable, Identifiable {
    let id: Int64
    let child_node_id: Int64
    let child_type: String
    let child_title: String
    let highlight_uid: String
    let selected_text: String
}

struct NodeDetailResponse: Codable {
    var node: NodeFull
    let lineage: LineageInfo
    let highlights: [HighlightInfo]
    let live_p_imm: Double?
}

struct ConceptQuota: Codable {
    let topic_quota: Int64
    let item_quota: Int64
    let topics_done_today: Int64
    let items_done_today: Int64
}

struct TreeResponse: Codable {
    let nodes: [TreeNode]
    let concept_quotas: [String: ConceptQuota]
}

struct QueueItem: Codable, Identifiable {
    var id: Int64 { node_id }
    let node_id: Int64
    let node_type: String
    let title: String
    let concept_id: Int64?
    let priority: Double
    let p_imm: Double?
    let score: Double
}

struct QueueResponse: Codable {
    let queue: [QueueItem]
    let due_item_count: Int
    let due_topic_count: Int
    let cooldown_deferred_count: Int
    let daily_capped_count: Int
    let desired_retention: Double
    let concept_quotas: [String: ConceptQuota]
}

struct ReviewResult: Codable {
    let node_id: Int64
    let review_log_id: Int64
    let grade_raw: Int
    let mapped_rating_1_4: Int
    let duration_ms: Int64
    let duration_sanitized_ms: Int64
    let is_timeout_replaced: Bool
    let p_imm_before: Double
    let p_imm_after: Double
}

struct TopicActionResult: Codable {
    let node_id: Int64
    let action: String
    let status: String
    let interval_days: Double
    let was_decomposed: Bool?
}

struct UndoResult: Codable {
    let kind: String
    let node_id: Int64
    let restored_duration_ms: Int64
}

struct SearchHit: Codable, Identifiable {
    let id: Int64
    let node_type: String
    let title: String
    let priority: Double
    let status: String
    let snippet: String
}

struct ImportStats: Codable {
    let nodes_imported: Int
    let reviews_imported: Int
    let topic_reads_imported: Int
    let deleted_history_events: Int
    let coldstart_events: Int
    let used_embedded_rephist: Bool
}

struct ReplaySummary: Codable {
    let profile_name: String
    let total_events: Int
    let active_card_count: Int64
    let pruned_deleted_cards: Int64
    let pruned_deleted_notes: Int64
    let pruned_deleted_decks: Int64
    let global_step_count: UInt64
    let duration_sec: Double
}

struct ImportSupermemoResponse: Codable {
    let import_stats: ImportStats
    let replay_summary: ReplaySummary
}

struct MappingProfile: Codable, Identifiable {
    let id: Int64
    let name: String
    let mapping: [String: Int]
    let pass_threshold_raw: Int
    let is_builtin: Bool
}

struct MappingsListResponse: Codable {
    let active_profile: String
    let profiles: [MappingProfile]
}

struct BenchmarkResult: Codable, Identifiable {
    var id: String { profile_name }
    let profile_name: String
    let total_events: Int
    let log_loss: Double
    let brier_score: Double
    let rmse_bins: Double
    let duration_sec: Double
}

struct BenchmarkComparison: Codable {
    let fixed_pass_threshold_raw: Int
    let recommended_profile: String
    let results: [BenchmarkResult]
}

struct TopicItemRatio: Codable, Equatable {
    var topics: Int
    var items: Int
}

struct AppSettingsModel: Codable {
    var desired_retention: Double = 0.90
    var grading_mode: String = "0-5"
    var default_daily_topic_quota: Int = 20
    var default_daily_item_quota: Int = 100
    var topic_item_ratio: TopicItemRatio = TopicItemRatio(topics: 1, items: 3)
    var item_priority_weight: Double = 0.50
    var topic_priority_weight: Double = 0.65
    var item_sort_mode: String = "backlog_rescue"
    var topic_daily_jitter: Bool = true
    var dynamic_retention_enabled: Bool = true
    var dynamic_retention_max: Double = 0.94
    var dynamic_retention_min: Double = 0.80

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        desired_retention = (try? c.decode(Double.self, forKey: .desired_retention)) ?? 0.90
        grading_mode = (try? c.decode(String.self, forKey: .grading_mode)) ?? "0-5"
        default_daily_topic_quota = (try? c.decode(Int.self, forKey: .default_daily_topic_quota)) ?? 20
        default_daily_item_quota = (try? c.decode(Int.self, forKey: .default_daily_item_quota)) ?? 100
        topic_item_ratio = (try? c.decode(TopicItemRatio.self, forKey: .topic_item_ratio)) ?? TopicItemRatio(topics: 1, items: 3)
        item_priority_weight = (try? c.decode(Double.self, forKey: .item_priority_weight)) ?? 0.50
        topic_priority_weight = (try? c.decode(Double.self, forKey: .topic_priority_weight)) ?? 0.65
        item_sort_mode = (try? c.decode(String.self, forKey: .item_sort_mode)) ?? "backlog_rescue"
        topic_daily_jitter = (try? c.decode(Bool.self, forKey: .topic_daily_jitter)) ?? true
        dynamic_retention_enabled = (try? c.decode(Bool.self, forKey: .dynamic_retention_enabled)) ?? true
        dynamic_retention_max = (try? c.decode(Double.self, forKey: .dynamic_retention_max)) ?? 0.94
        dynamic_retention_min = (try? c.decode(Double.self, forKey: .dynamic_retention_min)) ?? 0.80
    }
}

struct CreateNodePayload: Encodable {
    let node_type: String
    let title: String
    let parent_id: Int64?
    let content_html: String
    let answer_html: String
    let priority: Double
}

struct PatchNodePayload: Encodable {
    var title: String?
    var content_html: String?
    var answer_html: String?
    var priority: Double?
    var parent_id: Int64?
    var status: String?
    var daily_topic_quota: Int64??
    var daily_item_quota: Int64??
}

struct EmptyAck: Codable {}


struct DailyActivityPoint: Codable, Identifiable {
    var id: String { date }
    let date: String
    let items: Int64
    let topics: Int64
    let duration_ms: Int64
}

struct BucketCount: Codable, Identifiable {
    var id: String { label }
    let label: String
    let count: Int64
}

struct ConceptStatRow: Codable, Identifiable {
    let id: Int64
    let title: String
    let topics: Int64
    let items: Int64
    let dismissed: Int64
    let avg_priority: Double
}

struct CollectionStats: Codable {
    let total_nodes: Int64
    let total_concepts: Int64
    let total_topics: Int64
    let total_items: Int64
    let active_topics: Int64
    let active_items: Int64
    let dismissed_count: Int64
    let total_reviews: Int64
    let today_items: Int64
    let today_topics: Int64
    let today_duration_ms: Int64
    let pass_rate: Double
    let daily_activity: [DailyActivityPoint]
    let retention_buckets: [BucketCount]
    let priority_buckets: [BucketCount]
    let concept_breakdown: [ConceptStatRow]
}

struct ExportResult: Codable {
    let output_path: String
    let format: String
    let node_count: Int
    let item_count: Int
}

struct KopiaStagingInfo: Codable {
    let staging_dir: String
    let db_backup_path: String
    let media_files_staged: Int
    let db_size_bytes: UInt64
}
