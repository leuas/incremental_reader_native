use crate::db::Database;
use crate::engine::RwkvEngine;
use crate::feature_builder::{sanitize_duration_ms, RwkvFeatureBuilder, MAX_DURATION_MS};
use chrono::{DateTime, NaiveDate, NaiveDateTime, Utc};
use rusqlite::params;
use serde::Serialize;
use serde_json::json;
use std::collections::HashSet;
use std::path::Path;
use std::time::Instant;

pub const DELETED_CARD_ID: i64 = 1_000_000_001;
pub const DELETED_NOTE_ID: i64 = 1_000_000_002;
pub const DELETED_DECK_ID: i64 = 1_000_000_003;

pub fn parse_iso_timestamp(ts_str: &str) -> f64 {
    let s = ts_str.trim();
    if let Ok(dt) = DateTime::parse_from_rfc3339(s) {
        return dt.timestamp() as f64 + (dt.timestamp_subsec_nanos() as f64) * 1e-9;
    }
    let normalized = s.replace('Z', "+00:00");
    if let Ok(dt) = DateTime::parse_from_rfc3339(&normalized) {
        return dt.timestamp() as f64 + (dt.timestamp_subsec_nanos() as f64) * 1e-9;
    }
    for fmt in [
        "%Y-%m-%dT%H:%M:%S%.f",
        "%Y-%m-%d %H:%M:%S%.f",
        "%Y-%m-%dT%H:%M:%S",
        "%Y-%m-%d %H:%M:%S",
    ] {
        if let Ok(ndt) = NaiveDateTime::parse_from_str(s, fmt) {
            let dt = ndt.and_utc();
            return dt.timestamp() as f64 + (dt.timestamp_subsec_nanos() as f64) * 1e-9;
        }
    }
    if let Ok(nd) = NaiveDate::parse_from_str(s, "%Y-%m-%d") {
        let dt = nd.and_hms_opt(12, 0, 0).unwrap().and_utc();
        return dt.timestamp() as f64;
    }
    Utc::now().timestamp() as f64
}

pub fn compute_preset_id(desired_retention: f64, mapping_profile_id: i64) -> i64 {
    let r_bucket = (desired_retention * 100.0).round() as i64;
    mapping_profile_id * 1000 + r_bucket
}

struct ReplayRow {
    node_id: Option<i64>,
    sm_element_id: Option<i64>,
    grade_raw: i32,
    duration_ms: i64,
    duration_sanitized_ms: i64,
    reviewed_at: String,
    node_status: Option<String>,
    concept_id: Option<i64>,
    note_group_id: Option<i64>,
}

#[derive(Clone, Debug, Serialize)]
pub struct ReplaySummary {
    pub profile_name: String,
    pub total_events: usize,
    pub active_card_count: i64,
    pub pruned_deleted_cards: i64,
    pub pruned_deleted_notes: i64,
    pub pruned_deleted_decks: i64,
    pub global_step_count: u64,
    pub duration_sec: f64,
}

#[derive(Clone, Debug, Serialize)]
pub struct BinStat {
    pub bin: usize,
    pub count: usize,
    pub mean_p: f64,
    pub mean_y: f64,
}

#[derive(Clone, Debug, Serialize)]
pub struct BenchmarkResult {
    pub profile_name: String,
    pub total_events: usize,
    pub log_loss: f64,
    pub brier_score: f64,
    pub rmse_bins: f64,
    pub bin_stats: Vec<BinStat>,
    pub duration_sec: f64,
}

#[derive(Clone, Debug, Serialize)]
pub struct BenchmarkComparison {
    pub fixed_pass_threshold_raw: i32,
    pub recommended_profile: String,
    pub results: Vec<BenchmarkResult>,
}

fn load_replay_rows(db: &Database) -> Result<Vec<ReplayRow>, String> {
    let conn = db.connect()?;
    let mut stmt = conn
        .prepare(
            "SELECT r.node_id, r.sm_element_id, r.grade_raw, r.duration_ms,
                    r.duration_sanitized_ms, r.reviewed_at,
                    n.status, n.concept_id, n.note_group_id
             FROM review_logs r
             LEFT JOIN knowledge_nodes n ON r.node_id = n.id
             WHERE r.is_undone = 0
               AND r.action_type = 'review'
               AND r.grade_raw IS NOT NULL
             ORDER BY r.reviewed_at ASC, r.id ASC",
        )
        .map_err(|e| e.to_string())?;
    let rows = stmt
        .query_map([], |r| {
            Ok(ReplayRow {
                node_id: r.get(0)?,
                sm_element_id: r.get(1)?,
                grade_raw: r.get(2)?,
                duration_ms: r.get(3)?,
                duration_sanitized_ms: r.get(4)?,
                reviewed_at: r.get(5)?,
                node_status: r.get(6)?,
                concept_id: r.get(7)?,
                note_group_id: r.get(8)?,
            })
        })
        .map_err(|e| e.to_string())?;
    Ok(rows.flatten().collect())
}

pub fn replay_collection_history(
    db: &Database,
    engine: &RwkvEngine,
    mapping_profile_name: Option<&str>,
    snapshot_path: Option<&Path>,
    user_id: i64,
) -> Result<(ReplaySummary, RwkvFeatureBuilder), String> {
    let t0 = Instant::now();
    let profile = db.get_mapping_profile(mapping_profile_name)?;
    let desired_r = db
        .get_setting("desired_retention", json!(0.90))
        .as_f64()
        .unwrap_or(0.90);
    let cap_ms = db
        .get_setting("duration_cap_ms", json!(MAX_DURATION_MS))
        .as_i64()
        .unwrap_or(MAX_DURATION_MS);
    let preset_id = compute_preset_id(desired_r, profile.id);

    let rows = load_replay_rows(db)?;
    engine.reset_state();
    let mut fb = RwkvFeatureBuilder::new();

    let mut dead_cards: HashSet<i64> = HashSet::new();
    let mut dead_notes: HashSet<i64> = HashSet::new();
    let mut dead_decks: HashSet<i64> = HashSet::new();
    let mut last_ts: f64 = 0.0;

    for row in &rows {
        let mut ts = parse_iso_timestamp(&row.reviewed_at);
        if ts < last_ts {
            ts = last_ts + 0.001;
        }
        last_ts = ts;

        let is_deleted = row.node_id.is_none() || row.node_status.as_deref() == Some("deleted");
        let (card_id, deck_id, note_id) = if is_deleted {
            let cid = row
                .sm_element_id
                .map(|s| DELETED_CARD_ID + s)
                .unwrap_or(DELETED_CARD_ID);
            dead_cards.insert(cid);
            dead_notes.insert(DELETED_NOTE_ID);
            dead_decks.insert(DELETED_DECK_ID);
            (cid, DELETED_DECK_ID, DELETED_NOTE_ID)
        } else {
            let nid = row.node_id.unwrap();
            let cid = row.concept_id.unwrap_or(0);
            let ngid = row.note_group_id.unwrap_or(nid);
            (nid, cid, ngid)
        };

        let raw_dur = if row.duration_sanitized_ms > 0 {
            Some(row.duration_sanitized_ms)
        } else if row.duration_ms > 0 {
            Some(row.duration_ms)
        } else {
            None
        };
        let (dur_ms, _) = sanitize_duration_ms(raw_dur, None, cap_ms);
        let rating_1_4 = *profile.mapping.get(&row.grade_raw).unwrap_or(&1);

        let (feat, _) = fb.build_and_commit_update_features(
            card_id,
            deck_id,
            note_id,
            preset_id,
            ts,
            rating_1_4,
            dur_ms,
        );
        let ids = [card_id, deck_id, note_id, preset_id, user_id];
        engine.step(&feat, &ids, false)?;
    }

    let dc_vec: Vec<i64> = dead_cards.into_iter().collect();
    let dn_vec: Vec<i64> = dead_notes.into_iter().collect();
    let dd_vec: Vec<i64> = dead_decks.into_iter().collect();

    let pruned_cards = engine.prune_entities(0, &dc_vec);
    let pruned_decks = engine.prune_entities(1, &dd_vec);
    let pruned_notes = engine.prune_entities(2, &dn_vec);

    if let Some(sp) = snapshot_path {
        let sha = engine.save_state_atomic(sp)?;
        let conn = db.connect()?;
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
                sp.to_string_lossy().to_string(),
                last_log_id,
                engine.global_step_count() as i64,
                engine.stream_entity_count(0),
                sha
            ],
        );
    }

    let summary = ReplaySummary {
        profile_name: profile.name,
        total_events: rows.len(),
        active_card_count: engine.stream_entity_count(0),
        pruned_deleted_cards: pruned_cards,
        pruned_deleted_notes: pruned_notes,
        pruned_deleted_decks: pruned_decks,
        global_step_count: engine.global_step_count(),
        duration_sec: (t0.elapsed().as_secs_f64() * 1000.0).round() / 1000.0,
    };
    Ok((summary, fb))
}

fn evaluate_single_profile(
    db: &Database,
    engine: &RwkvEngine,
    profile_name: &str,
    rows: &[ReplayRow],
    desired_r: f64,
    cap_ms: i64,
    user_id: i64,
) -> Result<BenchmarkResult, String> {
    let t0 = Instant::now();
    let profile = db.get_mapping_profile(Some(profile_name))?;
    let preset_id = compute_preset_id(desired_r, profile.id);

    engine.reset_state();
    let mut fb = RwkvFeatureBuilder::new();
    let mut seen_cards: HashSet<i64> = HashSet::new();

    let mut preds: Vec<f64> = Vec::with_capacity(rows.len());
    let mut labels: Vec<f64> = Vec::with_capacity(rows.len());
    let mut last_ts: f64 = 0.0;

    for row in rows {
        let mut ts = parse_iso_timestamp(&row.reviewed_at);
        if ts < last_ts {
            ts = last_ts + 0.001;
        }
        last_ts = ts;

        let is_deleted = row.node_id.is_none() || row.node_status.as_deref() == Some("deleted");
        let (card_id, deck_id, note_id) = if is_deleted {
            let cid = row
                .sm_element_id
                .map(|s| DELETED_CARD_ID + s)
                .unwrap_or(DELETED_CARD_ID);
            (cid, DELETED_DECK_ID, DELETED_NOTE_ID)
        } else {
            let nid = row.node_id.unwrap();
            let cid = row.concept_id.unwrap_or(0);
            let ngid = row.note_group_id.unwrap_or(nid);
            (nid, cid, ngid)
        };

        let raw_dur = if row.duration_sanitized_ms > 0 {
            Some(row.duration_sanitized_ms)
        } else if row.duration_ms > 0 {
            Some(row.duration_ms)
        } else {
            None
        };
        let (dur_ms, _) = sanitize_duration_ms(raw_dur, None, cap_ms);
        let ids = [card_id, deck_id, note_id, preset_id, user_id];

        if seen_cards.contains(&card_id) {
            let q_feat = fb.build_query_features(card_id, deck_id, note_id, preset_id, ts, dur_ms);
            let out = engine.step(&q_feat, &ids, true)?;
            let p = (out.p_imm as f64).clamp(1e-6, 1.0 - 1e-6);
            // Fixed ground-truth y = (grade_raw >= 3) across ALL schemes
            let y = if row.grade_raw >= 3 { 1.0 } else { 0.0 };
            preds.push(p);
            labels.push(y);
        }

        let rating_1_4 = *profile.mapping.get(&row.grade_raw).unwrap_or(&1);
        let (u_feat, _) = fb.build_and_commit_update_features(
            card_id,
            deck_id,
            note_id,
            preset_id,
            ts,
            rating_1_4,
            dur_ms,
        );
        engine.step(&u_feat, &ids, false)?;
        seen_cards.insert(card_id);
    }

    let n = preds.len();
    let (log_loss, brier_score, rmse_bins, bin_stats) = if n == 0 {
        (0.0, 0.0, 0.0, Vec::new())
    } else {
        let mut ll_sum = 0.0;
        let mut br_sum = 0.0;
        let mut bin_p_sum = [0.0f64; 10];
        let mut bin_y_sum = [0.0f64; 10];
        let mut bin_cnt = [0usize; 10];

        for (&p, &y) in preds.iter().zip(labels.iter()) {
            ll_sum += -(y * p.ln() + (1.0 - y) * (1.0 - p).ln());
            br_sum += (p - y) * (p - y);
            let b = ((p * 10.0).floor() as usize).min(9);
            bin_p_sum[b] += p;
            bin_y_sum[b] += y;
            bin_cnt[b] += 1;
        }

        let mut stats = Vec::new();
        let mut weighted_sq = 0.0;
        for b in 0..10 {
            if bin_cnt[b] > 0 {
                let mp = bin_p_sum[b] / (bin_cnt[b] as f64);
                let my = bin_y_sum[b] / (bin_cnt[b] as f64);
                weighted_sq += (bin_cnt[b] as f64) * (mp - my) * (mp - my);
                stats.push(BinStat {
                    bin: b,
                    count: bin_cnt[b],
                    mean_p: (mp * 10000.0).round() / 10000.0,
                    mean_y: (my * 10000.0).round() / 10000.0,
                });
            }
        }
        (
            ll_sum / (n as f64),
            br_sum / (n as f64),
            (weighted_sq / (n as f64)).sqrt(),
            stats,
        )
    };

    let dur = (t0.elapsed().as_secs_f64() * 1000.0).round() / 1000.0;
    let conn = db.connect()?;
    let _ = conn.execute(
        "INSERT INTO benchmark_runs (
            mapping_profile_id, total_events, log_loss, brier_score, rmse_bins, bin_stats_json, duration_sec
         ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
        params![
            profile.id,
            n as i64,
            log_loss,
            brier_score,
            rmse_bins,
            serde_json::to_string(&bin_stats).unwrap_or_else(|_| "[]".to_string()),
            dur
        ],
    );

    Ok(BenchmarkResult {
        profile_name: profile.name,
        total_events: n,
        log_loss,
        brier_score,
        rmse_bins,
        bin_stats,
        duration_sec: dur,
    })
}

pub fn compare_mapping_profiles(
    db: &Database,
    model_dir: &Path,
    profile_names: Option<Vec<String>>,
    user_id: i64,
) -> Result<BenchmarkComparison, String> {
    let names = match profile_names {
        Some(v) if !v.is_empty() => v,
        _ => db
            .list_mapping_profiles()?
            .into_iter()
            .map(|p| p.name)
            .collect(),
    };
    let desired_r = db
        .get_setting("desired_retention", json!(0.90))
        .as_f64()
        .unwrap_or(0.90);
    let cap_ms = db
        .get_setting("duration_cap_ms", json!(MAX_DURATION_MS))
        .as_i64()
        .unwrap_or(MAX_DURATION_MS);

    let rows = load_replay_rows(db)?;
    // Isolated temporary engine instance so live RWKV state is never perturbed!
    let bench_engine = RwkvEngine::load(model_dir)?;

    let mut results = Vec::new();
    for name in &names {
        let res = evaluate_single_profile(db, &bench_engine, name, &rows, desired_r, cap_ms, user_id)?;
        results.push(res);
    }

    let recommended = results
        .iter()
        .min_by(|a, b| a.log_loss.partial_cmp(&b.log_loss).unwrap_or(std::cmp::Ordering::Equal))
        .map(|r| r.profile_name.clone())
        .unwrap_or_else(|| "scheme_a_sm_official".to_string());

    Ok(BenchmarkComparison {
        fixed_pass_threshold_raw: 3,
        recommended_profile: recommended,
        results,
    })
}
