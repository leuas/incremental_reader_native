#ifndef RWKV_BIG_H
#define RWKV_BIG_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

#define RWKV_MAX_STREAMS 8
#define RWKV_MAX_LAYERS_PER_STREAM 8
#define RWKV_MAX_LAYER_STEPS 32
#define RWKV_MAX_ZERO_FEATURES 16

typedef struct {
    int32_t n_layers;
    int32_t n_heads;
    int32_t head_size;
    int32_t channel_mixer_dim;
    int32_t decay_lora;
    int32_t a_lora;
    int32_t v0_mix_amt_lora;
    int32_t gate_lora;
    uint32_t channel_mixer_stripped_mask; /* bitmask of stripped layers */
} RwkvStreamConfig;

typedef struct {
    int32_t d_model;
    int32_t card_features;
    int32_t features_fc_dim;
    int32_t head_fc_dim;

    int32_t n_zero_features;
    int32_t zero_features[RWKV_MAX_ZERO_FEATURES];

    int32_t n_streams;
    RwkvStreamConfig streams[RWKV_MAX_STREAMS];

    int32_t n_layer_steps;
    int32_t layer_step_stream[RWKV_MAX_LAYER_STEPS];
    int32_t layer_step_layer[RWKV_MAX_LAYER_STEPS];

    float layer_norm_eps;
    float group_norm_eps;
    float normalize_eps;
    float softplus_threshold;
    float prob_clamp;
} RwkvArchConfig;

typedef struct {
    float p_imm;
    float p_rating[4];
} RwkvStepOutput;

typedef struct RwkvEngine RwkvEngine;
typedef struct RwkvUndoToken RwkvUndoToken;

/* Lifecycle */
RwkvEngine* rwkv_engine_create(const RwkvArchConfig* cfg, const char* weights_f32_path);
void rwkv_engine_destroy(RwkvEngine* engine);
void rwkv_engine_reset_state(RwkvEngine* engine);

/* Single step:
 * features: float[card_features]
 * entity_ids: int64_t[n_streams] in streams order (card, deck, note, preset, user)
 * skip: 1 = read-only query (acquires rdlock), 0 = commit state update (acquires wrlock)
 */
int rwkv_engine_step(
    RwkvEngine* engine,
    const float* features,
    const int64_t* entity_ids,
    int skip,
    RwkvStepOutput* out
);

/* Batch read-only query (skip=1) under a single shared rdlock (safe for concurrent callers) */
int rwkv_engine_query_batch(
    RwkvEngine* engine,
    int32_t count,
    const float* features_batch,     /* [count * card_features] */
    const int64_t* entity_ids_batch, /* [count * n_streams] */
    RwkvStepOutput* outs             /* [count] */
);

/* Step with undo capture (always commits state, skip=0) */
int rwkv_engine_step_with_undo(
    RwkvEngine* engine,
    const float* features,
    const int64_t* entity_ids,
    RwkvStepOutput* out,
    RwkvUndoToken** out_undo
);

int rwkv_engine_apply_undo(RwkvEngine* engine, RwkvUndoToken* undo);
void rwkv_undo_destroy(RwkvUndoToken* undo);

/* Lossless pruning: remove dead entity IDs from a specific stream without touching other entities or global_step_count */
int64_t rwkv_engine_prune_entities(
    RwkvEngine* engine,
    int32_t stream_idx,
    const int64_t* dead_ids,
    int32_t count
);

/* Inspection */
uint64_t rwkv_engine_global_step_count(RwkvEngine* engine);
int64_t rwkv_engine_stream_entity_count(RwkvEngine* engine, int32_t stream_idx);

/* State persistence (binary f32 snapshot; caller handles atomic tmp+fsync+rename) */
int rwkv_engine_save_state(RwkvEngine* engine, const char* path, const char* model_sha256_hex);
int rwkv_engine_load_state(RwkvEngine* engine, const char* path, const char* expected_model_sha256_hex);

#ifdef __cplusplus
}
#endif

#endif /* RWKV_BIG_H */
