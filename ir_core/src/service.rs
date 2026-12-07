use crate::benchmark::{
    compare_mapping_profiles, compute_preset_id, parse_iso_timestamp, replay_collection_history,
    BenchmarkComparison, ReplaySummary,
};
use crate::db::{Database, MappingProfile, SearchHit};
use crate::engine::{RwkvEngine, RwkvUndoHandle};
use crate::feature_builder::{
    sanitize_duration_ms, FeatureUndoSnapshot, RwkvFeatureBuilder, MAX_DURATION_MS,
};
use crate::supermemo::{import_supermemo_files, ImportStats};
use chrono::{DateTime, Datelike, Duration, TimeZone, Utc};
use rusqlite::{params, Connection};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use uuid::Uuid;

const P_IMM_CACHE_TTL_SECS: f64 = 600.0; // Refresh batch p_imm at most every 10 minutes!

#[derive(Clone, Debug, Serialize)]
pub struct TreeNode {
    pub id: i64,
    pub sm_element_id: Option<i64>,
    pub node_type: String,
    pub parent_id: Option<i64>,
    pub root_topic_id: Option<i64>,
    pub concept_id: Option<i64>,
    pub note_group_id: i64,
    pub sort_order: i64,
    pub title: String,
    pub priority: f64,
    pub status: String,
    pub interval_days: f64,
    pub repetitions: i64,
    pub lapses: i64,
    pub a_factor: f64,
    pub daily_topic_quota: Option<i64>,
    pub daily_item_quota: Option<i64>,
    pub cached_p_imm: Option<f64>,
}

#[derive(Clone, Debug, Serialize)]
pub struct NodeFull {
    pub id: i64,
    pub sm_element_id: Option<i64>,
    pub node_type: String,
    pub parent_id: Option<i64>,
    pub root_topic_id: Option<i64>,
    pub concept_id: Option<i64>,
    pub note_group_id: i64,
    pub sort_order: i64,
    pub title: String,
    pub content_html: String,
    pub answer_html: String,
    pub priority: f64,
    pub status: String,
    pub interval_days: f64,
    pub repetitions: i64,
    pub lapses: i64,
    pub a_factor: f64,
    pub last_review_at: Option<String>,
    pub next_review_at: Option<String>,
    pub daily_topic_quota: Option<i64>,
    pub daily_item_quota: Option<i64>,
    pub cached_p_imm: Option<f64>,
}

#[derive(Clone, Debug, Serialize)]
pub struct LineageRef {
    pub id: i64,
    pub node_type: String,
    pub title: String,
}

#[derive(Clone, Debug, Serialize)]
pub struct LineageInfo {
    pub parent_id: Option<LineageRef>,
    pub root_topic_id: Option<LineageRef>,
    pub concept_id: Option<LineageRef>,
}

#[derive(Clone, Debug, Serialize)]
pub struct HighlightInfo {
    pub id: i64,
    pub child_node_id: i64,
    pub child_type: String,
    pub child_title: String,
    pub highlight_uid: String,
    pub selected_text: String,
}

#[derive(Clone, Debug, Serialize)]
pub struct NodeDetailResponse {
    pub node: NodeFull,
    pub lineage: LineageInfo,
    pub highlights: Vec<HighlightInfo>,
    pub live_p_imm: Option<f64>,
}

#[derive(Clone, Debug, Serialize)]
pub struct ConceptQuota {
    pub topic_quota: i64,
    pub item_quota: i64,
    pub topics_done_today: i64,
    pub items_done_today: i64,
}

#[derive(Clone, Debug, Serialize)]
pub struct TreeResponse {
    pub nodes: Vec<TreeNode>,
    pub concept_quotas: HashMap<String, ConceptQuota>,
}

#[derive(Clone, Debug, Serialize)]
pub struct QueueItem {
    pub node_id: i64,
    pub node_type: String,
    pub title: String,
    pub concept_id: Option<i64>,
    pub priority: f64,
    pub p_imm: Option<f64>,
    pub score: f64,
}

#[derive(Clone, Debug, Serialize)]
pub struct QueueResponse {
    pub queue: Vec<QueueItem>,
    pub due_item_count: usize,
    pub due_topic_count: usize,
    pub cooldown_deferred_count: usize,
    pub daily_capped_count: usize,
    pub desired_retention: f64,
    pub concept_quotas: HashMap<String, ConceptQuota>,
}

#[derive(Clone, Debug, Deserialize)]
pub struct CreateNodeInput {
    pub node_type: String,
    pub title: String,
    pub parent_id: Option<i64>,
    pub content_html: Option<String>,
    pub answer_html: Option<String>,
    pub priority: Option<f64>,
}

#[derive(Clone, Debug, Deserialize, Default)]
pub struct PatchNodeInput {
    pub title: Option<String>,
    pub content_html: Option<String>,
    pub answer_html: Option<String>,
    pub priority: Option<f64>,
    pub parent_id: Option<i64>,
    pub status: Option<String>,
    pub daily_topic_quota: Option<Option<i64>>,
    pub daily_item_quota: Option<Option<i64>>,
}

#[derive(Clone, Debug, Serialize)]
pub struct ReviewResult {
    pub node_id: i64,
    pub review_log_id: i64,
    pub grade_raw: i32,
    pub mapped_rating_1_4: i32,
    pub duration_ms: i64,
    pub duration_sanitized_ms: i64,
    pub is_timeout_replaced: bool,
    pub p_imm_before: f64,
    pub p_imm_after: f64,
}

#[derive(Clone, Debug, Serialize)]
pub struct UndoResult {
    pub kind: String,
    pub node_id: i64,
    pub restored_duration_ms: i64,
}

#[derive(Clone, Debug, Serialize)]
pub struct MappingsListResponse {
    pub active_profile: String,
    pub profiles: Vec<MappingProfile>,
}

struct PrevNodeState {
    status: String,
    interval_days: f64,
    repetitions: i64,
    lapses: i64,
    a_factor: f64,
    last_review_at: Option<String>,
    next_review_at: Option<String>,
    cached_p_imm: Option<f64>,
}

struct UndoEntry {
    kind: String,
    node_id: i64,
    root_topic_key: Option<i64>,
    was_decomposed: bool,
    review_log_id: i64,
    restored_duration_ms: i64,
    prev_state: PrevNodeState,
    rwkv_undo: Option<RwkvUndoHandle>,
    fb_undo: Option<FeatureUndoSnapshot>,
}

pub struct IncrementalReaderService {
    pub db: Database,
    pub model_dir: PathBuf,
    pub snapshot_path: PathBuf,
    pub engine: RwkvEngine,
    pub fb: RwkvFeatureBuilder,
    user_id: i64,
    undo_stack: Vec<UndoEntry>,
    dirty_state: bool,
    reviews_since_flush: usize,
    session_counter: usize,
    last_reviewed_item_id: Option<i64>,
    last_reviewed_item_ts: HashMap<i64, f64>,
    // High-speed in-memory p_imm cache: avoids re-scoring 18k cards on every flip!
    p_imm_cache: HashMap<i64, f64>,
    p_imm_cache_ts: Option<f64>,
    // Session-scoped sibling topic spreading & active decomposition tracking
    session_root_topic_reads: HashMap<i64, usize>,
    session_decomposed_topics: HashSet<i64>,
}

impl IncrementalReaderService {
    pub fn new(db_path: &Path, model_dir: &Path) -> Result<Self, String> {
        let db = Database::open_or_create(db_path)?;
        let _ = db.maybe_create_rolling_backup(10);
        let _ = db.rebuild_fts_if_needed();
        let snapshot_path = db_path
            .parent()
            .unwrap_or_else(|| Path::new("."))
            .join("rwkv_state.f32.bin");
        let engine = RwkvEngine::load(model_dir)?;
        let (_, fb) = replay_collection_history(&db, &engine, None, None, 1)?;

        Ok(Self {
            db,
            model_dir: model_dir.to_path_buf(),
            snapshot_path,
            engine,
            fb,
            user_id: 1,
            undo_stack: Vec::new(),
            dirty_state: false,
            reviews_since_flush: 0,
            session_counter: 0,
            last_reviewed_item_id: None,
            last_reviewed_item_ts: HashMap::new(),
            p_imm_cache: HashMap::new(),
            p_imm_cache_ts: None,
            session_root_topic_reads: HashMap::new(),
            session_decomposed_topics: HashSet::new(),
        })
    }

    pub fn invalidate_p_imm_cache(&mut self) {
        self.p_imm_cache.clear();
        self.p_imm_cache_ts = None;
    }

    pub fn flush_state_if_dirty(&mut self) -> Result<(), String> {
        if !self.dirty_state {
            return Ok(());
        }
        let profile = self.db.get_mapping_profile(None)?;
        let sha = self.engine.save_state_atomic(&self.snapshot_path)?;
        let conn = self.db.connect()?;
        let last_log_id: i64 = conn
            .query_row(
                "SELECT COALESCE(MAX(id), 0) FROM review_logs WHERE is_undone = 0",
                [],
                |r| r.get(0),
            )
            .unwrap_or(0);
        let _ = conn.execute(
            "INSERT INTO rwkv_state_snapshots (
                mapping_profile_id, snapshot_path, last_review_log_id,
                global_step_count, active_card_count, sha256
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            params![
                profile.id,
                self.snapshot_path.to_string_lossy().to_string(),
                last_log_id,
                self.engine.global_step_count() as i64,
                self.engine.stream_entity_count(0),
                sha
            ],
        );
        self.dirty_state = false;
        self.reviews_since_flush = 0;
        Ok(())
    }

    fn current_preset_id(&self) -> i64 {
        let desired_r = self
            .db
            .get_setting("desired_retention", json!(0.90))
            .as_f64()
            .unwrap_or(0.90);
        let prof_id = self
            .db
            .get_mapping_profile(None)
            .map(|p| p.id)
            .unwrap_or(1);
        compute_preset_id(desired_r, prof_id)
    }

    fn day_bounds_utc(dt: DateTime<Utc>) -> (String, String) {
        let start = Utc
            .with_ymd_and_hms(dt.year(), dt.month(), dt.day(), 0, 0, 0)
            .unwrap();
        let end = start + Duration::days(1);
        (start.to_rfc3339(), end.to_rfc3339())
    }

    fn fetch_node_full(conn: &Connection, node_id: i64) -> Result<NodeFull, String> {
        conn.query_row(
            "SELECT id, sm_element_id, node_type, parent_id, root_topic_id, concept_id,
                    note_group_id, sort_order, title, content_html, answer_html,
                    priority, status, interval_days, repetitions, lapses, a_factor,
                    last_review_at, next_review_at, daily_topic_quota, daily_item_quota, cached_p_imm
             FROM knowledge_nodes WHERE id = ?1",
            params![node_id],
            |r| {
                Ok(NodeFull {
                    id: r.get(0)?,
                    sm_element_id: r.get(1)?,
                    node_type: r.get(2)?,
                    parent_id: r.get(3)?,
                    root_topic_id: r.get(4)?,
                    concept_id: r.get(5)?,
                    note_group_id: r.get(6)?,
                    sort_order: r.get(7)?,
                    title: r.get(8)?,
                    content_html: r.get(9)?,
                    answer_html: r.get(10)?,
                    priority: r.get(11)?,
                    status: r.get(12)?,
                    interval_days: r.get(13)?,
                    repetitions: r.get(14)?,
                    lapses: r.get(15)?,
                    a_factor: r.get(16)?,
                    last_review_at: r.get(17)?,
                    next_review_at: r.get(18)?,
                    daily_topic_quota: r.get(19)?,
                    daily_item_quota: r.get(20)?,
                    cached_p_imm: r.get(21)?,
                })
            },
        )
        .map_err(|e| format!("Node {} not found: {}", node_id, e))
    }

    pub fn get_concept_quotas(&self, dt: DateTime<Utc>) -> Result<HashMap<String, ConceptQuota>, String> {
        let def_t = self
            .db
            .get_setting("default_daily_topic_quota", json!(20))
            .as_i64()
            .unwrap_or(20);
        let def_i = self
            .db
            .get_setting("default_daily_item_quota", json!(100))
            .as_i64()
            .unwrap_or(100);
        let (day_start, day_end) = Self::day_bounds_utc(dt);

        let conn = self.db.connect()?;
        let mut quotas: HashMap<i64, ConceptQuota> = HashMap::new();
        quotas.insert(
            0,
            ConceptQuota {
                topic_quota: def_t,
                item_quota: def_i,
                topics_done_today: 0,
                items_done_today: 0,
            },
        );

        {
            let mut stmt = conn
                .prepare("SELECT id, daily_topic_quota, daily_item_quota FROM knowledge_nodes WHERE node_type = 'concept' AND status != 'deleted'")
                .map_err(|e| e.to_string())?;
            let rows = stmt
                .query_map([], |r| {
                    Ok((
                        r.get::<_, i64>(0)?,
                        r.get::<_, Option<i64>>(1)?,
                        r.get::<_, Option<i64>>(2)?,
                    ))
                })
                .map_err(|e| e.to_string())?;
            for (cid, tq, iq) in rows.flatten() {
                quotas.insert(
                    cid,
                    ConceptQuota {
                        topic_quota: tq.unwrap_or(def_t),
                        item_quota: iq.unwrap_or(def_i),
                        topics_done_today: 0,
                        items_done_today: 0,
                    },
                );
            }
        }

        {
            let mut stmt = conn
                .prepare(
                    "SELECT COALESCE(n.concept_id, 0) AS cid, r.action_type, COUNT(*) AS cnt
                     FROM review_logs r
                     JOIN knowledge_nodes n ON r.node_id = n.id
                     WHERE r.is_undone = 0
                       AND r.source = 'live'
                       AND r.reviewed_at >= ?1 AND r.reviewed_at < ?2
                     GROUP BY COALESCE(n.concept_id, 0), r.action_type",
                )
                .map_err(|e| e.to_string())?;
            let rows = stmt
                .query_map(params![day_start, day_end], |r| {
                    Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?, r.get::<_, i64>(2)?))
                })
                .map_err(|e| e.to_string())?;
            for (cid, act, cnt) in rows.flatten() {
                let entry = quotas.entry(cid).or_insert(ConceptQuota {
                    topic_quota: def_t,
                    item_quota: def_i,
                    topics_done_today: 0,
                    items_done_today: 0,
                });
                if act == "review" {
                    entry.items_done_today += cnt;
                } else {
                    entry.topics_done_today += cnt;
                }
            }
        }

        Ok(quotas
            .into_iter()
            .map(|(k, v)| (k.to_string(), v))
            .collect())
    }

    pub fn get_tree(&self) -> Result<TreeResponse, String> {
        let quotas = self.get_concept_quotas(Utc::now())?;
        let conn = self.db.connect()?;
        let mut stmt = conn
            .prepare(
                "SELECT id, sm_element_id, node_type, parent_id, root_topic_id, concept_id,
                        note_group_id, sort_order, title, priority, status,
                        interval_days, repetitions, lapses, a_factor,
                        daily_topic_quota, daily_item_quota, cached_p_imm
                 FROM knowledge_nodes
                 WHERE status != 'deleted'
                 ORDER BY sort_order ASC, id ASC",
            )
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map([], |r| {
                Ok(TreeNode {
                    id: r.get(0)?,
                    sm_element_id: r.get(1)?,
                    node_type: r.get(2)?,
                    parent_id: r.get(3)?,
                    root_topic_id: r.get(4)?,
                    concept_id: r.get(5)?,
                    note_group_id: r.get(6)?,
                    sort_order: r.get(7)?,
                    title: r.get(8)?,
                    priority: r.get(9)?,
                    status: r.get(10)?,
                    interval_days: r.get(11)?,
                    repetitions: r.get(12)?,
                    lapses: r.get(13)?,
                    a_factor: r.get(14)?,
                    daily_topic_quota: r.get(15)?,
                    daily_item_quota: r.get(16)?,
                    cached_p_imm: r.get(17)?,
                })
            })
            .map_err(|e| e.to_string())?;
        Ok(TreeResponse {
            nodes: rows.flatten().collect(),
            concept_quotas: quotas,
        })
    }

    pub fn get_node_detail(&self, node_id: i64) -> Result<NodeDetailResponse, String> {
        let conn = self.db.connect()?;
        let mut node = Self::fetch_node_full(&conn, node_id)?;

        let fetch_ref = |id_opt: Option<i64>| -> Option<LineageRef> {
            let rid = id_opt?;
            conn.query_row(
                "SELECT id, node_type, title FROM knowledge_nodes WHERE id = ?1",
                params![rid],
                |r| {
                    Ok(LineageRef {
                        id: r.get(0)?,
                        node_type: r.get(1)?,
                        title: r.get(2)?,
                    })
                },
            )
            .ok()
        };

        let lineage = LineageInfo {
            parent_id: fetch_ref(node.parent_id),
            root_topic_id: fetch_ref(node.root_topic_id),
            concept_id: fetch_ref(node.concept_id),
        };

        let mut stmt = conn
            .prepare(
                "SELECT h.id, h.child_node_id, c.node_type, c.title, h.highlight_uid, h.selected_text
                 FROM extract_highlights h
                 JOIN knowledge_nodes c ON h.child_node_id = c.id
                 WHERE h.parent_node_id = ?1
                 ORDER BY h.id ASC",
            )
            .map_err(|e| e.to_string())?;
        let highlights: Vec<HighlightInfo> = stmt
            .query_map(params![node_id], |r| {
                Ok(HighlightInfo {
                    id: r.get(0)?,
                    child_node_id: r.get(1)?,
                    child_type: r.get(2)?,
                    child_title: r.get(3)?,
                    highlight_uid: r.get(4)?,
                    selected_text: r.get(5)?,
                })
            })
            .map_err(|e| e.to_string())?
            .flatten()
            .collect();

        let live_p_imm = if node.node_type == "item" && node.status != "deleted" {
            let preset_id = self.current_preset_id();
            let now_ts = Utc::now().timestamp() as f64;
            let deck_id = node.concept_id.unwrap_or(0);
            let note_id = if node.note_group_id > 0 {
                node.note_group_id
            } else {
                node.id
            };
            let q = self
                .fb
                .build_query_features(node.id, deck_id, note_id, preset_id, now_ts, 0);
            let ids = [node.id, deck_id, note_id, preset_id, self.user_id];
            let p = self.engine.step(&q, &ids, true)?.p_imm as f64;
            node.cached_p_imm = Some(p);
            Some(p)
        } else {
            None
        };

        Ok(NodeDetailResponse {
            node,
            lineage,
            highlights,
            live_p_imm,
        })
    }

    pub fn create_node(&mut self, inp: CreateNodeInput) -> Result<NodeFull, String> {
        let prio = inp.priority.unwrap_or(50.0).clamp(0.0, 100.0);
        let conn = self.db.connect()?;
        let (concept_id, root_topic_id) = if let Some(pid) = inp.parent_id {
            let parent = Self::fetch_node_full(&conn, pid)?;
            let rt = parent
                .root_topic_id
                .or_else(|| if parent.node_type == "topic" { Some(parent.id) } else { None });
            (parent.concept_id, rt)
        } else {
            (None, None)
        };

        conn.execute(
            "INSERT INTO knowledge_nodes (
                node_type, parent_id, root_topic_id, concept_id, note_group_id,
                title, content_html, answer_html, priority
             ) VALUES (?1, ?2, ?3, ?4, 0, ?5, ?6, ?7, ?8)",
            params![
                inp.node_type,
                inp.parent_id,
                root_topic_id,
                concept_id,
                inp.title,
                inp.content_html.unwrap_or_default(),
                inp.answer_html.unwrap_or_default(),
                prio
            ],
        )
        .map_err(|e| e.to_string())?;
        let nid = conn.last_insert_rowid();

        let eff_concept = if inp.node_type == "concept" {
            Some(nid)
        } else {
            concept_id
        };
        let eff_rt = root_topic_id.or_else(|| if inp.node_type == "topic" { Some(nid) } else { None });
        let ngid = if inp.node_type == "item" {
            inp.parent_id.unwrap_or(nid)
        } else {
            nid
        };
        conn.execute(
            "UPDATE knowledge_nodes SET concept_id = ?1, root_topic_id = ?2, note_group_id = ?3 WHERE id = ?4",
            params![eff_concept, eff_rt, ngid, nid],
        )
        .map_err(|e| e.to_string())?;

        if inp.node_type == "item" {
            self.p_imm_cache.remove(&nid);
        }
        let created = Self::fetch_node_full(&conn, nid)?;
        Database::sync_fts_node(&conn, created.id, &created.title, &created.content_html, &created.answer_html);
        Ok(created)
    }

    pub fn update_node(&mut self, node_id: i64, inp: PatchNodeInput) -> Result<NodeFull, String> {
        let conn = self.db.connect()?;
        let cur = Self::fetch_node_full(&conn, node_id)?;

        let title = inp.title.unwrap_or(cur.title);
        let content_html = inp.content_html.unwrap_or(cur.content_html);
        let answer_html = inp.answer_html.unwrap_or(cur.answer_html);
        let priority = inp.priority.unwrap_or(cur.priority).clamp(0.0, 100.0);
        let status = inp.status.unwrap_or(cur.status);
        let daily_topic_quota = match inp.daily_topic_quota {
            Some(v) => v,
            None => cur.daily_topic_quota,
        };
        let daily_item_quota = match inp.daily_item_quota {
            Some(v) => v,
            None => cur.daily_item_quota,
        };

        let mut parent_id = cur.parent_id;
        let mut concept_id = cur.concept_id;
        let mut root_topic_id = cur.root_topic_id;
        if let Some(new_pid) = inp.parent_id {
            if new_pid == node_id {
                return Err("Cannot reparent node to itself".to_string());
            }
            let np = Self::fetch_node_full(&conn, new_pid)?;
            parent_id = Some(new_pid);
            if cur.node_type != "concept" {
                concept_id = np.concept_id;
            }
            if cur.node_type == "item" {
                root_topic_id = np
                    .root_topic_id
                    .or_else(|| if np.node_type == "topic" { Some(np.id) } else { None });
            }
        }

        conn.execute(
            "UPDATE knowledge_nodes
             SET title = ?1, content_html = ?2, answer_html = ?3, priority = ?4,
                 parent_id = ?5, concept_id = ?6, root_topic_id = ?7, status = ?8,
                 daily_topic_quota = ?9, daily_item_quota = ?10,
                 updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
             WHERE id = ?11",
            params![
                title,
                content_html,
                answer_html,
                priority,
                parent_id,
                concept_id,
                root_topic_id,
                status,
                daily_topic_quota,
                daily_item_quota,
                node_id
            ],
        )
        .map_err(|e| e.to_string())?;
        let updated = Self::fetch_node_full(&conn, node_id)?;
        Database::sync_fts_node(&conn, updated.id, &updated.title, &updated.content_html, &updated.answer_html);
        Ok(updated)
    }


    pub fn reorder_node(&mut self, node_id: i64, target_id: i64, position: &str) -> Result<(), String> {
        if node_id == target_id {
            return Ok(());
        }
        let mut conn = self.db.connect()?;
        let dragged = Self::fetch_node_full(&conn, node_id)?;
        let target = Self::fetch_node_full(&conn, target_id)?;

        let new_parent_id = if position == "inside" {
            Some(target_id)
        } else {
            target.parent_id
        };

        // Cycle protection: ensure new_parent_id is not node_id or a descendant of node_id
        let mut walk = new_parent_id;
        let mut hops = 0;
        while let Some(pid) = walk {
            if pid == node_id {
                return Err("不能将节点移动到自身子节点下面".to_string());
            }
            hops += 1;
            if hops > 512 {
                break;
            }
            walk = conn
                .query_row(
                    "SELECT parent_id FROM knowledge_nodes WHERE id = ?1",
                    params![pid],
                    |r| r.get::<_, Option<i64>>(0),
                )
                .ok()
                .flatten();
        }

        let (new_concept_id, new_root_topic_id) = if let Some(pid) = new_parent_id {
            let np = Self::fetch_node_full(&conn, pid)?;
            let cid = if dragged.node_type == "concept" {
                dragged.concept_id
            } else {
                np.concept_id
            };
            let rt = if dragged.node_type == "item" {
                np.root_topic_id
                    .or_else(|| if np.node_type == "topic" { Some(np.id) } else { None })
            } else {
                dragged.root_topic_id
            };
            (cid, rt)
        } else {
            (
                if dragged.node_type == "concept" { Some(node_id) } else { None },
                if dragged.node_type == "topic" { Some(node_id) } else { None },
            )
        };

        let tx = conn.transaction().map_err(|e| e.to_string())?;
        tx.execute(
            "UPDATE knowledge_nodes
             SET parent_id = ?1, concept_id = ?2, root_topic_id = ?3,
                 updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
             WHERE id = ?4",
            params![new_parent_id, new_concept_id, new_root_topic_id, node_id],
        )
        .map_err(|e| e.to_string())?;

        // Collect all sibling IDs under new_parent_id excluding node_id
        let mut siblings: Vec<i64> = if let Some(pid) = new_parent_id {
            let mut stmt = tx
                .prepare(
                    "SELECT id FROM knowledge_nodes
                     WHERE parent_id = ?1 AND status != 'deleted' AND id != ?2
                     ORDER BY sort_order ASC, id ASC",
                )
                .map_err(|e| e.to_string())?;
            let rows = stmt
                .query_map(params![pid, node_id], |r| r.get::<_, i64>(0))
                .map_err(|e| e.to_string())?;
            rows.flatten().collect()
        } else {
            let mut stmt = tx
                .prepare(
                    "SELECT id FROM knowledge_nodes
                     WHERE parent_id IS NULL AND status != 'deleted' AND id != ?1
                     ORDER BY sort_order ASC, id ASC",
                )
                .map_err(|e| e.to_string())?;
            let rows = stmt
                .query_map(params![node_id], |r| r.get::<_, i64>(0))
                .map_err(|e| e.to_string())?;
            rows.flatten().collect()
        };

        if position == "inside" {
            siblings.push(node_id);
        } else if let Some(idx) = siblings.iter().position(|&id| id == target_id) {
            let insert_at = if position == "before" { idx } else { idx + 1 };
            siblings.insert(insert_at, node_id);
        } else {
            siblings.push(node_id);
        }

        {
            let mut upd = tx
                .prepare("UPDATE knowledge_nodes SET sort_order = ?1 WHERE id = ?2")
                .map_err(|e| e.to_string())?;
            for (idx, sid) in siblings.iter().enumerate() {
                upd.execute(params![idx as i64, sid])
                    .map_err(|e| e.to_string())?;
            }
        }

        tx.commit().map_err(|e| e.to_string())?;
        Ok(())
    }

    pub fn create_extract(&mut self, parent_topic_id: i64, selected_text: &str) -> Result<NodeFull, String> {
        let sel = selected_text.trim();
        if sel.is_empty() {
            return Err("Selected text is empty".to_string());
        }
        let conn = self.db.connect()?;
        let parent = Self::fetch_node_full(&conn, parent_topic_id)?;
        let title: String = sel.chars().take(80).collect();
        let rt = parent
            .root_topic_id
            .or_else(|| if parent.node_type == "topic" { Some(parent.id) } else { None });

        conn.execute(
            "INSERT INTO knowledge_nodes (
                node_type, parent_id, root_topic_id, concept_id, note_group_id,
                title, content_html, answer_html, priority, a_factor
             ) VALUES ('topic', ?1, ?2, ?3, 0, ?4, ?5, '', ?6, ?7)",
            params![
                parent_topic_id,
                rt,
                parent.concept_id,
                title,
                format!("<p>{}</p>", sel),
                parent.priority,
                parent.a_factor
            ],
        )
        .map_err(|e| e.to_string())?;
        let child_id = conn.last_insert_rowid();
        conn.execute(
            "UPDATE knowledge_nodes SET note_group_id = ?1, root_topic_id = COALESCE(root_topic_id, ?1) WHERE id = ?1",
            params![child_id],
        )
        .map_err(|e| e.to_string())?;

        let hl_uid = format!("ext-{}", &Uuid::new_v4().simple().to_string()[..12]);
        if parent.content_html.contains(sel) {
            let updated = parent.content_html.replacen(
                sel,
                &format!(
                    "<mark class=\"ir-extract\" data-hl-id=\"{}\" data-child-id=\"{}\">{}</mark>",
                    hl_uid, child_id, sel
                ),
                1,
            );
            let _ = conn.execute(
                "UPDATE knowledge_nodes SET content_html = ?1, updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now') WHERE id = ?2",
                params![updated, parent_topic_id],
            );
        }
        let _ = conn.execute(
            "INSERT INTO extract_highlights (parent_node_id, child_node_id, highlight_uid, selected_text)
             VALUES (?1, ?2, ?3, ?4)",
            params![parent_topic_id, child_id, hl_uid, sel],
        );
        self.session_decomposed_topics.insert(parent_topic_id);
        let child = Self::fetch_node_full(&conn, child_id)?;
        Database::sync_fts_node(&conn, child.id, &child.title, &child.content_html, &child.answer_html);
        if let Ok(p_after) = Self::fetch_node_full(&conn, parent_topic_id) {
            Database::sync_fts_node(&conn, p_after.id, &p_after.title, &p_after.content_html, &p_after.answer_html);
        }
        Ok(child)
    }

    pub fn create_cloze(&mut self, parent_topic_id: i64, selected_text: &str) -> Result<NodeFull, String> {
        let sel = selected_text.trim();
        if sel.is_empty() {
            return Err("Selected text is empty".to_string());
        }
        let conn = self.db.connect()?;
        let parent = Self::fetch_node_full(&conn, parent_topic_id)?;
        let question_html = if parent.content_html.contains(sel) {
            parent
                .content_html
                .replacen(sel, "<span class=\"cloze-blank\">[...]</span>", 1)
        } else {
            format!(
                "{}<p><span class=\"cloze-blank\">[...]</span></p>",
                parent.content_html
            )
        };
        let title: String = format!("Cloze: {}", sel).chars().take(80).collect();
        let rt = parent
            .root_topic_id
            .or_else(|| if parent.node_type == "topic" { Some(parent.id) } else { None });

        conn.execute(
            "INSERT INTO knowledge_nodes (
                node_type, parent_id, root_topic_id, concept_id, note_group_id,
                title, content_html, answer_html, priority, a_factor
             ) VALUES ('item', ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
            params![
                parent_topic_id,
                rt,
                parent.concept_id,
                parent_topic_id, // shared note_group_id for sibling Clozes!
                title,
                question_html,
                format!("<p><b>{}</b></p>", sel),
                parent.priority,
                parent.a_factor
            ],
        )
        .map_err(|e| e.to_string())?;
        let child_id = conn.last_insert_rowid();

        let hl_uid = format!("clz-{}", &Uuid::new_v4().simple().to_string()[..12]);
        if parent.content_html.contains(sel) {
            let updated = parent.content_html.replacen(
                sel,
                &format!(
                    "<mark class=\"ir-cloze\" data-hl-id=\"{}\" data-child-id=\"{}\">{}</mark>",
                    hl_uid, child_id, sel
                ),
                1,
            );
            let _ = conn.execute(
                "UPDATE knowledge_nodes SET content_html = ?1, updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now') WHERE id = ?2",
                params![updated, parent_topic_id],
            );
        }
        let _ = conn.execute(
            "INSERT INTO extract_highlights (parent_node_id, child_node_id, highlight_uid, selected_text)
             VALUES (?1, ?2, ?3, ?4)",
            params![parent_topic_id, child_id, hl_uid, sel],
        );
        self.p_imm_cache.remove(&child_id);
        self.session_decomposed_topics.insert(parent_topic_id);
        let child = Self::fetch_node_full(&conn, child_id)?;
        Database::sync_fts_node(&conn, child.id, &child.title, &child.content_html, &child.answer_html);
        if let Ok(p_after) = Self::fetch_node_full(&conn, parent_topic_id) {
            Database::sync_fts_node(&conn, p_after.id, &p_after.title, &p_after.content_html, &p_after.answer_html);
        }
        Ok(child)
    }

    pub fn get_queue(&mut self, limit: usize, force_recompute: bool) -> Result<QueueResponse, String> {
        let dt = Utc::now();
        let ts = dt.timestamp() as f64;
        let desired_r = self
            .db
            .get_setting("desired_retention", json!(0.90))
            .as_f64()
            .unwrap_or(0.90);
        let ratio = self
            .db
            .get_setting("topic_item_ratio", json!({"topics": 1, "items": 3}));
        let ratio_t = ratio.get("topics").and_then(|v| v.as_u64()).unwrap_or(1) as usize;
        let ratio_i = ratio.get("items").and_then(|v| v.as_u64()).unwrap_or(3) as usize;
        let cooldown_sec = self
            .db
            .get_setting("item_cooldown_seconds", json!(120))
            .as_f64()
            .unwrap_or(120.0);
        let max_daily_per_item = self
            .db
            .get_setting("max_daily_reviews_per_item", json!(8))
            .as_i64()
            .unwrap_or(8);
        let item_prio_w = self
            .db
            .get_setting("item_priority_weight", json!(0.50))
            .as_f64()
            .unwrap_or(0.50)
            .clamp(0.0, 1.0);
        let item_sort_mode = self
            .db
            .get_setting("item_sort_mode", json!("backlog_rescue"))
            .as_str()
            .unwrap_or("backlog_rescue")
            .to_string();
        let topic_prio_w = self
            .db
            .get_setting("topic_priority_weight", json!(0.65))
            .as_f64()
            .unwrap_or(0.65)
            .clamp(0.0, 1.0);
        let topic_jitter_on = self
            .db
            .get_setting("topic_daily_jitter", json!(true))
            .as_bool()
            .unwrap_or(true);
        let dyn_r_enabled = self
            .db
            .get_setting("dynamic_retention_enabled", json!(true))
            .as_bool()
            .unwrap_or(true);
        let dyn_r_max_raw = self
            .db
            .get_setting("dynamic_retention_max", json!(0.94))
            .as_f64()
            .unwrap_or(0.94)
            .clamp(0.60, 0.99);
        let dyn_r_min_raw = self
            .db
            .get_setting("dynamic_retention_min", json!(0.80))
            .as_f64()
            .unwrap_or(0.80)
            .clamp(0.50, 0.98);
        let (dyn_r_max, dyn_r_min) = if dyn_r_max_raw >= dyn_r_min_raw {
            (dyn_r_max_raw, dyn_r_min_raw)
        } else {
            (dyn_r_min_raw, dyn_r_max_raw)
        };
        let target_r_for = |priority: f64| -> f64 {
            if !dyn_r_enabled {
                return desired_r;
            }
            let p_frac = priority.clamp(0.0, 100.0) / 100.0;
            (dyn_r_max - p_frac * (dyn_r_max - dyn_r_min)).clamp(0.50, 0.99)
        };
        let day_seed = (ts / 86400.0).floor() as u64;
        let daily_jitter = |node_id: i64| -> f64 {
            if !topic_jitter_on {
                return 0.0;
            }
            // Deterministic splitmix64 daily perturbation in [-0.02, +0.02]
            let mut z = (node_id as u64)
                .wrapping_mul(0x9E3779B97F4A7C15)
                ^ day_seed.wrapping_mul(0xBF58476D1CE4E5B9);
            z = (z ^ (z >> 30)).wrapping_mul(0xBF58476D1CE4E5B9);
            z = (z ^ (z >> 27)).wrapping_mul(0x94D049BB133111EB);
            z ^= z >> 31;
            let u = ((z >> 11) as f64) / ((1u64 << 53) as f64); // [0.0, 1.0)
            (u * 2.0 - 1.0) * 0.02
        };

        let quotas = self.get_concept_quotas(dt)?;
        let (day_start, day_end) = Self::day_bounds_utc(dt);

        // Lightweight metadata-only queries (NO content_html / answer_html!)
        let conn = self.db.connect()?;
        let mut today_item_stats: HashMap<i64, (i64, f64)> = HashMap::new();
        {
            let mut stmt = conn
                .prepare(
                    "SELECT node_id, COUNT(*), MAX(reviewed_at)
                     FROM review_logs
                     WHERE is_undone = 0 AND action_type = 'review' AND source = 'live'
                       AND reviewed_at >= ?1 AND reviewed_at < ?2 AND node_id IS NOT NULL
                     GROUP BY node_id",
                )
                .map_err(|e| e.to_string())?;
            let rows = stmt
                .query_map(params![day_start, day_end], |r| {
                    Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?, r.get::<_, String>(2)?))
                })
                .map_err(|e| e.to_string())?;
            for (nid, cnt, max_at) in rows.flatten() {
                today_item_stats.insert(nid, (cnt, parse_iso_timestamp(&max_at)));
            }
        }

        struct LiteItem {
            id: i64,
            title: String,
            concept_id: Option<i64>,
            note_group_id: i64,
            priority: f64,
            repetitions: i64,
            last_review_at: Option<String>,
        }
        struct LiteTopic {
            id: i64,
            title: String,
            concept_id: Option<i64>,
            root_topic_id: Option<i64>,
            priority: f64,
            last_review_at: Option<String>,
            next_review_at: Option<String>,
            created_at: Option<String>,
        }

        let items: Vec<LiteItem> = {
            let mut stmt = conn
                .prepare(
                    "SELECT id, title, concept_id, note_group_id, priority, repetitions, last_review_at
                     FROM knowledge_nodes
                     WHERE node_type = 'item' AND status = 'active'",
                )
                .map_err(|e| e.to_string())?;
            let rows = stmt
                .query_map([], |r| {
                    Ok(LiteItem {
                        id: r.get(0)?,
                        title: r.get(1)?,
                        concept_id: r.get(2)?,
                        note_group_id: r.get(3)?,
                        priority: r.get(4)?,
                        repetitions: r.get(5)?,
                        last_review_at: r.get(6)?,
                    })
                })
                .map_err(|e| e.to_string())?;
            rows.flatten().collect()
        };

        let topics: Vec<LiteTopic> = {
            let mut stmt = conn
                .prepare(
                    "SELECT id, title, concept_id, root_topic_id, priority, last_review_at, next_review_at, created_at
                     FROM knowledge_nodes
                     WHERE node_type = 'topic' AND status IN ('active', 'postponed')",
                )
                .map_err(|e| e.to_string())?;
            let rows = stmt
                .query_map([], |r| {
                    Ok(LiteTopic {
                        id: r.get(0)?,
                        title: r.get(1)?,
                        concept_id: r.get(2)?,
                        root_topic_id: r.get(3)?,
                        priority: r.get(4)?,
                        last_review_at: r.get(5)?,
                        next_review_at: r.get(6)?,
                        created_at: r.get(7)?,
                    })
                })
                .map_err(|e| e.to_string())?;
            rows.flatten().collect()
        };

        // Recompute batch p_imm ONLY when cache is cold/stale (every 10 min) or missing items
        let cache_stale = force_recompute
            || self.p_imm_cache_ts.map(|t| (ts - t) >= P_IMM_CACHE_TTL_SECS).unwrap_or(true);
        let preset_id = self.current_preset_id();

        let to_eval: Vec<&LiteItem> = if cache_stale {
            items.iter().collect()
        } else {
            items
                .iter()
                .filter(|it| !self.p_imm_cache.contains_key(&it.id))
                .collect()
        };

        if !to_eval.is_empty() {
            let mut feats_flat = Vec::with_capacity(to_eval.len() * 92);
            let mut ids_flat = Vec::with_capacity(to_eval.len() * 5);
            for it in &to_eval {
                let deck_id = it.concept_id.unwrap_or(0);
                let note_id = if it.note_group_id > 0 { it.note_group_id } else { it.id };
                let f = self
                    .fb
                    .build_query_features(it.id, deck_id, note_id, preset_id, ts, 0);
                feats_flat.extend_from_slice(&f);
                ids_flat.extend_from_slice(&[it.id, deck_id, note_id, preset_id, self.user_id]);
            }
            let outs = self.engine.query_batch(&feats_flat, &ids_flat, to_eval.len())?;
            for (it, out) in to_eval.iter().zip(outs.iter()) {
                self.p_imm_cache.insert(it.id, out.p_imm as f64);
            }
            if cache_stale {
                self.p_imm_cache_ts = Some(ts);
            }
        }

        let default_q = quotas.get("0").cloned().unwrap_or(ConceptQuota {
            topic_quota: 20,
            item_quota: 100,
            topics_done_today: 0,
            items_done_today: 0,
        });
        let total_items_done_today: i64 = quotas.values().map(|v| v.items_done_today).sum();
        let total_topics_done_today: i64 = quotas.values().map(|v| v.topics_done_today).sum();
        let mut rem_global_item: i64 = (default_q.item_quota - total_items_done_today).max(0);
        let mut rem_global_topic: i64 = (default_q.topic_quota - total_topics_done_today).max(0);

        let mut due_items: Vec<QueueItem> = Vec::new();
        let mut cooldown_deferred_count = 0usize;
        let mut daily_capped_count = 0usize;

        for it in &items {
            if rem_global_item <= 0 {
                break;
            }
            let cid_key = it.concept_id.unwrap_or(0).to_string();
            let q_info = quotas.get(&cid_key).unwrap_or(&default_q);
            if q_info.items_done_today >= q_info.item_quota {
                continue;
            }
            let (cnt_today, last_log_ts) = today_item_stats.get(&it.id).copied().unwrap_or((0, 0.0));
            if cnt_today >= max_daily_per_item {
                daily_capped_count += 1;
                continue;
            }
            let last_seen = last_log_ts.max(self.last_reviewed_item_ts.get(&it.id).copied().unwrap_or(0.0));
            if last_seen > 0.0 && (ts - last_seen) < cooldown_sec {
                cooldown_deferred_count += 1;
                continue;
            }

            let p_f = self.p_imm_cache.get(&it.id).copied().unwrap_or(0.5);
            let is_new = it.repetitions == 0 && it.last_review_at.is_none();
            let item_r_target = target_r_for(it.priority);
            if is_new || p_f < item_r_target {
                let mut score = score_item_with_mode(
                    it.priority,
                    p_f,
                    item_r_target,
                    item_prio_w,
                    &item_sort_mode,
                );
                if self.last_reviewed_item_id == Some(it.id) {
                    score -= 0.15;
                }
                due_items.push(QueueItem {
                    node_id: it.id,
                    node_type: "item".to_string(),
                    title: it.title.clone(),
                    concept_id: it.concept_id,
                    priority: it.priority,
                    p_imm: Some(p_f),
                    score: (score * 1_000_000.0).round() / 1_000_000.0,
                });
            }
        }
        due_items.sort_by(|a, b| {
            b.score
                .partial_cmp(&a.score)
                .unwrap_or(std::cmp::Ordering::Equal)
                .then_with(|| a.priority.partial_cmp(&b.priority).unwrap_or(std::cmp::Ordering::Equal))
                .then_with(|| a.node_id.cmp(&b.node_id))
        });

        let mut due_topic_cands: Vec<&LiteTopic> = Vec::new();
        let mut due_topic_ref_ts: Vec<f64> = Vec::new();
        if rem_global_topic > 0 {
            for tp in &topics {
                let cid_key = tp.concept_id.unwrap_or(0).to_string();
                let q_info = quotas.get(&cid_key).unwrap_or(&default_q);
                if q_info.topics_done_today >= q_info.topic_quota {
                    continue;
                }
                if let Some(ref next_at) = tp.next_review_at {
                    if parse_iso_timestamp(next_at) > ts {
                        continue;
                    }
                }
                let ref_ts = topic_active_ref_ts(tp.last_review_at.as_deref(), tp.created_at.as_deref());
                due_topic_cands.push(tp);
                due_topic_ref_ts.push(ref_ts);
            }
        }
        let recency_ranks = compute_recency_ranks(&due_topic_ref_ts);
        let mut due_topics: Vec<QueueItem> = Vec::with_capacity(due_topic_cands.len());
        for (tp, &recency_rank) in due_topic_cands.iter().zip(recency_ranks.iter()) {
            let root_key = tp.root_topic_id.unwrap_or(tp.id);
            let sibling_hits = self.session_root_topic_reads.get(&root_key).copied().unwrap_or(0);
            let sibling_penalty = 0.25 * (sibling_hits as f64);
            let score = score_topic_recency(
                tp.priority,
                recency_rank,
                topic_prio_w,
                daily_jitter(tp.id),
                sibling_penalty,
            );
            due_topics.push(QueueItem {
                node_id: tp.id,
                node_type: "topic".to_string(),
                title: tp.title.clone(),
                concept_id: tp.concept_id,
                priority: tp.priority,
                p_imm: None,
                score: (score * 1_000_000.0).round() / 1_000_000.0,
            });
        }
        due_topics.sort_by(|a, b| {
            b.score
                .partial_cmp(&a.score)
                .unwrap_or(std::cmp::Ordering::Equal)
                .then_with(|| a.priority.partial_cmp(&b.priority).unwrap_or(std::cmp::Ordering::Equal))
                .then_with(|| a.node_id.cmp(&b.node_id))
        });

        let mut rem_item_q: HashMap<String, i64> = quotas
            .iter()
            .map(|(k, v)| (k.clone(), (v.item_quota - v.items_done_today).max(0)))
            .collect();
        let mut rem_topic_q: HashMap<String, i64> = quotas
            .iter()
            .map(|(k, v)| (k.clone(), (v.topic_quota - v.topics_done_today).max(0)))
            .collect();

        let mut queue = Vec::with_capacity(limit);
        let mut i_idx = 0usize;
        let mut t_idx = 0usize;
        let cycle_len = (ratio_i + ratio_t).max(1);
        let mut step = self.session_counter;

        while queue.len() < limit {
            let want_item = (step % cycle_len) < ratio_i;
            let mut picked: Option<QueueItem>;

            let pick_item = |idx: &mut usize, rem: &mut HashMap<String, i64>, g_rem: &mut i64| -> Option<QueueItem> {
                if *g_rem <= 0 {
                    return None;
                }
                while *idx < due_items.len() {
                    let cand = &due_items[*idx];
                    *idx += 1;
                    let key = cand.concept_id.unwrap_or(0).to_string();
                    let cur = rem.get(&key).copied().unwrap_or_else(|| *rem.get("0").unwrap_or(&0));
                    if cur > 0 {
                        rem.insert(key, cur - 1);
                        *g_rem -= 1;
                        return Some(cand.clone());
                    }
                }
                None
            };
            let pick_topic = |idx: &mut usize, rem: &mut HashMap<String, i64>, g_rem: &mut i64| -> Option<QueueItem> {
                if *g_rem <= 0 {
                    return None;
                }
                while *idx < due_topics.len() {
                    let cand = &due_topics[*idx];
                    *idx += 1;
                    let key = cand.concept_id.unwrap_or(0).to_string();
                    let cur = rem.get(&key).copied().unwrap_or_else(|| *rem.get("0").unwrap_or(&0));
                    if cur > 0 {
                        rem.insert(key, cur - 1);
                        *g_rem -= 1;
                        return Some(cand.clone());
                    }
                }
                None
            };

            if ratio_i == 0 && ratio_t > 0 {
                picked = pick_topic(&mut t_idx, &mut rem_topic_q, &mut rem_global_topic);
            } else if ratio_t == 0 && ratio_i > 0 {
                picked = pick_item(&mut i_idx, &mut rem_item_q, &mut rem_global_item);
            } else if want_item {
                picked = pick_item(&mut i_idx, &mut rem_item_q, &mut rem_global_item);
                if picked.is_none() {
                    picked = pick_topic(&mut t_idx, &mut rem_topic_q, &mut rem_global_topic);
                }
            } else {
                picked = pick_topic(&mut t_idx, &mut rem_topic_q, &mut rem_global_topic);
                if picked.is_none() {
                    picked = pick_item(&mut i_idx, &mut rem_item_q, &mut rem_global_item);
                }
            }

            match picked {
                Some(p) => {
                    queue.push(p);
                    step += 1;
                }
                None => break,
            }
        }

        Ok(QueueResponse {
            queue,
            due_item_count: due_items.len(),
            due_topic_count: due_topics.len(),
            cooldown_deferred_count,
            daily_capped_count,
            desired_retention: desired_r,
            concept_quotas: quotas,
        })
    }

    fn lookup_group_median_duration(
        conn: &Connection,
        note_group_id: i64,
        concept_id: Option<i64>,
        grade_raw: i32,
        cap_ms: i64,
    ) -> Option<i64> {
        let mut vals: Vec<i64> = Vec::new();
        if let Ok(mut stmt) = conn.prepare(
            "SELECT r.duration_sanitized_ms
             FROM review_logs r
             JOIN knowledge_nodes n ON r.node_id = n.id
             WHERE r.is_undone = 0 AND r.action_type = 'review'
               AND r.is_timeout_replaced = 0 AND r.duration_sanitized_ms > 0
               AND r.duration_sanitized_ms <= ?1 AND r.grade_raw = ?2 AND n.note_group_id = ?3",
        ) {
            if let Ok(rows) = stmt.query_map(params![cap_ms, grade_raw, note_group_id], |r| r.get::<_, i64>(0)) {
                vals.extend(rows.flatten());
            }
        }
        if vals.is_empty() {
            if let Some(cid) = concept_id {
                if let Ok(mut stmt) = conn.prepare(
                    "SELECT r.duration_sanitized_ms
                     FROM review_logs r
                     JOIN knowledge_nodes n ON r.node_id = n.id
                     WHERE r.is_undone = 0 AND r.action_type = 'review'
                       AND r.is_timeout_replaced = 0 AND r.duration_sanitized_ms > 0
                       AND r.duration_sanitized_ms <= ?1 AND r.grade_raw = ?2 AND n.concept_id = ?3",
                ) {
                    if let Ok(rows) = stmt.query_map(params![cap_ms, grade_raw, cid], |r| r.get::<_, i64>(0)) {
                        vals.extend(rows.flatten());
                    }
                }
            }
        }
        if vals.is_empty() {
            return None;
        }
        vals.sort_unstable();
        let mid = vals.len() / 2;
        if vals.len() % 2 == 1 {
            Some(vals[mid])
        } else {
            Some((vals[mid - 1] + vals[mid]) / 2)
        }
    }

    pub fn review_item(&mut self, node_id: i64, grade_raw: i32, duration_ms: i64) -> Result<ReviewResult, String> {
        if !(0..=5).contains(&grade_raw) {
            return Err("grade_raw must be 0..5".to_string());
        }
        let raw_dur = duration_ms.max(0);
        let dt = Utc::now();
        let ts = dt.timestamp() as f64;
        let dt_iso = dt.to_rfc3339();
        let cap_ms = self
            .db
            .get_setting("duration_cap_ms", json!(MAX_DURATION_MS))
            .as_i64()
            .unwrap_or(MAX_DURATION_MS);
        let profile = self.db.get_mapping_profile(None)?;
        let rating_1_4 = *profile.mapping.get(&grade_raw).unwrap_or(&1);
        let preset_id = self.current_preset_id();

        let conn = self.db.connect()?;
        let node = Self::fetch_node_full(&conn, node_id)?;
        if node.node_type != "item" {
            return Err(format!("Node {} is not an item", node_id));
        }

        let fallback_med = Self::lookup_group_median_duration(
            &conn,
            node.note_group_id,
            node.concept_id,
            grade_raw,
            cap_ms,
        );
        let (dur_sanitized, is_timeout) = sanitize_duration_ms(Some(raw_dur), fallback_med, cap_ms);

        let prev_state = PrevNodeState {
            status: node.status.clone(),
            interval_days: node.interval_days,
            repetitions: node.repetitions,
            lapses: node.lapses,
            a_factor: node.a_factor,
            last_review_at: node.last_review_at.clone(),
            next_review_at: node.next_review_at.clone(),
            cached_p_imm: node.cached_p_imm,
        };

        let deck_id = node.concept_id.unwrap_or(0);
        let note_id = if node.note_group_id > 0 { node.note_group_id } else { node.id };
        let ids = [node.id, deck_id, note_id, preset_id, self.user_id];

        let q_feat = self
            .fb
            .build_query_features(node.id, deck_id, note_id, preset_id, ts, dur_sanitized);
        let p_imm_before = self.engine.step(&q_feat, &ids, true)?.p_imm as f64;

        let (u_feat, fb_undo) = self.fb.build_and_commit_update_features(
            node.id,
            deck_id,
            note_id,
            preset_id,
            ts,
            rating_1_4,
            dur_sanitized,
        );
        let (_, rwkv_undo) = self.engine.step_with_undo(&u_feat, &ids)?;

        let q_after = self
            .fb
            .build_query_features(node.id, deck_id, note_id, preset_id, ts + 1.0, 0);
        let p_imm_after = self.engine.step(&q_after, &ids, true)?.p_imm as f64;

        let new_reps = node.repetitions + 1;
        let new_lapses = node.lapses + if rating_1_4 == 1 { 1 } else { 0 };

        conn.execute(
            "INSERT INTO review_logs (
                node_id, sm_element_id, grade_raw, action_type,
                duration_ms, duration_sanitized_ms, is_timeout_replaced,
                p_imm_before, interval_before, priority_at_review,
                reviewed_at, source, is_undone
             ) VALUES (?1, ?2, ?3, 'review', ?4, ?5, ?6, ?7, ?8, ?9, ?10, 'live', 0)",
            params![
                node_id,
                node.sm_element_id,
                grade_raw,
                raw_dur,
                dur_sanitized,
                if is_timeout { 1 } else { 0 },
                p_imm_before,
                node.interval_days,
                node.priority,
                dt_iso
            ],
        )
        .map_err(|e| e.to_string())?;
        let log_id = conn.last_insert_rowid();

        conn.execute(
            "UPDATE knowledge_nodes
             SET repetitions = ?1, lapses = ?2, last_review_at = ?3,
                 cached_p_imm = ?4, cached_p_imm_at = ?3,
                 updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
             WHERE id = ?5",
            params![new_reps, new_lapses, dt_iso, p_imm_after, node_id],
        )
        .map_err(|e| e.to_string())?;

        // Update ONLY this single card in the in-memory p_imm cache -> <1ms!
        self.p_imm_cache.insert(node_id, p_imm_after);
        self.undo_stack.push(UndoEntry {
            kind: "item_review".to_string(),
            node_id,
            root_topic_key: None,
            was_decomposed: false,
            review_log_id: log_id,
            restored_duration_ms: raw_dur,
            prev_state,
            rwkv_undo: Some(rwkv_undo),
            fb_undo: Some(fb_undo),
        });
        self.dirty_state = true;
        self.reviews_since_flush += 1;
        self.session_counter += 1;
        self.last_reviewed_item_id = Some(node_id);
        self.last_reviewed_item_ts.insert(node_id, ts);
        if self.reviews_since_flush >= 50 {
            let _ = self.flush_state_if_dirty();
        }

        Ok(ReviewResult {
            node_id,
            review_log_id: log_id,
            grade_raw,
            mapped_rating_1_4: rating_1_4,
            duration_ms: raw_dur,
            duration_sanitized_ms: dur_sanitized,
            is_timeout_replaced: is_timeout,
            p_imm_before,
            p_imm_after,
        })
    }

    pub fn topic_action(&mut self, node_id: i64, action: &str, duration_ms: i64) -> Result<Value, String> {
        let dt = Utc::now();
        let dt_iso = dt.to_rfc3339();
        let raw_dur = duration_ms.max(0);
        let conn = self.db.connect()?;
        let node = Self::fetch_node_full(&conn, node_id)?;
        if node.node_type != "topic" {
            return Err(format!("Node {} is not a topic", node_id));
        }

        let prev_state = PrevNodeState {
            status: node.status.clone(),
            interval_days: node.interval_days,
            repetitions: node.repetitions,
            lapses: node.lapses,
            a_factor: node.a_factor,
            last_review_at: node.last_review_at.clone(),
            next_review_at: node.next_review_at.clone(),
            cached_p_imm: node.cached_p_imm,
        };

        let was_decomposed = if action == "next" {
            self.session_decomposed_topics.remove(&node_id)
        } else {
            false
        };
        let (act_type, new_status, new_ivl, new_reps, next_iso) = match action {
            "dismiss" => ("dismiss", "dismissed", node.interval_days, node.repetitions, None),
            "postpone" => {
                let next = (dt + Duration::days(1)).to_rfc3339();
                ("postpone", "postponed", node.interval_days.max(1.0), node.repetitions, Some(next))
            }
            _ => {
                let base = if node.interval_days > 0.0 { node.interval_days } else { 1.0 };
                // Adaptive interval: gentle quick revisit [1..3d] if actively decomposed via Extract/Cloze
                let ivl = if was_decomposed {
                    (base * 1.5).min(3.0).max(1.0)
                } else {
                    (base * node.a_factor.max(1.3)).min(3650.0)
                };
                let next = (dt + Duration::seconds((ivl * 86400.0) as i64)).to_rfc3339();
                ("topic_read", "active", ivl, node.repetitions + 1, Some(next))
            }
        };

        conn.execute(
            "INSERT INTO review_logs (
                node_id, sm_element_id, grade_raw, action_type,
                duration_ms, duration_sanitized_ms, is_timeout_replaced,
                interval_before, interval_after, priority_at_review,
                reviewed_at, source, is_undone
             ) VALUES (?1, ?2, NULL, ?3, ?4, ?4, 0, ?5, ?6, ?7, ?8, 'live', 0)",
            params![
                node_id,
                node.sm_element_id,
                act_type,
                raw_dur,
                node.interval_days,
                new_ivl,
                node.priority,
                dt_iso
            ],
        )
        .map_err(|e| e.to_string())?;
        let log_id = conn.last_insert_rowid();

        conn.execute(
            "UPDATE knowledge_nodes
             SET status = ?1, interval_days = ?2, repetitions = ?3,
                 last_review_at = ?4, next_review_at = ?5,
                 updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
             WHERE id = ?6",
            params![new_status, new_ivl, new_reps, dt_iso, next_iso, node_id],
        )
        .map_err(|e| e.to_string())?;

        let root_key = node.root_topic_id.unwrap_or(node.id);
        *self.session_root_topic_reads.entry(root_key).or_insert(0) += 1;

        self.undo_stack.push(UndoEntry {
            kind: "topic_action".to_string(),
            node_id,
            root_topic_key: Some(root_key),
            was_decomposed,
            review_log_id: log_id,
            restored_duration_ms: raw_dur,
            prev_state,
            rwkv_undo: None,
            fb_undo: None,
        });
        self.session_counter += 1;

        Ok(json!({
            "node_id": node_id,
            "action": action,
            "status": new_status,
            "interval_days": new_ivl,
            "was_decomposed": was_decomposed
        }))
    }

    pub fn undo_last(&mut self) -> Result<UndoResult, String> {
        let entry = self
            .undo_stack
            .pop()
            .ok_or_else(|| "Nothing to undo".to_string())?;

        if let Some(ref rwkv_u) = entry.rwkv_undo {
            self.engine.apply_undo(rwkv_u)?;
        }
        if let Some(fb_u) = entry.fb_undo {
            self.fb.rollback_update(fb_u);
        }

        let conn = self.db.connect()?;
        conn.execute(
            "UPDATE review_logs SET is_undone = 1 WHERE id = ?1",
            params![entry.review_log_id],
        )
        .map_err(|e| e.to_string())?;
        conn.execute(
            "UPDATE knowledge_nodes
             SET status = ?1, interval_days = ?2, repetitions = ?3, lapses = ?4,
                 a_factor = ?5, last_review_at = ?6, next_review_at = ?7, cached_p_imm = ?8,
                 updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
             WHERE id = ?9",
            params![
                entry.prev_state.status,
                entry.prev_state.interval_days,
                entry.prev_state.repetitions,
                entry.prev_state.lapses,
                entry.prev_state.a_factor,
                entry.prev_state.last_review_at,
                entry.prev_state.next_review_at,
                entry.prev_state.cached_p_imm,
                entry.node_id
            ],
        )
        .map_err(|e| e.to_string())?;

        if let Some(p) = entry.prev_state.cached_p_imm {
            self.p_imm_cache.insert(entry.node_id, p);
        } else {
            self.p_imm_cache.remove(&entry.node_id);
        }
        self.last_reviewed_item_ts.remove(&entry.node_id);
        if self.last_reviewed_item_id == Some(entry.node_id) {
            self.last_reviewed_item_id = None;
        }
        if let Some(rk) = entry.root_topic_key {
            if let Some(cnt) = self.session_root_topic_reads.get_mut(&rk) {
                if *cnt > 1 {
                    *cnt -= 1;
                } else {
                    self.session_root_topic_reads.remove(&rk);
                }
            }
        }
        if entry.was_decomposed {
            self.session_decomposed_topics.insert(entry.node_id);
        }
        self.dirty_state = true;

        Ok(UndoResult {
            kind: entry.kind,
            node_id: entry.node_id,
            restored_duration_ms: entry.restored_duration_ms,
        })
    }

    pub fn import_supermemo(
        &mut self,
        xml_path: &Path,
        history_path: Option<&Path>,
    ) -> Result<(ImportStats, ReplaySummary), String> {
        let stats = import_supermemo_files(&self.db, xml_path, history_path)?;
        let (replay, fb) = replay_collection_history(
            &self.db,
            &self.engine,
            None,
            Some(&self.snapshot_path),
            self.user_id,
        )?;
        self.fb = fb;
        self.undo_stack.clear();
        self.dirty_state = false;
        self.invalidate_p_imm_cache();
        let _ = self.db.rebuild_fts();
        Ok((stats, replay))
    }

    pub fn search_nodes(&self, query: &str, limit: usize) -> Result<Vec<SearchHit>, String> {
        self.db.search_nodes_fts(query, limit)
    }

    pub fn list_mappings(&self) -> Result<MappingsListResponse, String> {
        let active = self
            .db
            .get_setting("active_mapping_profile", json!("scheme_a_sm_official"))
            .as_str()
            .unwrap_or("scheme_a_sm_official")
            .to_string();
        let profiles = self.db.list_mapping_profiles()?;
        Ok(MappingsListResponse {
            active_profile: active,
            profiles,
        })
    }

    pub fn activate_mapping(&mut self, profile_name: &str) -> Result<ReplaySummary, String> {
        let _ = self.db.get_mapping_profile(Some(profile_name))?;
        self.db
            .set_setting("active_mapping_profile", &json!(profile_name))?;
        let (replay, fb) = replay_collection_history(
            &self.db,
            &self.engine,
            Some(profile_name),
            Some(&self.snapshot_path),
            self.user_id,
        )?;
        self.fb = fb;
        self.undo_stack.clear();
        self.dirty_state = false;
        self.invalidate_p_imm_cache();
        Ok(replay)
    }

    pub fn run_benchmark(&self) -> Result<BenchmarkComparison, String> {
        compare_mapping_profiles(&self.db, &self.model_dir, None, self.user_id)
    }
}


#[derive(Clone, Debug, Serialize)]
pub struct DailyActivityPoint {
    pub date: String,
    pub items: i64,
    pub topics: i64,
    pub duration_ms: i64,
}

#[derive(Clone, Debug, Serialize)]
pub struct BucketCount {
    pub label: String,
    pub count: i64,
}

#[derive(Clone, Debug, Serialize)]
pub struct ConceptStatRow {
    pub id: i64,
    pub title: String,
    pub topics: i64,
    pub items: i64,
    pub dismissed: i64,
    pub avg_priority: f64,
}

#[derive(Clone, Debug, Serialize)]
pub struct CollectionStats {
    pub total_nodes: i64,
    pub total_concepts: i64,
    pub total_topics: i64,
    pub total_items: i64,
    pub active_topics: i64,
    pub active_items: i64,
    pub dismissed_count: i64,
    pub total_reviews: i64,
    pub today_items: i64,
    pub today_topics: i64,
    pub today_duration_ms: i64,
    pub pass_rate: f64,
    pub daily_activity: Vec<DailyActivityPoint>,
    pub retention_buckets: Vec<BucketCount>,
    pub priority_buckets: Vec<BucketCount>,
    pub concept_breakdown: Vec<ConceptStatRow>,
}

#[derive(Clone, Debug, Serialize)]
pub struct ExportResult {
    pub output_path: String,
    pub format: String,
    pub node_count: usize,
    pub item_count: usize,
}

#[derive(Clone, Debug, Serialize)]
pub struct KopiaStagingInfo {
    pub staging_dir: String,
    pub db_backup_path: String,
    pub media_files_staged: usize,
    pub db_size_bytes: u64,
}

impl IncrementalReaderService {
    pub fn get_statistics(&self) -> Result<CollectionStats, String> {
        let conn = self.db.connect()?;
        let dt = Utc::now();
        let (day_start, day_end) = Self::day_bounds_utc(dt);

        let mut total_nodes = 0i64;
        let mut total_concepts = 0i64;
        let mut total_topics = 0i64;
        let mut total_items = 0i64;
        let mut active_topics = 0i64;
        let mut active_items = 0i64;
        let mut dismissed_count = 0i64;

        let mut p_buckets = [0i64; 4]; // 0-15, 15-40, 40-70, 70-100
        let mut r_buckets = [0i64; 5]; // <50, 50-70, 70-85, 85-90, 90+

        let mut concept_titles: HashMap<i64, String> = HashMap::new();
        let mut concept_agg: HashMap<i64, (i64, i64, i64, f64, i64)> = HashMap::new(); // (topics, items, dismissed, prio_sum, prio_cnt)

        {
            let mut stmt = conn
                .prepare(
                    "SELECT id, node_type, title, priority, status, concept_id, cached_p_imm
                     FROM knowledge_nodes
                     WHERE status != 'deleted'",
                )
                .map_err(|e| e.to_string())?;
            let rows = stmt
                .query_map([], |r| {
                    Ok((
                        r.get::<_, i64>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, String>(2)?,
                        r.get::<_, f64>(3)?,
                        r.get::<_, String>(4)?,
                        r.get::<_, Option<i64>>(5)?,
                        r.get::<_, Option<f64>>(6)?,
                    ))
                })
                .map_err(|e| e.to_string())?;

            for (id, ntype, title, prio, status, cid, cached_p) in rows.flatten() {
                total_nodes += 1;
                let is_dismissed = status == "dismissed";
                if is_dismissed {
                    dismissed_count += 1;
                }
                match ntype.as_str() {
                    "concept" => {
                        total_concepts += 1;
                        concept_titles.insert(id, title);
                    }
                    "topic" => {
                        total_topics += 1;
                        if !is_dismissed {
                            active_topics += 1;
                        }
                    }
                    "item" => {
                        total_items += 1;
                        if !is_dismissed {
                            active_items += 1;
                            let p = self.p_imm_cache.get(&id).copied().or(cached_p);
                            if let Some(pv) = p {
                                if pv < 0.50 {
                                    r_buckets[0] += 1;
                                } else if pv < 0.70 {
                                    r_buckets[1] += 1;
                                } else if pv < 0.85 {
                                    r_buckets[2] += 1;
                                } else if pv < 0.90 {
                                    r_buckets[3] += 1;
                                } else {
                                    r_buckets[4] += 1;
                                }
                            }
                        }
                    }
                    _ => {}
                }

                if !is_dismissed && ntype != "concept" {
                    if prio < 15.0 {
                        p_buckets[0] += 1;
                    } else if prio < 40.0 {
                        p_buckets[1] += 1;
                    } else if prio < 70.0 {
                        p_buckets[2] += 1;
                    } else {
                        p_buckets[3] += 1;
                    }
                }

                if ntype != "concept" {
                    let key = cid.unwrap_or(0);
                    let e = concept_agg.entry(key).or_insert((0, 0, 0, 0.0, 0));
                    if ntype == "topic" {
                        e.0 += 1;
                    } else if ntype == "item" {
                        e.1 += 1;
                    }
                    if is_dismissed {
                        e.2 += 1;
                    }
                    e.3 += prio;
                    e.4 += 1;
                }
            }
        }

        let (total_reviews, passed_reviews): (i64, i64) = conn
            .query_row(
                "SELECT COUNT(*), COALESCE(SUM(CASE WHEN grade_raw >= 3 THEN 1 ELSE 0 END), 0)
                 FROM review_logs
                 WHERE is_undone = 0 AND action_type = 'review'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap_or((0, 0));
        let pass_rate = if total_reviews > 0 {
            (passed_reviews as f64) / (total_reviews as f64)
        } else {
            0.0
        };

        let (today_items, today_topics, today_duration_ms): (i64, i64, i64) = conn
            .query_row(
                "SELECT
                    COALESCE(SUM(CASE WHEN action_type = 'review' THEN 1 ELSE 0 END), 0),
                    COALESCE(SUM(CASE WHEN action_type != 'review' THEN 1 ELSE 0 END), 0),
                    COALESCE(SUM(COALESCE(duration_sanitized_ms, duration_ms, 0)), 0)
                 FROM review_logs
                 WHERE is_undone = 0 AND source = 'live'
                   AND reviewed_at >= ?1 AND reviewed_at < ?2",
                params![day_start, day_end],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap_or((0, 0, 0));

        // 14-day daily activity
        let mut day_map: HashMap<String, (i64, i64, i64)> = HashMap::new();
        let since_14 = (dt - chrono::Duration::days(13))
            .format("%Y-%m-%dT00:00:00Z")
            .to_string();
        {
            let mut stmt = conn
                .prepare(
                    "SELECT substr(reviewed_at, 1, 10) AS d,
                            SUM(CASE WHEN action_type = 'review' THEN 1 ELSE 0 END),
                            SUM(CASE WHEN action_type != 'review' THEN 1 ELSE 0 END),
                            COALESCE(SUM(COALESCE(duration_sanitized_ms, duration_ms, 0)), 0)
                     FROM review_logs
                     WHERE is_undone = 0 AND source = 'live' AND reviewed_at >= ?1
                     GROUP BY substr(reviewed_at, 1, 10)",
                )
                .map_err(|e| e.to_string())?;
            let rows = stmt
                .query_map(params![since_14], |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, i64>(1)?,
                        r.get::<_, i64>(2)?,
                        r.get::<_, i64>(3)?,
                    ))
                })
                .map_err(|e| e.to_string())?;
            for (d, ic, tc, dm) in rows.flatten() {
                day_map.insert(d, (ic, tc, dm));
            }
        }
        let mut daily_activity = Vec::with_capacity(14);
        for offset in (0..14).rev() {
            let d = (dt - chrono::Duration::days(offset))
                .format("%Y-%m-%d")
                .to_string();
            let (ic, tc, dm) = day_map.get(&d).copied().unwrap_or((0, 0, 0));
            daily_activity.push(DailyActivityPoint {
                date: d,
                items: ic,
                topics: tc,
                duration_ms: dm,
            });
        }

        let mut concept_breakdown: Vec<ConceptStatRow> = concept_agg
            .into_iter()
            .map(|(cid, (t, i, dis, psum, pcnt))| {
                let title = if cid == 0 {
                    "未分类 / 顶层".to_string()
                } else {
                    concept_titles
                        .get(&cid)
                        .cloned()
                        .unwrap_or_else(|| format!("Concept #{}", cid))
                };
                ConceptStatRow {
                    id: cid,
                    title,
                    topics: t,
                    items: i,
                    dismissed: dis,
                    avg_priority: if pcnt > 0 { psum / (pcnt as f64) } else { 50.0 },
                }
            })
            .collect();
        concept_breakdown.sort_by(|a, b| (b.items + b.topics).cmp(&(a.items + a.topics)));

        Ok(CollectionStats {
            total_nodes,
            total_concepts,
            total_topics,
            total_items,
            active_topics,
            active_items,
            dismissed_count,
            total_reviews,
            today_items,
            today_topics,
            today_duration_ms,
            pass_rate,
            daily_activity,
            retention_buckets: vec![
                BucketCount { label: "< 50%".into(), count: r_buckets[0] },
                BucketCount { label: "50–70%".into(), count: r_buckets[1] },
                BucketCount { label: "70–85%".into(), count: r_buckets[2] },
                BucketCount { label: "85–90%".into(), count: r_buckets[3] },
                BucketCount { label: "≥ 90%".into(), count: r_buckets[4] },
            ],
            priority_buckets: vec![
                BucketCount { label: "0–15% 核心".into(), count: p_buckets[0] },
                BucketCount { label: "15–40% 重要".into(), count: p_buckets[1] },
                BucketCount { label: "40–70% 常规".into(), count: p_buckets[2] },
                BucketCount { label: "70–100% 低优".into(), count: p_buckets[3] },
            ],
            concept_breakdown,
        })
    }

    pub fn export_collection(
        &self,
        root_id: Option<i64>,
        format: &str,
        output_path: &str,
    ) -> Result<ExportResult, String> {
        let conn = self.db.connect()?;
        let mut stmt = conn
            .prepare(
                "SELECT id, sm_element_id, node_type, parent_id, root_topic_id, concept_id,
                        note_group_id, sort_order, title, content_html, answer_html, priority,
                        status, interval_days, repetitions, lapses, a_factor,
                        last_review_at, next_review_at, daily_topic_quota, daily_item_quota, cached_p_imm
                 FROM knowledge_nodes
                 WHERE status != 'deleted'
                 ORDER BY sort_order ASC, id ASC",
            )
            .map_err(|e| e.to_string())?;
        let all_nodes: Vec<NodeFull> = stmt
            .query_map([], |r| {
                Ok(NodeFull {
                    id: r.get(0)?,
                    sm_element_id: r.get(1)?,
                    node_type: r.get(2)?,
                    parent_id: r.get(3)?,
                    root_topic_id: r.get(4)?,
                    concept_id: r.get(5)?,
                    note_group_id: r.get(6)?,
                    sort_order: r.get(7)?,
                    title: r.get(8)?,
                    content_html: r.get(9)?,
                    answer_html: r.get(10)?,
                    priority: r.get(11)?,
                    status: r.get(12)?,
                    interval_days: r.get(13)?,
                    repetitions: r.get(14)?,
                    lapses: r.get(15)?,
                    a_factor: r.get(16)?,
                    last_review_at: r.get(17)?,
                    next_review_at: r.get(18)?,
                    daily_topic_quota: r.get(19)?,
                    daily_item_quota: r.get(20)?,
                    cached_p_imm: r.get(21)?,
                })
            })
            .map_err(|e| e.to_string())?
            .flatten()
            .collect();

        let selected: Vec<NodeFull> = if let Some(rid) = root_id {
            let mut children_map: HashMap<i64, Vec<i64>> = HashMap::new();
            for n in &all_nodes {
                if let Some(pid) = n.parent_id {
                    children_map.entry(pid).or_default().push(n.id);
                }
            }
            let mut keep = std::collections::HashSet::new();
            let mut stack = vec![rid];
            while let Some(cur) = stack.pop() {
                if keep.insert(cur) {
                    if let Some(ch) = children_map.get(&cur) {
                        stack.extend(ch.iter().copied());
                    }
                }
            }
            all_nodes.into_iter().filter(|n| keep.contains(&n.id)).collect()
        } else {
            all_nodes
        };

        let item_count = selected.iter().filter(|n| n.node_type == "item").count();
        let out_p = Path::new(output_path);
        if let Some(parent) = out_p.parent() {
            let _ = std::fs::create_dir_all(parent);
        }

        let strip_html = |html: &str| -> String {
            let re_br = regex::Regex::new(r"(?i)<(br|/p|/div|/li|/h[1-6])\b[^>]*>").unwrap();
            let s1 = re_br.replace_all(html, "\n");
            let re_tag = regex::Regex::new(r"<[^>]+>").unwrap();
            re_tag
                .replace_all(&s1, "")
                .replace("&nbsp;", " ")
                .replace("&amp;", "&")
                .replace("&lt;", "<")
                .replace("&gt;", ">")
                .replace("&quot;", "\"")
                .trim()
                .to_string()
        };

        match format {
            "json" => {
                let payload = json!({
                    "exported_at": Utc::now().to_rfc3339(),
                    "root_id": root_id,
                    "node_count": selected.len(),
                    "item_count": item_count,
                    "nodes": selected
                });
                let text = serde_json::to_string_pretty(&payload).map_err(|e| e.to_string())?;
                std::fs::write(out_p, text).map_err(|e| e.to_string())?;
            }
            "markdown" => {
                let mut md = String::new();
                md.push_str(&format!(
                    "# Incremental Reader Export ({})\n\n",
                    Utc::now().format("%Y-%m-%d %H:%M UTC")
                ));
                for n in &selected {
                    let level = match n.node_type.as_str() {
                        "concept" => "##",
                        "topic" => "###",
                        _ => "####",
                    };
                    md.push_str(&format!(
                        "{} {} ({}, P={:.0}%)\n\n",
                        level, n.title, n.node_type, n.priority
                    ));
                    let body = strip_html(&n.content_html);
                    if !body.is_empty() {
                        md.push_str(&body);
                        md.push_str("\n\n");
                    }
                    if n.node_type == "item" {
                        let ans = strip_html(&n.answer_html);
                        if !ans.is_empty() {
                            md.push_str(&format!("> **Answer**: {}\n\n", ans.replace('\n', "\n> ")));
                        }
                    }
                }
                std::fs::write(out_p, md).map_err(|e| e.to_string())?;
            }
            "anki_tsv" => {
                let title_by_id: HashMap<i64, String> = selected
                    .iter()
                    .filter(|n| n.node_type == "concept")
                    .map(|n| (n.id, n.title.replace(['\t', '\n', '\r', ' '], "_")))
                    .collect();
                let mut tsv = String::new();
                for n in &selected {
                    if n.node_type != "item" {
                        continue;
                    }
                    let front = n
                        .content_html
                        .replace('\t', " ")
                        .replace("\r\n", "<br>")
                        .replace('\n', "<br>");
                    let back = n
                        .answer_html
                        .replace('\t', " ")
                        .replace("\r\n", "<br>")
                        .replace('\n', "<br>");
                    let tag = n
                        .concept_id
                        .and_then(|cid| title_by_id.get(&cid))
                        .cloned()
                        .unwrap_or_else(|| "IncrementalReader".to_string());
                    tsv.push_str(&format!("{}\t{}\t{}\n", front, back, tag));
                }
                std::fs::write(out_p, tsv).map_err(|e| e.to_string())?;
            }
            other => return Err(format!("Unsupported export format: {}", other)),
        }

        Ok(ExportResult {
            output_path: output_path.to_string(),
            format: format.to_string(),
            node_count: selected.len(),
            item_count,
        })
    }

    pub fn prepare_kopia_staging(&mut self, include_media: bool) -> Result<KopiaStagingInfo, String> {
        let _ = self.flush_state_if_dirty();
        let data_dir = self
            .db
            .db_path
            .parent()
            .unwrap_or_else(|| Path::new("."))
            .to_path_buf();
        let staging_dir = data_dir.join("kopia_staging");
        std::fs::create_dir_all(&staging_dir).map_err(|e| e.to_string())?;

        // 1. Consistent SQLite Online Backup (WAL-safe!)
        let db_target = staging_dir.join("reader.db");
        let conn = self.db.connect()?;
        {
            let mut dst = rusqlite::Connection::open(&db_target)
                .map_err(|e| format!("Failed opening staging db: {}", e))?;
            let backup = rusqlite::backup::Backup::new(&conn, &mut dst)
                .map_err(|e| format!("SQLite backup init failed: {}", e))?;
            backup
                .run_to_completion(200, std::time::Duration::from_millis(5), None)
                .map_err(|e| format!("SQLite backup failed: {}", e))?;
        }
        let db_size_bytes = std::fs::metadata(&db_target).map(|m| m.len()).unwrap_or(0);

        // 2. Copy RWKV state snapshot if present
        let state_src = data_dir.join("rwkv_state.bin");
        if state_src.exists() {
            let _ = std::fs::copy(&state_src, staging_dir.join("rwkv_state.bin"));
        }

        // 3. Stage media files via hardlink (zero extra disk space) with copy fallback
        let mut media_files_staged = 0usize;
        if include_media {
            let media_src = data_dir.join("media");
            let media_dst = staging_dir.join("media");
            if media_src.is_dir() {
                let _ = std::fs::create_dir_all(&media_dst);
                fn mirror_dir(src: &Path, dst: &Path, count: &mut usize) {
                    if let Ok(entries) = std::fs::read_dir(src) {
                        for entry in entries.flatten() {
                            let sp = entry.path();
                            let dp = dst.join(entry.file_name());
                            if sp.is_dir() {
                                let _ = std::fs::create_dir_all(&dp);
                                mirror_dir(&sp, &dp, count);
                            } else if sp.is_file() {
                                if !dp.exists() {
                                    if std::fs::hard_link(&sp, &dp).is_err() {
                                        let _ = std::fs::copy(&sp, &dp);
                                    }
                                }
                                *count += 1;
                            }
                        }
                    }
                }
                mirror_dir(&media_src, &media_dst, &mut media_files_staged);
            }
        }

        Ok(KopiaStagingInfo {
            staging_dir: staging_dir.to_string_lossy().to_string(),
            db_backup_path: db_target.to_string_lossy().to_string(),
            media_files_staged,
            db_size_bytes,
        })
    }
}


/// Active timestamp for a Topic: max(last_review_at, created_at); unread falls back to created_at.
pub(crate) fn topic_active_ref_ts(last_review_at: Option<&str>, created_at: Option<&str>) -> f64 {
    let last_ts = last_review_at.map(parse_iso_timestamp).unwrap_or(0.0);
    let created_ts = created_at.map(parse_iso_timestamp).unwrap_or(0.0);
    last_ts.max(created_ts)
}

/// Relative recency percentile in [0.0, 1.0] across currently due candidate Topics.
/// Newest ref_ts -> 1.0, oldest -> 0.0; ties share average percentile; single candidate -> 0.5.
pub(crate) fn compute_recency_ranks(ref_timestamps: &[f64]) -> Vec<f64> {
    let n = ref_timestamps.len();
    if n == 0 {
        return Vec::new();
    }
    if n == 1 {
        return vec![0.5];
    }
    let mut order: Vec<usize> = (0..n).collect();
    order.sort_by(|&a, &b| {
        ref_timestamps[a]
            .partial_cmp(&ref_timestamps[b])
            .unwrap_or(std::cmp::Ordering::Equal)
            .then_with(|| a.cmp(&b))
    });
    let mut ranks = vec![0.5; n];
    let denom = (n - 1) as f64;
    let mut i = 0;
    while i < n {
        let mut j = i + 1;
        while j < n && (ref_timestamps[order[j]] - ref_timestamps[order[i]]).abs() < 1e-6 {
            j += 1;
        }
        let avg_pos = ((i + j - 1) as f64) * 0.5;
        let pct = (avg_pos / denom).clamp(0.0, 1.0);
        for k in i..j {
            ranks[order[k]] = pct;
        }
        i = j;
    }
    ranks
}

/// Topic score combining nonlinear Priority W(P) and relative recency percentile rank.
pub(crate) fn score_topic_recency(
    priority: f64,
    recency_rank: f64,
    topic_prio_w: f64,
    jitter: f64,
    sibling_penalty: f64,
) -> f64 {
    let wp = (1.0 - priority.clamp(0.0, 100.0) / 100.0).powf(1.8);
    let w = topic_prio_w.clamp(0.0, 1.0);
    w * wp + (1.0 - w) * recency_rank.clamp(0.0, 1.0) + jitter - sibling_penalty
}

/// Score a due Item using either:
/// - `"backlog_rescue"`: prioritize higher-R (easier to rescue) & high-Priority due cards
/// - `"lowest_r"`: classic urgency mode prioritizing lowest-R (highest forgetting urgency) cards
pub(crate) fn score_item_with_mode(
    priority: f64,
    p_imm: f64,
    r_target: f64,
    item_prio_w: f64,
    sort_mode: &str,
) -> f64 {
    let wp = (1.0 - priority.clamp(0.0, 100.0) / 100.0).powf(1.8);
    let w = item_prio_w.clamp(0.0, 1.0);
    let rt = r_target.max(0.01);
    let mem_term = if sort_mode == "lowest_r" {
        let rel_u = ((rt - p_imm).max(0.0) / rt).clamp(0.0, 1.0);
        rel_u.sqrt()
    } else {
        // Default: "backlog_rescue"
        (p_imm / rt).clamp(0.0, 1.0)
    };
    w * wp + (1.0 - w) * mem_term
}

#[cfg(test)]
mod topic_recency_tests {
    use super::*;
    use chrono::Duration;

    #[test]
    fn paused_collection_prefers_4_month_topic_over_15_month_topic_at_same_priority() {
        // Simulate a collection paused for 120 days (4 months):
        // - Topic A (recent before pause): last active 120 days (4 months) ago
        // - Topic B (stale last-year article): created/last active 450 days (15 months) ago
        let now = Utc::now();
        let ts_4m = (now - Duration::days(120)).to_rfc3339();
        let ts_15m = (now - Duration::days(450)).to_rfc3339();
        let ts_older_created = (now - Duration::days(500)).to_rfc3339();

        let ref_recent = topic_active_ref_ts(Some(&ts_4m), Some(&ts_older_created));
        let ref_stale = topic_active_ref_ts(None, Some(&ts_15m));
        assert!(ref_recent > ref_stale, "4-month active topic must have newer ref_ts than 15-month topic");

        let ranks = compute_recency_ranks(&[ref_recent, ref_stale]);
        assert!((ranks[0] - 1.0).abs() < 1e-9);
        assert!((ranks[1] - 0.0).abs() < 1e-9);

        let prio = 30.0;
        let topic_prio_w = 0.65;
        // Even under worst-case opposite +/-0.02 daily jitter, 4-month topic clearly wins
        let score_recent = score_topic_recency(prio, ranks[0], topic_prio_w, -0.02, 0.0);
        let score_stale = score_topic_recency(prio, ranks[1], topic_prio_w, 0.02, 0.0);

        assert!(
            score_recent - score_stale > 0.30,
            "Expected 4-month topic ({:.4}) to beat 15-month topic ({:.4}) by >0.30",
            score_recent,
            score_stale
        );
    }

    #[test]
    fn recency_ranks_handle_ties_and_single_candidate() {
        assert_eq!(compute_recency_ranks(&[1000.0]), vec![0.5]);
        let r = compute_recency_ranks(&[100.0, 200.0, 200.0, 300.0]);
        assert!((r[0] - 0.0).abs() < 1e-9);
        assert!((r[1] - 0.5).abs() < 1e-9);
        assert!((r[2] - 0.5).abs() < 1e-9);
        assert!((r[3] - 1.0).abs() < 1e-9);
    }

    #[test]
    fn item_sort_mode_backlog_rescue_vs_lowest_r() {
        let prio = 30.0;
        let r_target = 0.90;
        let w = 0.50;

        // backlog_rescue: p_imm=0.80 must rank ahead of p_imm=0.20
        let rescue_high = score_item_with_mode(prio, 0.80, r_target, w, "backlog_rescue");
        let rescue_low = score_item_with_mode(prio, 0.20, r_target, w, "backlog_rescue");
        assert!(
            rescue_high > rescue_low,
            "backlog_rescue: expected p=0.80 ({:.4}) > p=0.20 ({:.4})",
            rescue_high,
            rescue_low
        );

        // lowest_r: p_imm=0.20 must rank ahead of p_imm=0.80
        let urg_high = score_item_with_mode(prio, 0.80, r_target, w, "lowest_r");
        let urg_low = score_item_with_mode(prio, 0.20, r_target, w, "lowest_r");
        assert!(
            urg_low > urg_high,
            "lowest_r: expected p=0.20 ({:.4}) > p=0.80 ({:.4})",
            urg_low,
            urg_high
        );
    }
}
