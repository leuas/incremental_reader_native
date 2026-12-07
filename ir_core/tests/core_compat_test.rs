use ir_core::db::Database;
use ir_core::feature_builder::{sanitize_duration_ms, MAX_DURATION_MS, NEUTRAL_DURATION_MS};
use serde_json::json;
use std::env;
use std::fs;
use std::path::PathBuf;

fn temp_db_path(name: &str) -> PathBuf {
    let dir = env::temp_dir().join(format!("ir_core_test_{}_{}", name, std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();
    dir.join("reader.db")
}

#[test]
fn test_sqlite_schema_fts5_and_rolling_backup() {
    let db_path = temp_db_path("fts_backup");
    let db = Database::open_or_create(&db_path).expect("open_or_create failed");

    // Verify default settings including dynamic retention & weights
    assert_eq!(db.get_setting("dynamic_retention_enabled", json!(false)), json!(true));
    assert_eq!(db.get_setting("item_priority_weight", json!(0.0)), json!(0.50));
    assert_eq!(db.get_setting("topic_priority_weight", json!(0.0)), json!(0.65));

    // Insert a sample node and verify FTS5 search
    {
        let conn = db.connect().unwrap();
        conn.execute(
            "INSERT INTO knowledge_nodes (node_type, title, content_html, answer_html, priority)
             VALUES ('topic', 'RWKV Incremental Reading', '<p>Testing <b>FTS5</b> 中文全文检索</p>', '', 10.0)",
            [],
        )
        .unwrap();
        let nid = conn.last_insert_rowid();
        Database::sync_fts_node(
            &conn,
            nid,
            "RWKV Incremental Reading",
            "<p>Testing <b>FTS5</b> 中文全文检索</p>",
            "",
        );
    }

    let en_hits = db.search_nodes_fts("FTS5", 10).unwrap();
    assert_eq!(en_hits.len(), 1);
    assert_eq!(en_hits[0].title, "RWKV Incremental Reading");

    let zh_hits = db.search_nodes_fts("中文全文", 10).unwrap();
    assert_eq!(zh_hits.len(), 1);

    // Verify rolling backup creates a valid backup on first change and skips when unchanged
    let b1 = db.maybe_create_rolling_backup(10).unwrap();
    assert!(b1.is_some());
    assert!(b1.unwrap().exists());

    let b2 = db.maybe_create_rolling_backup(10).unwrap();
    assert!(b2.is_none());

    let _ = fs::remove_dir_all(db_path.parent().unwrap());
}

#[test]
fn test_duration_sanitization_contract() {
    assert_eq!(sanitize_duration_ms(None, None, MAX_DURATION_MS), (NEUTRAL_DURATION_MS, false));
    assert_eq!(sanitize_duration_ms(Some(0), None, MAX_DURATION_MS), (NEUTRAL_DURATION_MS, false));
    assert_eq!(sanitize_duration_ms(Some(12000), None, MAX_DURATION_MS), (12000, false));
    assert_eq!(sanitize_duration_ms(Some(95000), Some(8500), MAX_DURATION_MS), (8500, true));
    assert_eq!(sanitize_duration_ms(Some(95000), None, MAX_DURATION_MS), (MAX_DURATION_MS, true));
}
