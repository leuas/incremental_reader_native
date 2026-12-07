use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};

pub const SCHEMA_SQL: &str = r#"
CREATE TABLE IF NOT EXISTS knowledge_nodes (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    sm_element_id INTEGER UNIQUE,
    node_type TEXT NOT NULL CHECK (node_type IN ('concept', 'topic', 'item')),
    parent_id INTEGER REFERENCES knowledge_nodes(id) ON DELETE SET NULL,
    root_topic_id INTEGER REFERENCES knowledge_nodes(id) ON DELETE SET NULL,
    concept_id INTEGER REFERENCES knowledge_nodes(id) ON DELETE SET NULL,
    note_group_id INTEGER NOT NULL DEFAULT 0,
    sort_order INTEGER NOT NULL DEFAULT 0,

    title TEXT NOT NULL DEFAULT '',
    content_html TEXT NOT NULL DEFAULT '',
    answer_html TEXT NOT NULL DEFAULT '',
    cloze_meta_json TEXT,

    priority REAL NOT NULL DEFAULT 50.0 CHECK (priority >= 0.0 AND priority <= 100.0),
    status TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'dismissed', 'postponed', 'deleted')),
    interval_days REAL NOT NULL DEFAULT 0.0,
    repetitions INTEGER NOT NULL DEFAULT 0,
    lapses INTEGER NOT NULL DEFAULT 0,
    a_factor REAL NOT NULL DEFAULT 2.5,
    last_review_at TEXT,
    next_review_at TEXT,

    daily_topic_quota INTEGER,
    daily_item_quota INTEGER,

    cached_p_imm REAL,
    cached_p_imm_at TEXT,

    sm_meta_json TEXT,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
    updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
);

CREATE INDEX IF NOT EXISTS idx_nodes_parent ON knowledge_nodes(parent_id, sort_order);
CREATE INDEX IF NOT EXISTS idx_nodes_concept ON knowledge_nodes(concept_id, node_type, status);
CREATE INDEX IF NOT EXISTS idx_nodes_type_status ON knowledge_nodes(node_type, status, priority);
CREATE INDEX IF NOT EXISTS idx_nodes_note_group ON knowledge_nodes(note_group_id);

CREATE TABLE IF NOT EXISTS extract_highlights (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    parent_node_id INTEGER NOT NULL REFERENCES knowledge_nodes(id) ON DELETE CASCADE,
    child_node_id INTEGER NOT NULL REFERENCES knowledge_nodes(id) ON DELETE CASCADE,
    highlight_uid TEXT NOT NULL UNIQUE,
    selected_text TEXT NOT NULL,
    dom_range_json TEXT,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
);

CREATE TABLE IF NOT EXISTS review_logs (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    node_id INTEGER REFERENCES knowledge_nodes(id) ON DELETE SET NULL,
    sm_element_id INTEGER,
    grade_raw INTEGER CHECK (grade_raw IS NULL OR (grade_raw BETWEEN 0 AND 5)),
    action_type TEXT NOT NULL DEFAULT 'review' CHECK (action_type IN ('review', 'topic_read', 'postpone', 'dismiss')),
    duration_ms INTEGER NOT NULL DEFAULT 0,
    duration_sanitized_ms INTEGER NOT NULL DEFAULT 0,
    is_timeout_replaced INTEGER NOT NULL DEFAULT 0,
    p_imm_before REAL,
    interval_before REAL,
    interval_after REAL,
    priority_at_review REAL,
    reviewed_at TEXT NOT NULL,
    source TEXT NOT NULL DEFAULT 'live' CHECK (source IN ('live', 'supermemo_history', 'supermemo_xml_coldstart')),
    is_undone INTEGER NOT NULL DEFAULT 0,
    raw_record_json TEXT
);

CREATE INDEX IF NOT EXISTS idx_reviews_node_time ON review_logs(node_id, reviewed_at);
CREATE INDEX IF NOT EXISTS idx_reviews_timeline ON review_logs(reviewed_at, id) WHERE is_undone = 0;
CREATE INDEX IF NOT EXISTS idx_reviews_sm_elem ON review_logs(sm_element_id, reviewed_at);

CREATE TABLE IF NOT EXISTS media_assets (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    node_id INTEGER REFERENCES knowledge_nodes(id) ON DELETE SET NULL,
    original_path TEXT NOT NULL,
    local_rel_path TEXT NOT NULL,
    mime_type TEXT,
    sha256 TEXT NOT NULL,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
);

CREATE TABLE IF NOT EXISTS rating_mapping_profiles (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    name TEXT NOT NULL UNIQUE,
    mapping_json TEXT NOT NULL,
    pass_threshold_raw INTEGER NOT NULL DEFAULT 3,
    is_builtin INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS rwkv_state_snapshots (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    mapping_profile_id INTEGER NOT NULL REFERENCES rating_mapping_profiles(id),
    snapshot_path TEXT NOT NULL,
    last_review_log_id INTEGER NOT NULL DEFAULT 0,
    global_step_count INTEGER NOT NULL DEFAULT 0,
    active_card_count INTEGER NOT NULL DEFAULT 0,
    sha256 TEXT NOT NULL,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
);

CREATE TABLE IF NOT EXISTS benchmark_runs (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    mapping_profile_id INTEGER NOT NULL REFERENCES rating_mapping_profiles(id),
    total_events INTEGER NOT NULL,
    log_loss REAL NOT NULL,
    brier_score REAL NOT NULL,
    rmse_bins REAL NOT NULL,
    bin_stats_json TEXT NOT NULL,
    duration_sec REAL NOT NULL,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
);

CREATE TABLE IF NOT EXISTS app_settings (
    key TEXT PRIMARY KEY,
    value_json TEXT NOT NULL,
    updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
);

CREATE VIRTUAL TABLE IF NOT EXISTS knowledge_nodes_fts USING fts5(
    title,
    content_plain,
    answer_plain,
    tokenize='unicode61'
);
"#;

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct MappingProfile {
    pub id: i64,
    pub name: String,
    pub mapping: HashMap<i32, i32>,
    pub pass_threshold_raw: i32,
    pub is_builtin: bool,
}

pub struct Database {
    pub db_path: PathBuf,
}

impl Database {
    pub fn open_or_create(db_path: &Path) -> Result<Self, String> {
        if let Some(parent) = db_path.parent() {
            fs::create_dir_all(parent).map_err(|e| format!("Failed creating db dir: {}", e))?;
        }
        let db = Self {
            db_path: db_path.to_path_buf(),
        };
        db.init_db()?;
        Ok(db)
    }

    pub fn connect(&self) -> Result<Connection, String> {
        let conn = Connection::open(&self.db_path)
            .map_err(|e| format!("SQLite open failed ({}): {}", self.db_path.display(), e))?;
        conn.busy_timeout(std::time::Duration::from_secs(30))
            .map_err(|e| format!("SQLite busy_timeout failed: {}", e))?;
        conn.execute_batch(
            "PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA foreign_keys = ON;",
        )
        .map_err(|e| format!("SQLite pragmas failed: {}", e))?;
        Ok(conn)
    }

    fn init_db(&self) -> Result<(), String> {
        let conn = self.connect()?;
        conn.execute_batch(SCHEMA_SQL)
            .map_err(|e| format!("Schema init failed: {}", e))?;

        let builtins = [
            ("scheme_a_sm_official", r#"{"0":1,"1":1,"2":1,"3":2,"4":3,"5":4}"#),
            ("scheme_b_lenient", r#"{"0":1,"1":1,"2":2,"3":2,"4":3,"5":4}"#),
        ];
        for (name, mjson) in builtins {
            conn.execute(
                "INSERT OR IGNORE INTO rating_mapping_profiles (name, mapping_json, pass_threshold_raw, is_builtin) VALUES (?1, ?2, 3, 1)",
                params![name, mjson],
            )
            .map_err(|e| format!("Init mapping failed: {}", e))?;
        }

        let defaults: [(&str, Value); 15] = [
            ("desired_retention", json!(0.90)),
            ("topic_item_ratio", json!({"topics": 1, "items": 3})),
            ("default_daily_topic_quota", json!(20)),
            ("default_daily_item_quota", json!(100)),
            ("active_mapping_profile", json!("scheme_a_sm_official")),
            ("grading_mode", json!("0-5")),
            ("duration_cap_ms", json!(60000)),
            ("idle_pause_ms", json!(15000)),
            ("item_priority_weight", json!(0.50)),
            ("topic_priority_weight", json!(0.65)),
            ("item_sort_mode", json!("backlog_rescue")),
            ("topic_daily_jitter", json!(true)),
            ("dynamic_retention_enabled", json!(true)),
            ("dynamic_retention_max", json!(0.94)),
            ("dynamic_retention_min", json!(0.80)),
        ];
        for (k, v) in defaults {
            conn.execute(
                "INSERT OR IGNORE INTO app_settings (key, value_json) VALUES (?1, ?2)",
                params![k, v.to_string()],
            )
            .map_err(|e| format!("Init setting failed: {}", e))?;
        }
        Ok(())
    }

    pub fn get_setting(&self, key: &str, default: Value) -> Value {
        let Ok(conn) = self.connect() else {
            return default;
        };
        let row: Option<String> = conn
            .query_row(
                "SELECT value_json FROM app_settings WHERE key = ?1",
                params![key],
                |r| r.get(0),
            )
            .optional()
            .ok()
            .flatten();
        row.and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or(default)
    }

    pub fn get_all_settings(&self) -> Result<HashMap<String, Value>, String> {
        let conn = self.connect()?;
        let mut stmt = conn
            .prepare("SELECT key, value_json FROM app_settings")
            .map_err(|e| e.to_string())?;
        let mut out = HashMap::new();
        let rows = stmt
            .query_map([], |r| {
                let k: String = r.get(0)?;
                let v: String = r.get(1)?;
                Ok((k, v))
            })
            .map_err(|e| e.to_string())?;
        for r in rows.flatten() {
            if let Ok(parsed) = serde_json::from_str::<Value>(&r.1) {
                out.insert(r.0, parsed);
            }
        }
        Ok(out)
    }

    pub fn set_setting(&self, key: &str, value: &Value) -> Result<(), String> {
        let conn = self.connect()?;
        conn.execute(
            "INSERT INTO app_settings (key, value_json, updated_at)
             VALUES (?1, ?2, strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
             ON CONFLICT(key) DO UPDATE SET
               value_json = excluded.value_json,
               updated_at = excluded.updated_at",
            params![key, value.to_string()],
        )
        .map_err(|e| e.to_string())?;
        Ok(())
    }

    pub fn get_mapping_profile(&self, name: Option<&str>) -> Result<MappingProfile, String> {
        let target = match name {
            Some(n) => n.to_string(),
            None => self
                .get_setting("active_mapping_profile", json!("scheme_a_sm_official"))
                .as_str()
                .unwrap_or("scheme_a_sm_official")
                .to_string(),
        };
        let conn = self.connect()?;
        conn.query_row(
            "SELECT id, name, mapping_json, pass_threshold_raw, is_builtin FROM rating_mapping_profiles WHERE name = ?1",
            params![target],
            |r| {
                let id: i64 = r.get(0)?;
                let name: String = r.get(1)?;
                let mjson: String = r.get(2)?;
                let pass_thr: i32 = r.get(3)?;
                let is_builtin: i32 = r.get(4)?;
                let raw_map: HashMap<String, i32> = serde_json::from_str(&mjson).unwrap_or_default();
                let mut mapping = HashMap::new();
                for (k, v) in raw_map {
                    if let Ok(ki) = k.parse::<i32>() {
                        mapping.insert(ki, v);
                    }
                }
                Ok(MappingProfile {
                    id,
                    name,
                    mapping,
                    pass_threshold_raw: pass_thr,
                    is_builtin: is_builtin != 0,
                })
            },
        )
        .map_err(|e| format!("Unknown mapping profile '{}': {}", target, e))
    }

    pub fn list_mapping_profiles(&self) -> Result<Vec<MappingProfile>, String> {
        let conn = self.connect()?;
        let mut stmt = conn
            .prepare("SELECT id, name, mapping_json, pass_threshold_raw, is_builtin FROM rating_mapping_profiles ORDER BY id ASC")
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map([], |r| {
                let id: i64 = r.get(0)?;
                let name: String = r.get(1)?;
                let mjson: String = r.get(2)?;
                let pass_thr: i32 = r.get(3)?;
                let is_builtin: i32 = r.get(4)?;
                let raw_map: HashMap<String, i32> = serde_json::from_str(&mjson).unwrap_or_default();
                let mut mapping = HashMap::new();
                for (k, v) in raw_map {
                    if let Ok(ki) = k.parse::<i32>() {
                        mapping.insert(ki, v);
                    }
                }
                Ok(MappingProfile {
                    id,
                    name,
                    mapping,
                    pass_threshold_raw: pass_thr,
                    is_builtin: is_builtin != 0,
                })
            })
            .map_err(|e| e.to_string())?;
        Ok(rows.flatten().collect())
    }
}

#[derive(Clone, Debug, Serialize)]
pub struct SearchHit {
    pub id: i64,
    pub node_type: String,
    pub title: String,
    pub priority: f64,
    pub status: String,
    pub snippet: String,
}

pub fn strip_html_plain(html: &str) -> String {
    let mut out = String::with_capacity(html.len());
    let mut in_tag = false;
    for ch in html.chars() {
        match ch {
            '<' => in_tag = true,
            '>' => {
                in_tag = false;
                out.push(' ');
            }
            _ if !in_tag => out.push(ch),
            _ => {}
        }
    }
    out.split_whitespace().collect::<Vec<_>>().join(" ")
}

impl Database {
    pub fn sync_fts_node(
        conn: &Connection,
        node_id: i64,
        title: &str,
        content_html: &str,
        answer_html: &str,
    ) {
        let cp = strip_html_plain(content_html);
        let ap = strip_html_plain(answer_html);
        let _ = conn.execute("DELETE FROM knowledge_nodes_fts WHERE rowid = ?1", params![node_id]);
        let _ = conn.execute(
            "INSERT INTO knowledge_nodes_fts (rowid, title, content_plain, answer_plain) VALUES (?1, ?2, ?3, ?4)",
            params![node_id, title, cp, ap],
        );
    }

    pub fn rebuild_fts(&self) -> Result<usize, String> {
        let mut conn = self.connect()?;
        let tx = conn.transaction().map_err(|e| e.to_string())?;
        tx.execute("DELETE FROM knowledge_nodes_fts", [])
            .map_err(|e| e.to_string())?;
        let rows: Vec<(i64, String, String, String)> = {
            let mut stmt = tx
                .prepare("SELECT id, title, content_html, answer_html FROM knowledge_nodes WHERE status != 'deleted'")
                .map_err(|e| e.to_string())?;
            let mapped = stmt
                .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))
                .map_err(|e| e.to_string())?;
            mapped.flatten().collect()
        };
        let count = rows.len();
        {
            let mut ins = tx
                .prepare("INSERT INTO knowledge_nodes_fts (rowid, title, content_plain, answer_plain) VALUES (?1, ?2, ?3, ?4)")
                .map_err(|e| e.to_string())?;
            for (id, title, ch, ah) in rows {
                let cp = strip_html_plain(&ch);
                let ap = strip_html_plain(&ah);
                let _ = ins.execute(params![id, title, cp, ap]);
            }
        }
        tx.commit().map_err(|e| e.to_string())?;
        Ok(count)
    }

    pub fn rebuild_fts_if_needed(&self) -> Result<(), String> {
        let conn = self.connect()?;
        let node_cnt: i64 = conn
            .query_row("SELECT COUNT(*) FROM knowledge_nodes WHERE status != 'deleted'", [], |r| r.get(0))
            .unwrap_or(0);
        if node_cnt == 0 {
            return Ok(());
        }
        let fts_cnt: i64 = conn
            .query_row("SELECT COUNT(*) FROM knowledge_nodes_fts", [], |r| r.get(0))
            .unwrap_or(0);
        drop(conn);
        if fts_cnt == 0 {
            let _ = self.rebuild_fts()?;
        }
        Ok(())
    }

    pub fn search_nodes_fts(&self, query: &str, limit: usize) -> Result<Vec<SearchHit>, String> {
        let q = query.trim();
        if q.is_empty() {
            return Ok(Vec::new());
        }
        let conn = self.connect()?;
        let mut results: Vec<SearchHit> = Vec::new();
        let mut seen = std::collections::HashSet::new();

        // Build safe FTS5 prefix query from alphanumeric/CJK tokens
        let tokens: Vec<String> = q
            .split_whitespace()
            .map(|t| t.replace('"', "").replace('\'', "").replace('*', ""))
            .filter(|t| !t.is_empty())
            .map(|t| format!("\"{}\"*", t))
            .collect();

        if !tokens.is_empty() {
            let fts_query = tokens.join(" AND ");
            if let Ok(mut stmt) = conn.prepare(
                "SELECT n.id, n.node_type, n.title, n.priority, n.status,
                        snippet(knowledge_nodes_fts, 1, '[', ']', '…', 14) AS snip
                 FROM knowledge_nodes_fts f
                 JOIN knowledge_nodes n ON n.id = f.rowid
                 WHERE knowledge_nodes_fts MATCH ?1 AND n.status != 'deleted'
                 ORDER BY bm25(knowledge_nodes_fts, 4.0, 1.5, 1.0) ASC
                 LIMIT ?2",
            ) {
                if let Ok(rows) = stmt.query_map(params![fts_query, limit as i64], |r| {
                    Ok(SearchHit {
                        id: r.get(0)?,
                        node_type: r.get(1)?,
                        title: r.get(2)?,
                        priority: r.get(3)?,
                        status: r.get(4)?,
                        snippet: r.get::<_, Option<String>>(5)?.unwrap_or_default(),
                    })
                }) {
                    for hit in rows.flatten() {
                        if seen.insert(hit.id) {
                            results.push(hit);
                        }
                    }
                }
            }
        }

        // Substring fallback (crucial for Chinese partial substrings inside long CJK sentences)
        if results.len() < limit {
            let rem = (limit - results.len()) as i64;
            let like_pat = format!("%{}%", q);
            if let Ok(mut stmt) = conn.prepare(
                "SELECT id, node_type, title, priority, status, content_html
                 FROM knowledge_nodes
                 WHERE status != 'deleted'
                   AND (title LIKE ?1 OR content_html LIKE ?1 OR answer_html LIKE ?1)
                 ORDER BY CASE WHEN title LIKE ?1 THEN 0 ELSE 1 END, priority ASC
                 LIMIT ?2",
            ) {
                if let Ok(rows) = stmt.query_map(params![like_pat, rem + 20], |r| {
                    let ch: String = r.get(5)?;
                    let plain = strip_html_plain(&ch);
                    let snip: String = plain.chars().take(90).collect();
                    Ok(SearchHit {
                        id: r.get(0)?,
                        node_type: r.get(1)?,
                        title: r.get(2)?,
                        priority: r.get(3)?,
                        status: r.get(4)?,
                        snippet: snip,
                    })
                }) {
                    for hit in rows.flatten() {
                        if results.len() >= limit {
                            break;
                        }
                        if seen.insert(hit.id) {
                            results.push(hit);
                        }
                    }
                }
            }
        }

        Ok(results)
    }

    pub fn maybe_create_rolling_backup(&self, max_backups: usize) -> Result<Option<PathBuf>, String> {
        let conn = self.connect()?;
        let node_cnt: i64 = conn
            .query_row("SELECT COUNT(*) FROM knowledge_nodes", [], |r| r.get(0))
            .unwrap_or(0);
        let rev_cnt: i64 = conn
            .query_row("SELECT COUNT(*) FROM review_logs", [], |r| r.get(0))
            .unwrap_or(0);
        if node_cnt == 0 && rev_cnt == 0 {
            return Ok(None);
        }
        let max_node_upd: String = conn
            .query_row("SELECT COALESCE(MAX(updated_at), '') FROM knowledge_nodes", [], |r| r.get(0))
            .unwrap_or_default();
        let max_rev_id: i64 = conn
            .query_row("SELECT COALESCE(MAX(id), 0) FROM review_logs", [], |r| r.get(0))
            .unwrap_or(0);
        let sig = format!("n={}|u={}|r={}|rid={}", node_cnt, max_node_upd, rev_cnt, max_rev_id);

        let backup_dir = self
            .db_path
            .parent()
            .unwrap_or_else(|| Path::new("."))
            .join("backups");
        fs::create_dir_all(&backup_dir).map_err(|e| format!("Failed creating backups dir: {}", e))?;

        let sig_path = backup_dir.join(".last_backup_sig");
        if let Ok(prev_sig) = fs::read_to_string(&sig_path) {
            if prev_sig.trim() == sig {
                return Ok(None);
            }
        }

        let stamp = chrono::Local::now().format("%Y%m%d_%H%M%S").to_string();
        let target = backup_dir.join(format!("reader_{}.db", stamp));
        let mut dst = Connection::open(&target)
            .map_err(|e| format!("Failed opening backup target: {}", e))?;
        {
            let backup = rusqlite::backup::Backup::new(&conn, &mut dst)
                .map_err(|e| format!("SQLite online backup init failed: {}", e))?;
            backup
                .run_to_completion(200, std::time::Duration::from_millis(5), None)
                .map_err(|e| format!("SQLite online backup failed: {}", e))?;
        }
        drop(dst);

        let _ = fs::write(&sig_path, &sig);

        // Enforce rolling retention (keep newest max_backups files)
        if let Ok(entries) = fs::read_dir(&backup_dir) {
            let mut files: Vec<PathBuf> = entries
                .flatten()
                .map(|e| e.path())
                .filter(|p| {
                    p.file_name()
                        .and_then(|n| n.to_str())
                        .map(|s| s.starts_with("reader_") && s.ends_with(".db"))
                        .unwrap_or(false)
                })
                .collect();
            files.sort();
            if files.len() > max_backups {
                let to_remove = files.len() - max_backups;
                for old_p in files.into_iter().take(to_remove) {
                    let _ = fs::remove_file(old_p);
                }
            }
        }

        Ok(Some(target))
    }
}
