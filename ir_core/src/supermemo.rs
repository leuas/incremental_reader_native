use crate::db::Database;
use crate::feature_builder::NEUTRAL_DURATION_MS;
use chrono::{Duration, NaiveDate, NaiveDateTime, Utc};
use encoding_rs::{UTF_16BE, UTF_16LE, WINDOWS_1252};
use quick_xml::events::Event;
use quick_xml::Reader;
use regex::Regex;
use rusqlite::params;
use serde::Serialize;
use std::collections::HashMap;
use std::fs;
use std::path::Path;

#[derive(Clone, Debug, Serialize)]
pub struct ImportStats {
    pub nodes_imported: usize,
    pub reviews_imported: usize,
    pub topic_reads_imported: usize,
    pub deleted_history_events: usize,
    pub coldstart_events: usize,
    pub used_embedded_rephist: bool,
}

#[derive(Clone, Debug)]
struct ParsedElement {
    sm_id: i64,
    node_type: String, // "concept" | "topic" | "item"
    parent_sm_id: Option<i64>,
    title: String,
    content_html: String,
    answer_html: String,
    priority: Option<f64>,
    status: String,
    interval_days: f64,
    repetitions: i64,
    lapses: i64,
    a_factor: f64,
    last_rep: Option<String>,
    next_rep: Option<String>,
    embedded_rephist: Option<String>,
}

#[derive(Clone, Debug)]
struct ParsedHistoryEvent {
    sm_element_id: i64,
    action_type: String, // "review" | "topic_read" | "dismiss"
    grade_raw: Option<i32>,
    interval_days: f64,
    priority: Option<f64>,
    rep_num: i64,
    laps_num: i64,
    seq_in_file: usize,
    ts_secs: f64,
    reviewed_at_iso: String,
    header_title: Option<String>,
}

pub fn decode_export_bytes(bytes: &[u8]) -> String {
    if bytes.starts_with(&[0xEF, 0xBB, 0xBF]) {
        return String::from_utf8_lossy(&bytes[3..]).into_owned();
    }
    if bytes.starts_with(&[0xFF, 0xFE]) {
        let (cow, _, _) = UTF_16LE.decode(&bytes[2..]);
        return cow.into_owned();
    }
    if bytes.starts_with(&[0xFE, 0xFF]) {
        let (cow, _, _) = UTF_16BE.decode(&bytes[2..]);
        return cow.into_owned();
    }
    if let Ok(s) = std::str::from_utf8(bytes) {
        return s.to_string();
    }
    let (cow, _, _) = WINDOWS_1252.decode(bytes);
    cow.into_owned()
}

fn unescape_html_once(input: &str) -> String {
    if !input.contains('&') {
        return input.to_string();
    }
    let mut out = String::with_capacity(input.len());
    let bytes = input.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'&' {
            if let Some(semi_rel) = input[i..].find(';') {
                if semi_rel <= 12 {
                    let entity = &input[i + 1..i + semi_rel];
                    let decoded: Option<String> = if let Some(num_str) = entity.strip_prefix("#x").or_else(|| entity.strip_prefix("#X")) {
                        u32::from_str_radix(num_str, 16)
                            .ok()
                            .and_then(char::from_u32)
                            .map(|c| c.to_string())
                    } else if let Some(num_str) = entity.strip_prefix('#') {
                        num_str
                            .parse::<u32>()
                            .ok()
                            .and_then(char::from_u32)
                            .map(|c| c.to_string())
                    } else {
                        match entity {
                            "amp" => Some("&".to_string()),
                            "lt" => Some("<".to_string()),
                            "gt" => Some(">".to_string()),
                            "quot" => Some("\"".to_string()),
                            "apos" => Some("'".to_string()),
                            "nbsp" => Some(" ".to_string()),
                            _ => None,
                        }
                    };
                    if let Some(d) = decoded {
                        out.push_str(&d);
                        i += semi_rel + 1;
                        continue;
                    }
                }
            }
        }
        let ch = input[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

fn unescape_html_double(input: &str) -> String {
    let first = unescape_html_once(input);
    let second = unescape_html_once(&first);
    second.trim().to_string()
}

fn strip_html_tags(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut in_tag = false;
    for c in input.chars() {
        match c {
            '<' => in_tag = true,
            '>' => {
                in_tag = false;
                out.push(' ');
            }
            _ if !in_tag => out.push(c),
            _ => {}
        }
    }
    out.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn parse_sm_date(date_str: &str) -> Option<NaiveDate> {
    let s = date_str.trim();
    for fmt in ["%d.%m.%Y", "%Y-%m-%d", "%m/%d/%Y", "%d/%m/%Y", "%b %d, %Y"] {
        if let Ok(d) = NaiveDate::parse_from_str(s, fmt) {
            return Some(d);
        }
    }
    None
}

fn parse_sm_date_hour(date_str: &str, hour_str: Option<&str>, fallback_seq: usize) -> Option<(f64, String)> {
    let d = parse_sm_date(date_str)?;
    let midnight = d.and_hms_opt(0, 0, 0)?;
    let dt: NaiveDateTime = if let Some(hs) = hour_str {
        let hs_t = hs.trim();
        if let Ok(dec_h) = hs_t.parse::<f64>() {
            // Supports circadian decimal Hour >= 24.0 (e.g. 25.903, 27.167, 47.022)
            let secs = (dec_h * 3600.0).round() as i64;
            midnight + Duration::seconds(secs)
        } else if hs_t.contains(':') {
            let parts: Vec<i64> = hs_t.split(':').filter_map(|p| p.parse().ok()).collect();
            let h = *parts.first().unwrap_or(&12);
            let m = *parts.get(1).unwrap_or(&0);
            let s = *parts.get(2).unwrap_or(&0);
            midnight + Duration::seconds(h * 3600 + m * 60 + s)
        } else {
            midnight + Duration::seconds(12 * 3600 + (fallback_seq as i64 % 3600))
        }
    } else {
        midnight + Duration::seconds(12 * 3600 + (fallback_seq as i64 % 3600))
    };
    let utc = dt.and_utc();
    Some((utc.timestamp() as f64, utc.to_rfc3339()))
}

fn classify_sm_grade(grade_code: i32, elem_kind: Option<&str>) -> (String, Option<i32>) {
    // SuperMemo 18/19 grade codes:
    // 0..5 -> Item recall grade (unless explicitly marked Topic with non-item action)
    // 10   -> Topic repetition (topic_read, excluded from RWKV/Benchmark)
    // 12   -> Dismiss (excluded from RWKV/Benchmark, marks node dismissed)
    // 8/9/13 -> Memorize / Reset / Forget (excluded from RWKV/Benchmark)
    if (0..=5).contains(&grade_code) {
        if elem_kind == Some("topic") || elem_kind == Some("concept") {
            return ("topic_read".to_string(), None);
        }
        return ("review".to_string(), Some(grade_code));
    }
    if grade_code == 12 {
        return ("dismiss".to_string(), None);
    }
    ("topic_read".to_string(), None)
}

fn parse_repetition_history_text(text: &str) -> (Vec<ParsedHistoryEvent>, HashMap<i64, String>) {
    let header_re = Regex::new(r"^(Topic|Item|Concept)\s+#([\d,]+)\s*:\s*(.*)$").unwrap();
    let kv_re = Regex::new(r"([A-Za-z_]+)=([^\s]+)").unwrap();

    let mut events = Vec::new();
    let mut header_titles: HashMap<i64, String> = HashMap::new();
    let mut cur_kind: Option<String> = None;
    let mut cur_elem_id: Option<i64> = None;
    let mut cur_title: Option<String> = None;

    for (seq, raw_line) in text.lines().enumerate() {
        let line = raw_line.trim();
        if line.is_empty()
            || line.starts_with("Repetition history")
            || line.starts_with("Collection=")
            || line.starts_with("Date=")
        {
            continue;
        }
        if let Some(caps) = header_re.captures(line) {
            let kind = caps[1].to_lowercase();
            let id_clean = caps[2].replace(',', "");
            if let Ok(eid) = id_clean.parse::<i64>() {
                let title = unescape_html_double(&caps[3]);
                if !title.is_empty() {
                    header_titles.entry(eid).or_insert_with(|| title.clone());
                }
                cur_kind = Some(kind);
                cur_elem_id = Some(eid);
                cur_title = if title.is_empty() { None } else { Some(title) };
            }
            continue;
        }

        let mut kv: HashMap<String, String> = HashMap::new();
        for caps in kv_re.captures_iter(line) {
            kv.insert(caps[1].to_lowercase(), caps[2].to_string());
        }
        let Some(date_s) = kv.get("date") else {
            continue;
        };
        let sm_id = kv
            .get("elno")
            .or_else(|| kv.get("element"))
            .and_then(|s| s.replace(',', "").parse::<i64>().ok())
            .or(cur_elem_id);
        let Some(eid) = sm_id else {
            continue;
        };
        let Some((ts_secs, iso)) =
            parse_sm_date_hour(date_s, kv.get("hour").map(|s| s.as_str()), seq)
        else {
            continue;
        };

        let grade_code = kv
            .get("grade")
            .and_then(|s| s.parse::<i32>().ok())
            .unwrap_or(10);
        let (action_type, grade_raw) = classify_sm_grade(grade_code, cur_kind.as_deref());
        let interval_days = kv
            .get("int")
            .and_then(|s| s.parse::<f64>().ok())
            .unwrap_or(0.0);
        let priority = kv
            .get("priority")
            .and_then(|s| s.parse::<f64>().ok())
            .map(|p| p.clamp(0.0, 100.0));
        let rep_num = kv
            .get("rep")
            .and_then(|s| s.parse::<i64>().ok())
            .unwrap_or(0);
        let laps_num = kv
            .get("laps")
            .and_then(|s| s.parse::<i64>().ok())
            .unwrap_or(0);

        events.push(ParsedHistoryEvent {
            sm_element_id: eid,
            action_type,
            grade_raw,
            interval_days,
            priority,
            rep_num,
            laps_num,
            seq_in_file: seq,
            ts_secs,
            reviewed_at_iso: iso,
            header_title: cur_title.clone(),
        });
    }

    // Reverse-chronological blocks -> strict chronological order
    events.sort_by(|a, b| {
        a.ts_secs
            .partial_cmp(&b.ts_secs)
            .unwrap_or(std::cmp::Ordering::Equal)
            .then_with(|| a.laps_num.cmp(&b.laps_num))
            .then_with(|| a.rep_num.cmp(&b.rep_num))
            .then_with(|| a.seq_in_file.cmp(&b.seq_in_file))
    });

    (events, header_titles)
}

fn parse_supermemo_xml(xml_text: &str) -> Result<Vec<ParsedElement>, String> {
    let mut reader = Reader::from_str(xml_text);
    reader.config_mut().trim_text(false);

    let mut elements: Vec<ParsedElement> = Vec::new();
    let mut elem_stack: Vec<ParsedElement> = Vec::new();
    let mut tag_stack: Vec<String> = Vec::new();
    let mut text_buf = String::new();
    let mut synthetic_id: i64 = 900_000_000;

    loop {
        match reader.read_event() {
            Ok(Event::Start(e)) => {
                let tag = String::from_utf8_lossy(e.name().as_ref()).to_string();
                let tag_lower = tag.to_lowercase();
                if tag_lower == "supermemoelement" {
                    let parent_sm_id = elem_stack.last().map(|p| p.sm_id);
                    elem_stack.push(ParsedElement {
                        sm_id: -1,
                        node_type: "topic".to_string(),
                        parent_sm_id,
                        title: String::new(),
                        content_html: String::new(),
                        answer_html: String::new(),
                        priority: None,
                        status: "active".to_string(),
                        interval_days: 0.0,
                        repetitions: 0,
                        lapses: 0,
                        a_factor: 2.5,
                        last_rep: None,
                        next_rep: None,
                        embedded_rephist: None,
                    });
                }
                tag_stack.push(tag_lower);
                text_buf.clear();
            }
            Ok(Event::Text(e)) => {
                if let Ok(t) = e.unescape() {
                    text_buf.push_str(&t);
                }
            }
            Ok(Event::CData(e)) => {
                let t = String::from_utf8_lossy(e.as_ref());
                text_buf.push_str(&t);
            }
            Ok(Event::End(e)) => {
                let tag_lower = String::from_utf8_lossy(e.name().as_ref()).to_lowercase();
                if tag_lower == "supermemoelement" {
                    if let Some(mut finished) = elem_stack.pop() {
                        if finished.sm_id < 0 {
                            synthetic_id += 1;
                            finished.sm_id = synthetic_id;
                        }
                        if finished.title.is_empty() {
                            let plain = strip_html_tags(&finished.content_html);
                            finished.title = if plain.is_empty() {
                                format!("Element #{}", finished.sm_id)
                            } else {
                                plain.chars().take(80).collect()
                            };
                        }
                        elements.push(finished);
                    }
                } else if let Some(cur) = elem_stack.last_mut() {
                    let val = text_buf.trim();
                    match tag_lower.as_str() {
                        "id" => {
                            if let Ok(id) = val.parse::<i64>() {
                                cur.sm_id = id;
                            }
                        }
                        "type" => {
                            let tl = val.to_lowercase();
                            cur.node_type = if tl == "item" {
                                "item".to_string()
                            } else if tl == "concept" {
                                "concept".to_string()
                            } else {
                                "topic".to_string()
                            };
                        }
                        "title" => {
                            cur.title = unescape_html_double(val);
                        }
                        "question" => {
                            cur.content_html = unescape_html_double(&text_buf);
                        }
                        "answer" => {
                            cur.answer_html = unescape_html_double(&text_buf);
                        }
                        "priority" => {
                            if let Ok(p) = val.parse::<f64>() {
                                cur.priority = Some(p.clamp(0.0, 100.0));
                            }
                        }
                        "dismissed" => {
                            if val == "true" || val == "1" {
                                cur.status = "dismissed".to_string();
                            }
                        }
                        "interval" => {
                            if let Ok(ivl) = val.parse::<f64>() {
                                cur.interval_days = ivl;
                            }
                        }
                        "repetitions" => {
                            if let Ok(r) = val.parse::<i64>() {
                                cur.repetitions = r;
                            }
                        }
                        "lapses" => {
                            if let Ok(l) = val.parse::<i64>() {
                                cur.lapses = l;
                            }
                        }
                        "afactor" => {
                            if let Ok(af) = val.parse::<f64>() {
                                cur.a_factor = af;
                            }
                        }
                        "lastrepetition" => {
                            if !val.is_empty() {
                                cur.last_rep = Some(val.to_string());
                            }
                        }
                        "nextrepetition" => {
                            if !val.is_empty() {
                                cur.next_rep = Some(val.to_string());
                            }
                        }
                        "rephist" => {
                            if !val.is_empty() {
                                cur.embedded_rephist = Some(text_buf.clone());
                            }
                        }
                        _ => {}
                    }
                }
                tag_stack.pop();
                text_buf.clear();
            }
            Ok(Event::Eof) => break,
            Err(e) => return Err(format!("XML parse error: {}", e)),
            _ => {}
        }
    }

    // Reverse so parents appear before children
    elements.reverse();
    Ok(elements)
}

pub fn import_supermemo_files(
    db: &Database,
    xml_path: &Path,
    history_path: Option<&Path>,
) -> Result<ImportStats, String> {
    let xml_bytes = fs::read(xml_path)
        .map_err(|e| format!("Failed reading XML ({}): {}", xml_path.display(), e))?;
    let xml_text = decode_export_bytes(&xml_bytes);
    let mut elements = parse_supermemo_xml(&xml_text)?;

    // Parse external history if given, else harvest embedded <RepHist>
    let mut used_embedded = false;
    let (mut history_events, mut header_titles) = if let Some(hp) = history_path {
        let h_bytes = fs::read(hp)
            .map_err(|e| format!("Failed reading History ({}): {}", hp.display(), e))?;
        let h_text = decode_export_bytes(&h_bytes);
        parse_repetition_history_text(&h_text)
    } else {
        let mut combined = String::new();
        for el in &elements {
            if let Some(ref rh) = el.embedded_rephist {
                let kind_label = match el.node_type.as_str() {
                    "item" => "Item",
                    "concept" => "Concept",
                    _ => "Topic",
                };
                combined.push_str(&format!("{} #{}: {}\n{}\n", kind_label, el.sm_id, el.title, rh));
            }
        }
        if !combined.is_empty() {
            used_embedded = true;
            parse_repetition_history_text(&combined)
        } else {
            (Vec::new(), HashMap::new())
        }
    };

    // Extract latest Priority & Dismiss status per sm_element_id from history
    let mut latest_priority: HashMap<i64, f64> = HashMap::new();
    let mut dismissed_sm_ids: HashMap<i64, bool> = HashMap::new();
    for ev in &history_events {
        if let Some(p) = ev.priority {
            latest_priority.insert(ev.sm_element_id, p);
        }
        if ev.action_type == "dismiss" {
            dismissed_sm_ids.insert(ev.sm_element_id, true);
        } else {
            dismissed_sm_ids.insert(ev.sm_element_id, false);
        }
        if let Some(ref t) = ev.header_title {
            header_titles.entry(ev.sm_element_id).or_insert_with(|| t.clone());
        }
    }

    for el in &mut elements {
        if el.priority.is_none() {
            if let Some(&p) = latest_priority.get(&el.sm_id) {
                el.priority = Some(p);
            }
        }
        if el.status == "active" && *dismissed_sm_ids.get(&el.sm_id).unwrap_or(&false) {
            el.status = "dismissed".to_string();
        }
        if el.title.starts_with("Element #") {
            if let Some(ht) = header_titles.get(&el.sm_id) {
                el.title = ht.clone();
            }
        }
    }

    let mut conn = db.connect()?;
    let tx = conn.transaction().map_err(|e| e.to_string())?;

    let mut sm_to_db_id: HashMap<i64, i64> = HashMap::new();
    let mut sm_to_concept_db: HashMap<i64, Option<i64>> = HashMap::new();
    let mut sm_to_root_topic_db: HashMap<i64, Option<i64>> = HashMap::new();
    let mut sm_to_type: HashMap<i64, String> = HashMap::new();

    for (idx, el) in elements.iter().enumerate() {
        let parent_db_id = el.parent_sm_id.and_then(|pid| sm_to_db_id.get(&pid).copied());
        let parent_concept = el.parent_sm_id.and_then(|pid| sm_to_concept_db.get(&pid).copied().flatten());
        let parent_root_topic = el.parent_sm_id.and_then(|pid| sm_to_root_topic_db.get(&pid).copied().flatten());
        let parent_is_topic = el
            .parent_sm_id
            .and_then(|pid| sm_to_type.get(&pid))
            .map(|t| t == "topic")
            .unwrap_or(false);

        let prio = el.priority.unwrap_or(50.0).clamp(0.0, 100.0);
        let last_rep_iso = el
            .last_rep
            .as_deref()
            .and_then(|s| parse_sm_date_hour(s, None, idx))
            .map(|(_, iso)| iso);
        let next_rep_iso = el
            .next_rep
            .as_deref()
            .and_then(|s| parse_sm_date_hour(s, None, idx))
            .map(|(_, iso)| iso);

        tx.execute(
            "INSERT INTO knowledge_nodes (
                sm_element_id, node_type, parent_id, root_topic_id, concept_id, note_group_id,
                sort_order, title, content_html, answer_html,
                priority, status, interval_days, repetitions, lapses, a_factor,
                last_review_at, next_review_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, 0, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17)
             ON CONFLICT(sm_element_id) DO UPDATE SET
                node_type = excluded.node_type,
                parent_id = excluded.parent_id,
                root_topic_id = excluded.root_topic_id,
                concept_id = excluded.concept_id,
                sort_order = excluded.sort_order,
                title = excluded.title,
                content_html = excluded.content_html,
                answer_html = excluded.answer_html,
                priority = excluded.priority,
                status = excluded.status,
                interval_days = excluded.interval_days,
                repetitions = excluded.repetitions,
                lapses = excluded.lapses,
                a_factor = excluded.a_factor,
                last_review_at = COALESCE(excluded.last_review_at, knowledge_nodes.last_review_at),
                next_review_at = COALESCE(excluded.next_review_at, knowledge_nodes.next_review_at),
                updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now')",
            params![
                el.sm_id,
                el.node_type,
                parent_db_id,
                parent_root_topic,
                parent_concept,
                idx as i64,
                el.title,
                el.content_html,
                el.answer_html,
                prio,
                el.status,
                el.interval_days,
                el.repetitions,
                el.lapses,
                el.a_factor,
                last_rep_iso,
                next_rep_iso,
            ],
        )
        .map_err(|e| format!("Node upsert failed (sm_id={}): {}", el.sm_id, e))?;

        let db_id: i64 = tx
            .query_row(
                "SELECT id FROM knowledge_nodes WHERE sm_element_id = ?1",
                params![el.sm_id],
                |r| r.get(0),
            )
            .map_err(|e| e.to_string())?;

        let eff_concept = if el.node_type == "concept" {
            Some(db_id)
        } else {
            parent_concept
        };
        let eff_root_topic = if parent_root_topic.is_some() {
            parent_root_topic
        } else if el.node_type == "topic" {
            Some(db_id)
        } else if parent_is_topic {
            parent_db_id
        } else {
            None
        };
        let note_group_id = if el.node_type == "item" {
            parent_db_id.unwrap_or(db_id)
        } else {
            db_id
        };

        tx.execute(
            "UPDATE knowledge_nodes SET concept_id = ?1, root_topic_id = ?2, note_group_id = ?3 WHERE id = ?4",
            params![eff_concept, eff_root_topic, note_group_id, db_id],
        )
        .map_err(|e| e.to_string())?;

        sm_to_db_id.insert(el.sm_id, db_id);
        sm_to_concept_db.insert(el.sm_id, eff_concept);
        sm_to_root_topic_db.insert(el.sm_id, eff_root_topic);
        sm_to_type.insert(el.sm_id, el.node_type.clone());
    }

    // Replace previously imported supermemo_history / coldstart rows cleanly (preserve live reviews!)
    tx.execute(
        "DELETE FROM review_logs WHERE source IN ('supermemo_history', 'supermemo_xml_coldstart')",
        [],
    )
    .map_err(|e| e.to_string())?;

    let mut reviews_imported = 0usize;
    let mut topic_reads_imported = 0usize;
    let mut deleted_history_events = 0usize;
    let mut coldstart_events = 0usize;

    if !history_events.is_empty() {
        let mut stmt = tx
            .prepare(
                "INSERT INTO review_logs (
                    node_id, sm_element_id, grade_raw, action_type,
                    duration_ms, duration_sanitized_ms, is_timeout_replaced,
                    interval_before, priority_at_review, reviewed_at, source, is_undone
                 ) VALUES (?1, ?2, ?3, ?4, 0, ?5, 0, ?6, ?7, ?8, 'supermemo_history', 0)",
            )
            .map_err(|e| e.to_string())?;

        for ev in history_events.drain(..) {
            let db_node_id = sm_to_db_id.get(&ev.sm_element_id).copied();
            if db_node_id.is_none() {
                deleted_history_events += 1;
            }
            if ev.action_type == "review" && ev.grade_raw.is_some() {
                reviews_imported += 1;
            } else {
                topic_reads_imported += 1;
            }
            stmt.execute(params![
                db_node_id,
                ev.sm_element_id,
                ev.grade_raw,
                ev.action_type,
                NEUTRAL_DURATION_MS,
                ev.interval_days,
                ev.priority,
                ev.reviewed_at_iso,
            ])
            .map_err(|e| e.to_string())?;
        }
    } else {
        // Coldstart fallback from XML <LearningData> when neither external nor embedded RepHist exists
        let mut stmt = tx
            .prepare(
                "INSERT INTO review_logs (
                    node_id, sm_element_id, grade_raw, action_type,
                    duration_ms, duration_sanitized_ms, is_timeout_replaced,
                    interval_before, priority_at_review, reviewed_at, source, is_undone
                 ) VALUES (?1, ?2, 4, 'review', 0, ?3, 0, ?4, ?5, ?6, 'supermemo_xml_coldstart', 0)",
            )
            .map_err(|e| e.to_string())?;

        for (idx, el) in elements.iter().enumerate() {
            if el.node_type == "item" && el.repetitions > 0 {
                let db_id = sm_to_db_id.get(&el.sm_id).copied();
                let iso = el
                    .last_rep
                    .as_deref()
                    .and_then(|s| parse_sm_date_hour(s, None, idx))
                    .map(|(_, s)| s)
                    .unwrap_or_else(|| Utc::now().to_rfc3339());
                stmt.execute(params![
                    db_id,
                    el.sm_id,
                    NEUTRAL_DURATION_MS,
                    el.interval_days,
                    el.priority.unwrap_or(50.0),
                    iso,
                ])
                .map_err(|e| e.to_string())?;
                coldstart_events += 1;
                reviews_imported += 1;
            }
        }
    }

    tx.commit().map_err(|e| e.to_string())?;

    Ok(ImportStats {
        nodes_imported: elements.len(),
        reviews_imported,
        topic_reads_imported,
        deleted_history_events,
        coldstart_events,
        used_embedded_rephist: used_embedded,
    })
}
