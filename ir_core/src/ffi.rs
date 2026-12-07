use crate::importers_extra;
use crate::service::{CreateNodeInput, IncrementalReaderService, PatchNodeInput};
use serde::Serialize;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::ffi::{c_char, CStr, CString};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

/// Thread-safe opaque handle shared across Swift main thread, background queues, and Cmd+Q exit hook.
pub struct IrHandle {
    service: Mutex<Option<IncrementalReaderService>>,
    init_error: Mutex<Option<String>>,
    db_path: Mutex<PathBuf>,
    model_dir: Mutex<Option<PathBuf>>,
    app_data_dir: PathBuf,
}

#[derive(Serialize)]
struct AppStatus {
    ready: bool,
    error: Option<String>,
    db_path: String,
    media_dir: String,
    model_dir: Option<String>,
}

fn expand_tilde(raw: &str) -> PathBuf {
    if let Some(rest) = raw.strip_prefix("~/") {
        if let Ok(home) = std::env::var("HOME") {
            return PathBuf::from(home).join(rest);
        }
    }
    PathBuf::from(raw)
}

fn read_env_key_from_file(path: &Path, key: &str) -> Option<String> {
    let text = fs::read_to_string(path).ok()?;
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        if let Some((k, v)) = trimmed.split_once('=') {
            if k.trim() == key {
                let val = v.trim().trim_matches('"').trim_matches('\'');
                if !val.is_empty() {
                    return Some(val.to_string());
                }
            }
        }
    }
    None
}

fn resolve_initial_paths(
    app_data_dir: &Path,
    db_override: Option<String>,
    model_override: Option<String>,
) -> (PathBuf, Option<PathBuf>) {
    let _ = dotenvy::dotenv();
    let home = std::env::var("HOME").ok().map(PathBuf::from);

    let mut model_dir: Option<PathBuf> = model_override
        .filter(|s| !s.trim().is_empty())
        .map(|s| expand_tilde(s.trim()))
        .or_else(|| {
            std::env::var("RWKV_MODEL_DIR")
                .ok()
                .map(|s| expand_tilde(&s))
        })
        .filter(|p| p.join("weights.f32.bin").exists());

    if model_dir.is_none() {
        let mut env_candidates = vec![app_data_dir.join(".env")];
        if let Some(ref h) = home {
            env_candidates.push(h.join("Downloads/incremental_reader/.env"));
            env_candidates.push(h.join("downloads/incremental_reader/.env"));
            env_candidates.push(h.join("Downloads/incremental_reader_tauri/.env"));
            env_candidates.push(h.join("Library/Application Support/com.incrementalreader.desktop/.env"));
            env_candidates.push(h.join("Library/Application Support/com.incrementalreader.app/.env"));
        }
        for ec in env_candidates {
            if let Some(v) = read_env_key_from_file(&ec, "RWKV_MODEL_DIR") {
                let p = expand_tilde(&v);
                if p.join("weights.f32.bin").exists() {
                    model_dir = Some(p);
                    break;
                }
            }
        }
    }

    if model_dir.is_none() {
        if let Some(ref h) = home {
            for cand in [
                h.join("Downloads/rwkv-big-instant-only"),
                h.join("Downloads/incremental_reader/rwkv-big-instant-only"),
                h.join("rwkv-big-instant-only"),
            ] {
                if cand.join("weights.f32.bin").exists() {
                    model_dir = Some(cand);
                    break;
                }
            }
        }
    }

    let db_path = if let Some(ov) = db_override.filter(|s| !s.trim().is_empty()) {
        expand_tilde(ov.trim())
    } else if let Ok(p) = std::env::var("IR_DB_PATH") {
        expand_tilde(&p)
    } else if let Some(v) = read_env_key_from_file(&app_data_dir.join(".env"), "IR_DB_PATH") {
        expand_tilde(&v)
    } else if let Some(ref h) = home {
        let existing_py_db = h.join("Downloads/incremental_reader/data/reader.db");
        if existing_py_db.exists() {
            existing_py_db
        } else {
            let existing_tauri_db =
                h.join("Library/Application Support/com.incrementalreader.desktop/reader.db");
            if existing_tauri_db.exists() {
                existing_tauri_db
            } else {
                app_data_dir.join("reader.db")
            }
        }
    } else {
        app_data_dir.join("reader.db")
    };

    (db_path, model_dir)
}

unsafe fn cstr_to_string(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    CStr::from_ptr(ptr).to_str().ok().map(|s| s.to_string())
}

fn into_c_json<T: Serialize>(res: Result<T, String>) -> *mut c_char {
    let envelope = match res {
        Ok(data) => json!({ "ok": true, "data": data }),
        Err(err) => json!({ "ok": false, "error": err }),
    };
    let s = serde_json::to_string(&envelope)
        .unwrap_or_else(|_| r#"{"ok":false,"error":"JSON serialization failed"}"#.to_string());
    CString::new(s)
        .unwrap_or_else(|_| CString::new(r#"{"ok":false,"error":"CString null byte"}"#).unwrap())
        .into_raw()
}

fn with_svc<T: Serialize, F: FnOnce(&mut IncrementalReaderService) -> Result<T, String>>(
    handle: *mut IrHandle,
    f: F,
) -> *mut c_char {
    if handle.is_null() {
        return into_c_json::<Value>(Err("Null IrHandle".to_string()));
    }
    let h = unsafe { &*handle };
    let mut guard = match h.service.lock() {
        Ok(g) => g,
        Err(_) => return into_c_json::<Value>(Err("Service mutex poisoned".to_string())),
    };
    let Some(svc) = guard.as_mut() else {
        return into_c_json::<Value>(Err(
            "引擎尚未初始化，请先选择 rwkv-big-instant-only 模型目录".to_string(),
        ));
    };
    into_c_json(f(svc))
}

fn build_status(h: &IrHandle) -> AppStatus {
    let ready = h.service.lock().map(|g| g.is_some()).unwrap_or(false);
    let error = h.init_error.lock().ok().and_then(|g| g.clone());
    let db_path = h
        .db_path
        .lock()
        .map(|g| g.clone())
        .unwrap_or_else(|_| h.app_data_dir.join("reader.db"));
    let media_dir = db_path
        .parent()
        .unwrap_or_else(|| Path::new("."))
        .join("media");
    let _ = fs::create_dir_all(&media_dir);
    let model_dir = h
        .model_dir
        .lock()
        .ok()
        .and_then(|g| g.as_ref().map(|p| p.to_string_lossy().to_string()));
    AppStatus {
        ready,
        error,
        db_path: db_path.to_string_lossy().to_string(),
        media_dir: media_dir.to_string_lossy().to_string(),
        model_dir,
    }
}

#[no_mangle]
pub extern "C" fn ir_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe {
            let _ = CString::from_raw(ptr);
        }
    }
}

#[no_mangle]
pub extern "C" fn ir_create(
    app_data_dir: *const c_char,
    db_path_opt: *const c_char,
    model_dir_opt: *const c_char,
) -> *mut IrHandle {
    let app_dir = unsafe { cstr_to_string(app_data_dir) }
        .filter(|s| !s.trim().is_empty())
        .map(|s| expand_tilde(s.trim()))
        .unwrap_or_else(|| {
            std::env::var("HOME")
                .map(|h| {
                    PathBuf::from(h)
                        .join("Library/Application Support/com.incrementalreader.native")
                })
                .unwrap_or_else(|_| PathBuf::from("./data"))
        });
    let _ = fs::create_dir_all(&app_dir);

    let db_ov = unsafe { cstr_to_string(db_path_opt) };
    let model_ov = unsafe { cstr_to_string(model_dir_opt) };
    let (db_path, model_dir) = resolve_initial_paths(&app_dir, db_ov, model_ov);

    let (svc_opt, err_opt) = match &model_dir {
        Some(mdir) => match IncrementalReaderService::new(&db_path, mdir) {
            Ok(svc) => (Some(svc), None),
            Err(e) => (None, Some(e)),
        },
        None => (
            None,
            Some("未自动找到 rwkv-big-instant-only 模型目录，请选择模型文件夹".to_string()),
        ),
    };

    Box::into_raw(Box::new(IrHandle {
        service: Mutex::new(svc_opt),
        init_error: Mutex::new(err_opt),
        db_path: Mutex::new(db_path),
        model_dir: Mutex::new(model_dir),
        app_data_dir: app_dir,
    }))
}

#[no_mangle]
pub extern "C" fn ir_destroy(handle: *mut IrHandle) {
    if handle.is_null() {
        return;
    }
    let boxed = unsafe { Box::from_raw(handle) };
    if let Ok(mut guard) = boxed.service.lock() {
        if let Some(svc) = guard.as_mut() {
            let _ = svc.flush_state_if_dirty();
        }
    };
}

#[no_mangle]
pub extern "C" fn ir_get_app_status(handle: *mut IrHandle) -> *mut c_char {
    if handle.is_null() {
        return into_c_json::<Value>(Err("Null IrHandle".to_string()));
    }
    let h = unsafe { &*handle };
    into_c_json(Ok(build_status(h)))
}

#[no_mangle]
pub extern "C" fn ir_configure_workspace(
    handle: *mut IrHandle,
    model_dir: *const c_char,
    db_path_opt: *const c_char,
) -> *mut c_char {
    if handle.is_null() {
        return into_c_json::<Value>(Err("Null IrHandle".to_string()));
    }
    let h = unsafe { &*handle };
    let Some(m_str) = (unsafe { cstr_to_string(model_dir) }) else {
        return into_c_json::<Value>(Err("Missing model_dir".to_string()));
    };
    let mpath = expand_tilde(m_str.trim());
    let db_path = match unsafe { cstr_to_string(db_path_opt) } {
        Some(p) if !p.trim().is_empty() => expand_tilde(p.trim()),
        _ => match h.db_path.lock() {
            Ok(g) => g.clone(),
            Err(_) => return into_c_json::<Value>(Err("Lock error".to_string())),
        },
    };

    let svc = match IncrementalReaderService::new(&db_path, &mpath) {
        Ok(s) => s,
        Err(e) => return into_c_json::<Value>(Err(e)),
    };

    let env_content = format!(
        "RWKV_MODEL_DIR=\"{}\"\nIR_DB_PATH=\"{}\"\n",
        mpath.to_string_lossy(),
        db_path.to_string_lossy()
    );
    let _ = fs::write(h.app_data_dir.join(".env"), env_content);

    if let Ok(mut g) = h.service.lock() {
        *g = Some(svc);
    }
    if let Ok(mut g) = h.init_error.lock() {
        *g = None;
    }
    if let Ok(mut g) = h.db_path.lock() {
        *g = db_path;
    }
    if let Ok(mut g) = h.model_dir.lock() {
        *g = Some(mpath);
    }

    into_c_json(Ok(build_status(h)))
}

#[no_mangle]
pub extern "C" fn ir_get_tree(handle: *mut IrHandle) -> *mut c_char {
    with_svc(handle, |s| s.get_tree())
}

#[no_mangle]
pub extern "C" fn ir_get_node(handle: *mut IrHandle, node_id: i64) -> *mut c_char {
    with_svc(handle, |s| s.get_node_detail(node_id))
}

#[no_mangle]
pub extern "C" fn ir_create_node(handle: *mut IrHandle, json_input: *const c_char) -> *mut c_char {
    let Some(raw) = (unsafe { cstr_to_string(json_input) }) else {
        return into_c_json::<Value>(Err("Null json_input".to_string()));
    };
    let inp: CreateNodeInput = match serde_json::from_str(&raw) {
        Ok(v) => v,
        Err(e) => return into_c_json::<Value>(Err(format!("Invalid CreateNodeInput: {}", e))),
    };
    with_svc(handle, |s| s.create_node(inp))
}

#[no_mangle]
pub extern "C" fn ir_patch_node(
    handle: *mut IrHandle,
    node_id: i64,
    json_updates: *const c_char,
) -> *mut c_char {
    let Some(raw) = (unsafe { cstr_to_string(json_updates) }) else {
        return into_c_json::<Value>(Err("Null json_updates".to_string()));
    };
    let inp: PatchNodeInput = match serde_json::from_str(&raw) {
        Ok(v) => v,
        Err(e) => return into_c_json::<Value>(Err(format!("Invalid PatchNodeInput: {}", e))),
    };
    with_svc(handle, |s| s.update_node(node_id, inp))
}

#[no_mangle]
pub extern "C" fn ir_reorder_node(
    handle: *mut IrHandle,
    node_id: i64,
    target_id: i64,
    position: *const c_char,
) -> *mut c_char {
    let pos = unsafe { cstr_to_string(position) }.unwrap_or_else(|| "inside".to_string());
    with_svc(handle, |s| {
        s.reorder_node(node_id, target_id, &pos)?;
        Ok(json!({ "reordered": true }))
    })
}

#[no_mangle]
pub extern "C" fn ir_create_extract(
    handle: *mut IrHandle,
    node_id: i64,
    selected_text: *const c_char,
) -> *mut c_char {
    let Some(txt) = (unsafe { cstr_to_string(selected_text) }) else {
        return into_c_json::<Value>(Err("Empty selected_text".to_string()));
    };
    with_svc(handle, |s| s.create_extract(node_id, &txt))
}

#[no_mangle]
pub extern "C" fn ir_create_cloze(
    handle: *mut IrHandle,
    node_id: i64,
    selected_text: *const c_char,
) -> *mut c_char {
    let Some(txt) = (unsafe { cstr_to_string(selected_text) }) else {
        return into_c_json::<Value>(Err("Empty selected_text".to_string()));
    };
    with_svc(handle, |s| s.create_cloze(node_id, &txt))
}

#[no_mangle]
pub extern "C" fn ir_get_queue(
    handle: *mut IrHandle,
    limit: i32,
    force_recompute: bool,
) -> *mut c_char {
    with_svc(handle, |s| s.get_queue(limit.max(1) as usize, force_recompute))
}

#[no_mangle]
pub extern "C" fn ir_review_item(
    handle: *mut IrHandle,
    node_id: i64,
    grade_raw: i32,
    duration_ms: i64,
) -> *mut c_char {
    with_svc(handle, |s| s.review_item(node_id, grade_raw, duration_ms))
}

#[no_mangle]
pub extern "C" fn ir_topic_action(
    handle: *mut IrHandle,
    node_id: i64,
    action: *const c_char,
    duration_ms: i64,
) -> *mut c_char {
    let act = unsafe { cstr_to_string(action) }.unwrap_or_else(|| "next".to_string());
    with_svc(handle, |s| s.topic_action(node_id, &act, duration_ms))
}

#[no_mangle]
pub extern "C" fn ir_undo_last(handle: *mut IrHandle) -> *mut c_char {
    with_svc(handle, |s| s.undo_last())
}

#[no_mangle]
pub extern "C" fn ir_search_nodes(
    handle: *mut IrHandle,
    query: *const c_char,
    limit: i32,
) -> *mut c_char {
    let q = unsafe { cstr_to_string(query) }.unwrap_or_default();
    with_svc(handle, |s| s.search_nodes(&q, limit.max(1) as usize))
}

#[no_mangle]
pub extern "C" fn ir_import_supermemo(
    handle: *mut IrHandle,
    xml_path: *const c_char,
    history_path_opt: *const c_char,
) -> *mut c_char {
    let Some(xp) = (unsafe { cstr_to_string(xml_path) }) else {
        return into_c_json::<Value>(Err("Missing xml_path".to_string()));
    };
    let hp = unsafe { cstr_to_string(history_path_opt) }.filter(|v| !v.trim().is_empty());
    with_svc(handle, |s| {
        let hp_path = hp.as_deref().map(Path::new);
        let (import_stats, replay_summary) = s.import_supermemo(Path::new(&xp), hp_path)?;
        Ok(json!({
            "import_stats": import_stats,
            "replay_summary": replay_summary
        }))
    })
}

#[no_mangle]
pub extern "C" fn ir_import_markdown(
    handle: *mut IrHandle,
    md_path: *const c_char,
    parent_id: i64, // <= 0 means None
    priority: f64,
) -> *mut c_char {
    let Some(mp) = (unsafe { cstr_to_string(md_path) }) else {
        return into_c_json::<Value>(Err("Missing md_path".to_string()));
    };
    let pid = if parent_id > 0 { Some(parent_id) } else { None };
    with_svc(handle, |s| {
        importers_extra::import_markdown_file(s, Path::new(&mp), pid, priority)
    })
}

#[no_mangle]
pub extern "C" fn ir_import_web_url(
    handle: *mut IrHandle,
    url: *const c_char,
    parent_id: i64, // <= 0 means None
    priority: f64,
) -> *mut c_char {
    let Some(u) = (unsafe { cstr_to_string(url) }) else {
        return into_c_json::<Value>(Err("Missing url".to_string()));
    };
    let pid = if parent_id > 0 { Some(parent_id) } else { None };
    with_svc(handle, |s| importers_extra::import_web_url(s, &u, pid, priority))
}

#[no_mangle]
pub extern "C" fn ir_list_mappings(handle: *mut IrHandle) -> *mut c_char {
    with_svc(handle, |s| s.list_mappings())
}

#[no_mangle]
pub extern "C" fn ir_activate_mapping(
    handle: *mut IrHandle,
    profile_name: *const c_char,
) -> *mut c_char {
    let Some(name) = (unsafe { cstr_to_string(profile_name) }) else {
        return into_c_json::<Value>(Err("Missing profile_name".to_string()));
    };
    with_svc(handle, |s| s.activate_mapping(&name))
}

#[no_mangle]
pub extern "C" fn ir_run_benchmark(handle: *mut IrHandle) -> *mut c_char {
    with_svc(handle, |s| s.run_benchmark())
}

#[no_mangle]
pub extern "C" fn ir_get_settings(handle: *mut IrHandle) -> *mut c_char {
    with_svc(handle, |s| s.db.get_all_settings())
}

#[no_mangle]
pub extern "C" fn ir_update_settings(
    handle: *mut IrHandle,
    json_updates: *const c_char,
) -> *mut c_char {
    let Some(raw) = (unsafe { cstr_to_string(json_updates) }) else {
        return into_c_json::<Value>(Err("Null json_updates".to_string()));
    };
    let updates: HashMap<String, Value> = match serde_json::from_str(&raw) {
        Ok(v) => v,
        Err(e) => return into_c_json::<Value>(Err(format!("Invalid settings JSON: {}", e))),
    };
    with_svc(handle, |s| {
        for (k, v) in &updates {
            s.db.set_setting(k, v)?;
        }
        if updates.contains_key("desired_retention") {
            s.invalidate_p_imm_cache();
        }
        s.db.get_all_settings()
    })
}

#[no_mangle]
pub extern "C" fn ir_flush_state(handle: *mut IrHandle) -> *mut c_char {
    with_svc(handle, |s| {
        s.flush_state_if_dirty()?;
        Ok(json!({ "flushed": true }))
    })
}


#[no_mangle]
pub extern "C" fn ir_get_stats(handle: *mut IrHandle) -> *mut c_char {
    with_svc(handle, |s| s.get_statistics())
}

#[no_mangle]
pub extern "C" fn ir_export_collection(
    handle: *mut IrHandle,
    root_id: i64, // <= 0 means all nodes
    format: *const c_char,
    output_path: *const c_char,
) -> *mut c_char {
    let fmt = unsafe { cstr_to_string(format) }.unwrap_or_else(|| "json".to_string());
    let Some(out) = (unsafe { cstr_to_string(output_path) }) else {
        return into_c_json::<Value>(Err("Missing output_path".to_string()));
    };
    let rid = if root_id > 0 { Some(root_id) } else { None };
    with_svc(handle, |s| s.export_collection(rid, &fmt, &out))
}

#[no_mangle]
pub extern "C" fn ir_prepare_kopia_staging(
    handle: *mut IrHandle,
    include_media: bool,
) -> *mut c_char {
    with_svc(handle, |s| s.prepare_kopia_staging(include_media))
}
