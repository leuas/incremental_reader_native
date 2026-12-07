use blake2::digest::{Update, VariableOutput};
use blake2::Blake2bVar;
use std::collections::HashMap;
use std::f64::consts::{E as E_CONST, TAU as TWO_PI};

pub const NEUTRAL_DURATION_MS: i64 = 7330; // exp(8.9) -> f[8] ~= 0.0
pub const MAX_DURATION_MS: i64 = 60000; // 60s Anki/RWKV standard cap
const PERIODS_DAYS: [f64; 7] = [3.0, 7.0, 30.0, 100.0, 365.0, 3650.0, 36500.0];

pub fn sanitize_duration_ms(
    raw_duration_ms: Option<i64>,
    fallback_median_ms: Option<i64>,
    cap_ms: i64,
) -> (i64, bool) {
    match raw_duration_ms {
        None => (NEUTRAL_DURATION_MS, false),
        Some(v) if v <= 0 => (NEUTRAL_DURATION_MS, false),
        Some(v) if v > cap_ms => {
            let rep = match fallback_median_ms {
                Some(m) if m > 0 && m <= cap_ms => m,
                _ => cap_ms,
            };
            (rep, true)
        }
        Some(v) => (v, false),
    }
}

fn deterministic_id_embedding(entity_id: i64, salt: &str) -> [f32; 10] {
    let mut hasher = Blake2bVar::new(10).expect("blake2b-10 valid");
    let key = format!("{}:{}", salt, entity_id);
    hasher.update(key.as_bytes());
    let mut digest = [0u8; 10];
    hasher.finalize_variable(&mut digest).expect("finalize valid");
    const VALS: [f32; 4] = [-1.5, -0.5, 0.5, 1.5];
    let mut out = [0.0f32; 10];
    for i in 0..10 {
        out[i] = VALS[(digest[i] & 3) as usize];
    }
    out
}

#[derive(Clone, Default)]
struct CardTracker {
    last_review_ts: Option<f64>,
    last_day_offset: Option<i64>,
    day_offset_first: Option<i64>,
    cum_elapsed_days: f64,
    cum_elapsed_seconds: f64,
    has_reviewed: bool,
    last_user_tot_idx: i64,
    last_user_new_idx: i64,
    last_state: i32, // 0=New, 1=Learning, 2=Review, 3=Relearning
}

#[derive(Clone)]
pub struct FeatureUndoSnapshot {
    card_id: i64,
    card_backup: Option<CardTracker>,
    base_day_epoch: Option<i64>,
    user_tot_reviews: i64,
    user_new_cards: i64,
    prev_user_day_offset: Option<i64>,
    day_offset: i64,
    prev_day_new: i64,
    prev_day_tot: i64,
}

#[derive(Default)]
pub struct RwkvFeatureBuilder {
    pub base_day_epoch: Option<i64>,
    pub day_phase_offset: i64,
    cards: HashMap<i64, CardTracker>,
    user_tot_reviews: i64,
    user_new_cards: i64,
    prev_user_day_offset: Option<i64>,
    day_new_counts: HashMap<i64, i64>,
    day_tot_counts: HashMap<i64, i64>,
}

impl RwkvFeatureBuilder {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn reset(&mut self) {
        self.base_day_epoch = None;
        self.cards.clear();
        self.user_tot_reviews = 0;
        self.user_new_cards = 0;
        self.prev_user_day_offset = None;
        self.day_new_counts.clear();
        self.day_tot_counts.clear();
    }

    fn day_offset_from_ts(&mut self, ts_seconds: f64) -> i64 {
        let day_idx = (ts_seconds / 86400.0).floor() as i64;
        let base = *self.base_day_epoch.get_or_insert(day_idx);
        (day_idx - base).max(0)
    }

    fn day_offset_readonly(&self, ts_seconds: f64) -> i64 {
        let day_idx = (ts_seconds / 86400.0).floor() as i64;
        let base = self.base_day_epoch.unwrap_or(day_idx);
        (day_idx - base).max(0)
    }

    #[allow(clippy::too_many_arguments)]
    fn encode_features_0_23(
        f: &mut [f32; 92],
        elapsed_days: f64,
        cum_elapsed_days: f64,
        elapsed_seconds: f64,
        cum_elapsed_seconds: f64,
        duration_ms: f64,
        rating_1_4: i32,
        delta_user_day_offset: i64,
        day_offset: i64,
        delta_new_cards: i64,
        delta_reviews: i64,
        day_new_cards: i64,
        day_total_reviews: i64,
        card_state: i32,
        is_query: bool,
    ) {
        f[0] = if elapsed_days < 0.0 {
            ((0.0 - 1.51) / 1.62) as f32
        } else {
            (((elapsed_days + 1.0 + 1e-5).ln() - 1.51) / 1.62) as f32
        };

        f[1] = if cum_elapsed_days <= 0.0 {
            ((0.0 - 2.14) / 2.25) as f32
        } else {
            (((cum_elapsed_days + 1e-5).ln() - 2.14) / 2.25) as f32
        };

        f[2] = if elapsed_seconds < 0.0 {
            ((0.0 - 9.96) / 5.21) as f32
        } else {
            (((elapsed_seconds + 1.0).ln() - 9.96) / 5.21) as f32
        };
        let ang_es = TWO_PI * (elapsed_seconds / 86400.0);
        f[3] = ang_es.sin() as f32;
        f[4] = ang_es.cos() as f32;

        f[5] = if cum_elapsed_seconds < 0.0 {
            ((0.0 - 10.86) / 5.80) as f32
        } else {
            (((cum_elapsed_seconds + 1.0).ln() - 10.86) / 5.80) as f32
        };
        let ang_ces = TWO_PI * (cum_elapsed_seconds / 86400.0);
        f[6] = ang_ces.sin() as f32;
        f[7] = ang_ces.cos() as f32;

        if !is_query {
            let dur = duration_ms.max(0.0);
            f[8] = (((dur + 10.0).ln() - 8.9) / 1.07) as f32;
            if (1..=4).contains(&rating_1_4) {
                f[(8 + rating_1_4) as usize] = 1.0;
            }
        }

        // f[13..15] always 0 (leak-free)
        let d_gap = delta_user_day_offset.max(0) as f64;
        f[16] = (E_CONST + d_gap).ln().ln() as f32;

        let dow = day_offset.rem_euclid(7) as f64;
        f[17] = ((dow - 3.0) / 3.0) as f32;

        f[18] = (((3.0 + (delta_new_cards.max(0) as f64)).ln() - 2.945) / 2.011) as f32;
        f[19] = (((3.0 + (delta_reviews.max(0) as f64)).ln() - 4.640) / 2.590) as f32;
        f[20] = (((3.0 + (day_new_cards.max(0) as f64)).ln() - 2.550) / 1.410) as f32;
        f[21] = (((2.0 + (day_total_reviews.max(0) as f64)).ln() - 4.590) / 1.300) as f32;

        f[22] = if is_query { 0.0 } else { (card_state - 2) as f32 };
        f[23] = if is_query { 1.0 } else { 0.0 };
    }

    fn fill_tail_features(
        &self,
        f: &mut [f32; 92],
        card_id: i64,
        deck_id: i64,
        note_id: i64,
        preset_id: i64,
        day_offset: i64,
        day_offset_first: i64,
    ) {
        f[24..34].copy_from_slice(&deterministic_id_embedding(card_id, "card"));
        f[34..44].copy_from_slice(&deterministic_id_embedding(deck_id, "deck"));
        f[44..54].copy_from_slice(&deterministic_id_embedding(note_id, "note"));
        f[54..64].copy_from_slice(&deterministic_id_embedding(preset_id, "preset"));

        let do_val = (day_offset + self.day_phase_offset) as f64;
        let dof_val = (day_offset_first + self.day_phase_offset) as f64;
        let mut pos = 64;
        for period in PERIODS_DAYS {
            let a_do = TWO_PI * (do_val / period);
            let a_dof = TWO_PI * (dof_val / period);
            f[pos] = a_do.sin() as f32;
            f[pos + 1] = a_do.cos() as f32;
            f[pos + 2] = a_dof.sin() as f32;
            f[pos + 3] = a_dof.cos() as f32;
            pos += 4;
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn build_query_features(
        &self,
        card_id: i64,
        deck_id: i64,
        note_id: i64,
        preset_id: i64,
        now_ts: f64,
        answer_duration_ms_for_e2s: i64,
    ) -> [f32; 92] {
        let day_offset = self.day_offset_readonly(now_ts);
        let prev_u_do = self.prev_user_day_offset.unwrap_or(day_offset);
        let ddo = (day_offset - prev_u_do).max(0);

        let (ed, cum_ed, es, cum_es, d_new, d_tot, dof) = match self.cards.get(&card_id) {
            Some(tr) if tr.has_reviewed && tr.last_review_ts.is_some() => {
                let raw_es = (now_ts - tr.last_review_ts.unwrap()).max(0.0);
                let es_val = (raw_es - (answer_duration_ms_for_e2s as f64) / 1000.0)
                    .max(0.0)
                    .floor();
                let ed_val = (day_offset - tr.last_day_offset.unwrap_or(day_offset)).max(0) as f64;
                let cum_ed_val = tr.cum_elapsed_days + ed_val;
                let cum_es_val = tr.cum_elapsed_seconds + es_val;
                let dn = (self.user_new_cards - tr.last_user_new_idx).max(0);
                let dt = (self.user_tot_reviews - tr.last_user_tot_idx).max(0);
                let dof_val = tr.day_offset_first.unwrap_or(day_offset);
                (ed_val, cum_ed_val, es_val, cum_es_val, dn, dt, dof_val)
            }
            _ => (-1.0, 0.0, -1.0, -1.0, 0, 0, day_offset),
        };

        let day_new = *self.day_new_counts.get(&day_offset).unwrap_or(&0);
        let day_tot = *self.day_tot_counts.get(&day_offset).unwrap_or(&0) + 1;

        let mut f = [0.0f32; 92];
        Self::encode_features_0_23(
            &mut f,
            ed,
            cum_ed,
            es,
            cum_es,
            0.0,
            0,
            ddo,
            day_offset,
            d_new,
            d_tot,
            day_new,
            day_tot,
            0,
            true,
        );
        self.fill_tail_features(&mut f, card_id, deck_id, note_id, preset_id, day_offset, dof);
        f
    }

    #[allow(clippy::too_many_arguments)]
    pub fn build_and_commit_update_features(
        &mut self,
        card_id: i64,
        deck_id: i64,
        note_id: i64,
        preset_id: i64,
        review_ts: f64,
        rating_1_4: i32,
        duration_ms: i64,
    ) -> ([f32; 92], FeatureUndoSnapshot) {
        let prev_base = self.base_day_epoch;
        let day_offset = self.day_offset_from_ts(review_ts);
        let card_backup = self.cards.get(&card_id).cloned();

        let undo_snap = FeatureUndoSnapshot {
            card_id,
            card_backup: card_backup.clone(),
            base_day_epoch: prev_base,
            user_tot_reviews: self.user_tot_reviews,
            user_new_cards: self.user_new_cards,
            prev_user_day_offset: self.prev_user_day_offset,
            day_offset,
            prev_day_new: *self.day_new_counts.get(&day_offset).unwrap_or(&0),
            prev_day_tot: *self.day_tot_counts.get(&day_offset).unwrap_or(&0),
        };

        let prev_u_do = self.prev_user_day_offset.unwrap_or(day_offset);
        let ddo = (day_offset - prev_u_do).max(0);

        let (is_new, ed, cum_ed, es, cum_es, d_new, d_tot, dof, state) = match &card_backup {
            Some(tr) if tr.has_reviewed && tr.last_review_ts.is_some() => {
                let es_val = (review_ts - tr.last_review_ts.unwrap()).max(0.0);
                let ed_val = (day_offset - tr.last_day_offset.unwrap_or(day_offset)).max(0) as f64;
                let cum_ed_val = tr.cum_elapsed_days + ed_val;
                let cum_es_val = tr.cum_elapsed_seconds + es_val;
                let dn = (self.user_new_cards - tr.last_user_new_idx).max(0);
                let dt = (self.user_tot_reviews - tr.last_user_tot_idx).max(0);
                let dof_val = tr.day_offset_first.unwrap_or(day_offset);
                let st = if ed_val == 0.0 && (tr.last_state == 0 || tr.last_state == 1) {
                    1
                } else if tr.last_state == 3 {
                    3
                } else {
                    2
                };
                (false, ed_val, cum_ed_val, es_val, cum_es_val, dn, dt, dof_val, st)
            }
            _ => (true, -1.0, 0.0, -1.0, -1.0, 0, 0, day_offset, 0),
        };

        *self.day_tot_counts.entry(day_offset).or_insert(0) += 1;
        if is_new {
            *self.day_new_counts.entry(day_offset).or_insert(0) += 1;
        }
        let day_new = *self.day_new_counts.get(&day_offset).unwrap_or(&0);
        let day_tot = *self.day_tot_counts.get(&day_offset).unwrap_or(&0);

        let mut f = [0.0f32; 92];
        Self::encode_features_0_23(
            &mut f,
            ed,
            cum_ed,
            es,
            cum_es,
            duration_ms as f64,
            rating_1_4,
            ddo,
            day_offset,
            d_new,
            d_tot,
            day_new,
            day_tot,
            state,
            false,
        );
        self.fill_tail_features(&mut f, card_id, deck_id, note_id, preset_id, day_offset, dof);

        self.user_tot_reviews += 1;
        if is_new {
            self.user_new_cards += 1;
        }
        self.prev_user_day_offset = Some(day_offset);

        let next_state = if rating_1_4 == 1 && !is_new {
            3
        } else if is_new && rating_1_4 == 1 {
            1
        } else {
            2
        };
        let entry = self.cards.entry(card_id).or_default();
        entry.last_review_ts = Some(review_ts);
        entry.last_day_offset = Some(day_offset);
        if entry.day_offset_first.is_none() {
            entry.day_offset_first = Some(dof);
        }
        entry.cum_elapsed_days = cum_ed;
        entry.cum_elapsed_seconds = cum_es;
        entry.has_reviewed = true;
        entry.last_user_tot_idx = self.user_tot_reviews;
        entry.last_user_new_idx = self.user_new_cards;
        entry.last_state = next_state;

        (f, undo_snap)
    }

    pub fn rollback_update(&mut self, snap: FeatureUndoSnapshot) {
        match snap.card_backup {
            None => {
                self.cards.remove(&snap.card_id);
            }
            Some(prev) => {
                self.cards.insert(snap.card_id, prev);
            }
        }
        self.base_day_epoch = snap.base_day_epoch;
        self.user_tot_reviews = snap.user_tot_reviews;
        self.user_new_cards = snap.user_new_cards;
        self.prev_user_day_offset = snap.prev_user_day_offset;
        if snap.prev_day_new == 0 {
            self.day_new_counts.remove(&snap.day_offset);
        } else {
            self.day_new_counts.insert(snap.day_offset, snap.prev_day_new);
        }
        if snap.prev_day_tot == 0 {
            self.day_tot_counts.remove(&snap.day_offset);
        } else {
            self.day_tot_counts.insert(snap.day_offset, snap.prev_day_tot);
        }
    }
}
