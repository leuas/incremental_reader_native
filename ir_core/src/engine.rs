use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::ffi::{c_char, c_int, CString};
use std::fs::{self, File};
use std::io::Read;
use std::path::Path;
use std::ptr;

pub const RWKV_MAX_STREAMS: usize = 8;
pub const RWKV_MAX_LAYER_STEPS: usize = 32;
pub const RWKV_MAX_ZERO_FEATURES: usize = 16;

#[repr(C)]
#[derive(Copy, Clone, Default)]
struct RwkvStreamConfig {
    n_layers: i32,
    n_heads: i32,
    head_size: i32,
    channel_mixer_dim: i32,
    decay_lora: i32,
    a_lora: i32,
    v0_mix_amt_lora: i32,
    gate_lora: i32,
    channel_mixer_stripped_mask: u32,
}

#[repr(C)]
#[derive(Copy, Clone)]
struct RwkvArchConfig {
    d_model: i32,
    card_features: i32,
    features_fc_dim: i32,
    head_fc_dim: i32,
    n_zero_features: i32,
    zero_features: [i32; RWKV_MAX_ZERO_FEATURES],
    n_streams: i32,
    streams: [RwkvStreamConfig; RWKV_MAX_STREAMS],
    n_layer_steps: i32,
    layer_step_stream: [i32; RWKV_MAX_LAYER_STEPS],
    layer_step_layer: [i32; RWKV_MAX_LAYER_STEPS],
    layer_norm_eps: f32,
    group_norm_eps: f32,
    normalize_eps: f32,
    softplus_threshold: f32,
    prob_clamp: f32,
}

#[repr(C)]
#[derive(Copy, Clone, Default, Debug)]
pub struct RwkvStepOutput {
    pub p_imm: f32,
    pub p_rating: [f32; 4],
}

#[repr(C)]
struct CRwkvEngine {
    _private: [u8; 0],
}

#[repr(C)]
struct CRwkvUndoToken {
    _private: [u8; 0],
}

extern "C" {
    fn rwkv_engine_create(
        cfg: *const RwkvArchConfig,
        weights_f32_path: *const c_char,
    ) -> *mut CRwkvEngine;
    fn rwkv_engine_destroy(engine: *mut CRwkvEngine);
    fn rwkv_engine_reset_state(engine: *mut CRwkvEngine);
    fn rwkv_engine_step(
        engine: *mut CRwkvEngine,
        features: *const f32,
        entity_ids: *const i64,
        skip: c_int,
        out: *mut RwkvStepOutput,
    ) -> c_int;
    fn rwkv_engine_query_batch(
        engine: *mut CRwkvEngine,
        count: i32,
        features_batch: *const f32,
        entity_ids_batch: *const i64,
        outs: *mut RwkvStepOutput,
    ) -> c_int;
    fn rwkv_engine_step_with_undo(
        engine: *mut CRwkvEngine,
        features: *const f32,
        entity_ids: *const i64,
        out: *mut RwkvStepOutput,
        out_undo: *mut *mut CRwkvUndoToken,
    ) -> c_int;
    fn rwkv_engine_apply_undo(engine: *mut CRwkvEngine, undo: *mut CRwkvUndoToken) -> c_int;
    fn rwkv_undo_destroy(undo: *mut CRwkvUndoToken);
    fn rwkv_engine_prune_entities(
        engine: *mut CRwkvEngine,
        stream_idx: i32,
        dead_ids: *const i64,
        count: i32,
    ) -> i64;
    fn rwkv_engine_global_step_count(engine: *mut CRwkvEngine) -> u64;
    fn rwkv_engine_stream_entity_count(engine: *mut CRwkvEngine, stream_idx: i32) -> i64;
    fn rwkv_engine_save_state(
        engine: *mut CRwkvEngine,
        path: *const c_char,
        model_sha256_hex: *const c_char,
    ) -> c_int;
    fn rwkv_engine_load_state(
        engine: *mut CRwkvEngine,
        path: *const c_char,
        expected_model_sha256_hex: *const c_char,
    ) -> c_int;
}

#[derive(Deserialize)]
struct ArchSpec {
    d_model: i32,
    card_features: i32,
    features_fc_dim: i32,
    head_fc_dim: i32,
    #[serde(default)]
    zero_features: Vec<i32>,
    streams: Vec<StreamSpec>,
    layer_steps: Vec<[i32; 2]>,
    constants: ConstantsSpec,
}

#[derive(Deserialize)]
struct StreamSpec {
    n_layers: i32,
    n_heads: i32,
    head_size: i32,
    channel_mixer_dim: i32,
    decay_lora: i32,
    a_lora: i32,
    v0_mix_amt_lora: i32,
    gate_lora: i32,
    #[serde(default)]
    channel_mixer_stripped_layers: Vec<i32>,
}

#[derive(Deserialize)]
struct ConstantsSpec {
    layer_norm_eps: f32,
    group_norm_eps: f32,
    normalize_eps: f32,
    softplus_threshold: f32,
    prob_clamp: f32,
}

pub struct RwkvUndoHandle {
    ptr: *mut CRwkvUndoToken,
}

unsafe impl Send for RwkvUndoHandle {}

impl Drop for RwkvUndoHandle {
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            unsafe { rwkv_undo_destroy(self.ptr) };
            self.ptr = ptr::null_mut();
        }
    }
}

pub struct RwkvEngine {
    ptr: *mut CRwkvEngine,
    pub model_sha256: String,
    pub n_streams: usize,
    pub card_features: usize,
}

unsafe impl Send for RwkvEngine {}
unsafe impl Sync for RwkvEngine {}

impl Drop for RwkvEngine {
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            unsafe { rwkv_engine_destroy(self.ptr) };
            self.ptr = ptr::null_mut();
        }
    }
}

fn sha256_file(path: &Path) -> Result<String, String> {
    let mut f = File::open(path).map_err(|e| format!("Failed to open {}: {}", path.display(), e))?;
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; 1 << 20];
    loop {
        let n = f.read(&mut buf).map_err(|e| format!("Read error: {}", e))?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hex::encode(hasher.finalize()))
}

impl RwkvEngine {
    pub fn load(model_dir: &Path) -> Result<Self, String> {
        let arch_path = model_dir.join("architecture.json");
        let weights_path = model_dir.join("weights.f32.bin");
        if !arch_path.exists() {
            return Err(format!("Missing architecture.json in {}", model_dir.display()));
        }
        if !weights_path.exists() {
            return Err(format!("Missing weights.f32.bin in {}", model_dir.display()));
        }

        let raw = fs::read_to_string(&arch_path)
            .map_err(|e| format!("Failed reading architecture.json: {}", e))?;
        let spec: ArchSpec = serde_json::from_str(&raw)
            .map_err(|e| format!("Failed parsing architecture.json: {}", e))?;

        let mut cfg = RwkvArchConfig {
            d_model: spec.d_model,
            card_features: spec.card_features,
            features_fc_dim: spec.features_fc_dim,
            head_fc_dim: spec.head_fc_dim,
            n_zero_features: spec.zero_features.len() as i32,
            zero_features: [0; RWKV_MAX_ZERO_FEATURES],
            n_streams: spec.streams.len() as i32,
            streams: [RwkvStreamConfig::default(); RWKV_MAX_STREAMS],
            n_layer_steps: spec.layer_steps.len() as i32,
            layer_step_stream: [0; RWKV_MAX_LAYER_STEPS],
            layer_step_layer: [0; RWKV_MAX_LAYER_STEPS],
            layer_norm_eps: spec.constants.layer_norm_eps,
            group_norm_eps: spec.constants.group_norm_eps,
            normalize_eps: spec.constants.normalize_eps,
            softplus_threshold: spec.constants.softplus_threshold,
            prob_clamp: spec.constants.prob_clamp,
        };

        for (i, &zf) in spec.zero_features.iter().take(RWKV_MAX_ZERO_FEATURES).enumerate() {
            cfg.zero_features[i] = zf;
        }
        for (i, s) in spec.streams.iter().take(RWKV_MAX_STREAMS).enumerate() {
            let mut mask = 0u32;
            for &l in &s.channel_mixer_stripped_layers {
                mask |= 1u32 << (l as u32);
            }
            cfg.streams[i] = RwkvStreamConfig {
                n_layers: s.n_layers,
                n_heads: s.n_heads,
                head_size: s.head_size,
                channel_mixer_dim: s.channel_mixer_dim,
                decay_lora: s.decay_lora,
                a_lora: s.a_lora,
                v0_mix_amt_lora: s.v0_mix_amt_lora,
                gate_lora: s.gate_lora,
                channel_mixer_stripped_mask: mask,
            };
        }
        for (i, step) in spec.layer_steps.iter().take(RWKV_MAX_LAYER_STEPS).enumerate() {
            cfg.layer_step_stream[i] = step[0];
            cfg.layer_step_layer[i] = step[1];
        }

        let model_sha256 = sha256_file(&weights_path)?;
        let c_weights = CString::new(weights_path.to_string_lossy().as_bytes())
            .map_err(|_| "Invalid weights path".to_string())?;
        let ptr = unsafe { rwkv_engine_create(&cfg, c_weights.as_ptr()) };
        if ptr.is_null() {
            return Err("rwkv_engine_create failed to load weights.f32.bin".to_string());
        }

        Ok(Self {
            ptr,
            model_sha256,
            n_streams: spec.streams.len(),
            card_features: spec.card_features as usize,
        })
    }

    pub fn reset_state(&self) {
        unsafe { rwkv_engine_reset_state(self.ptr) };
    }

    pub fn step(&self, features: &[f32; 92], entity_ids: &[i64; 5], skip: bool) -> Result<RwkvStepOutput, String> {
        let mut out = RwkvStepOutput::default();
        let rc = unsafe {
            rwkv_engine_step(
                self.ptr,
                features.as_ptr(),
                entity_ids.as_ptr(),
                if skip { 1 } else { 0 },
                &mut out,
            )
        };
        if rc != 0 {
            return Err(format!("rwkv_engine_step failed with rc={}", rc));
        }
        Ok(out)
    }

    pub fn query_batch(&self, features_flat: &[f32], ids_flat: &[i64], count: usize) -> Result<Vec<RwkvStepOutput>, String> {
        if count == 0 {
            return Ok(Vec::new());
        }
        let mut outs = vec![RwkvStepOutput::default(); count];
        let rc = unsafe {
            rwkv_engine_query_batch(
                self.ptr,
                count as i32,
                features_flat.as_ptr(),
                ids_flat.as_ptr(),
                outs.as_mut_ptr(),
            )
        };
        if rc != 0 {
            return Err(format!("rwkv_engine_query_batch failed with rc={}", rc));
        }
        Ok(outs)
    }

    pub fn step_with_undo(
        &self,
        features: &[f32; 92],
        entity_ids: &[i64; 5],
    ) -> Result<(RwkvStepOutput, RwkvUndoHandle), String> {
        let mut out = RwkvStepOutput::default();
        let mut undo_ptr: *mut CRwkvUndoToken = ptr::null_mut();
        let rc = unsafe {
            rwkv_engine_step_with_undo(
                self.ptr,
                features.as_ptr(),
                entity_ids.as_ptr(),
                &mut out,
                &mut undo_ptr,
            )
        };
        if rc != 0 {
            return Err(format!("rwkv_engine_step_with_undo failed with rc={}", rc));
        }
        Ok((out, RwkvUndoHandle { ptr: undo_ptr }))
    }

    pub fn apply_undo(&self, undo: &RwkvUndoHandle) -> Result<(), String> {
        let rc = unsafe { rwkv_engine_apply_undo(self.ptr, undo.ptr) };
        if rc != 0 {
            return Err(format!("rwkv_engine_apply_undo failed with rc={}", rc));
        }
        Ok(())
    }

    pub fn prune_entities(&self, stream_idx: i32, dead_ids: &[i64]) -> i64 {
        if dead_ids.is_empty() {
            return 0;
        }
        unsafe {
            rwkv_engine_prune_entities(self.ptr, stream_idx, dead_ids.as_ptr(), dead_ids.len() as i32)
        }
    }

    pub fn global_step_count(&self) -> u64 {
        unsafe { rwkv_engine_global_step_count(self.ptr) }
    }

    pub fn stream_entity_count(&self, stream_idx: i32) -> i64 {
        unsafe { rwkv_engine_stream_entity_count(self.ptr, stream_idx) }
    }

    pub fn save_state_atomic(&self, target_path: &Path) -> Result<String, String> {
        if let Some(parent) = target_path.parent() {
            fs::create_dir_all(parent).map_err(|e| format!("mkdir failed: {}", e))?;
        }
        let tmp_path = target_path.with_extension("f32.bin.tmp");
        let c_tmp = CString::new(tmp_path.to_string_lossy().as_bytes())
            .map_err(|_| "Invalid tmp path".to_string())?;
        let c_sha = CString::new(self.model_sha256.as_str())
            .map_err(|_| "Invalid sha256".to_string())?;

        let rc = unsafe { rwkv_engine_save_state(self.ptr, c_tmp.as_ptr(), c_sha.as_ptr()) };
        if rc != 0 {
            let _ = fs::remove_file(&tmp_path);
            return Err(format!("rwkv_engine_save_state failed with rc={}", rc));
        }
        if let Ok(f) = File::open(&tmp_path) {
            let _ = f.sync_all();
        }
        let digest = sha256_file(&tmp_path)?;
        fs::rename(&tmp_path, target_path).map_err(|e| format!("Atomic rename failed: {}", e))?;
        Ok(digest)
    }

    #[allow(dead_code)]
    pub fn load_state(&self, path: &Path) -> Result<(), String> {
        let c_path = CString::new(path.to_string_lossy().as_bytes())
            .map_err(|_| "Invalid path".to_string())?;
        let c_sha = CString::new(self.model_sha256.as_str())
            .map_err(|_| "Invalid sha".to_string())?;
        let rc = unsafe { rwkv_engine_load_state(self.ptr, c_path.as_ptr(), c_sha.as_ptr()) };
        if rc != 0 {
            return Err(format!("rwkv_engine_load_state failed with rc={}", rc));
        }
        Ok(())
    }
}
