#define _POSIX_C_SOURCE 200809L

#include "rwkv_big.h"

#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(__APPLE__) && defined(USE_ACCELERATE)
#include <Accelerate/Accelerate.h>
#endif

/* ============================================================================
 * Math primitives (strictly float32, matching small_model_recurrent.py)
 * ========================================================================== */

static inline float fast_sigmoidf(float x) {
    return 1.0f / (1.0f + expf(-x));
}

static inline float softplusf_th(float x, float th) {
    if (x > th) return x;
    return log1pf(expf(x));
}

static inline float lerpf_torch(float start, float end, float w) {
    if (fabsf(w) < 0.5f) {
        return start + w * (end - start);
    } else {
        return end - (end - start) * (1.0f - w);
    }
}

/* y[out_dim] = W[out_dim, in_dim] * x[in_dim] + bias (optional) */
static void linear_f32(
    const float* restrict x,
    const float* restrict w,
    const float* restrict b,
    int32_t in_dim,
    int32_t out_dim,
    float* restrict y
) {
#if defined(__APPLE__) && defined(USE_ACCELERATE)
    cblas_sgemv(
        CblasRowMajor, CblasNoTrans,
        out_dim, in_dim,
        1.0f, w, in_dim,
        x, 1,
        0.0f, y, 1
    );
    if (b) {
        for (int32_t o = 0; o < out_dim; ++o) {
            y[o] += b[o];
        }
    }
#else
    for (int32_t o = 0; o < out_dim; ++o) {
        const float* restrict row = w + (size_t)o * (size_t)in_dim;
        float acc = 0.0f;
        for (int32_t i = 0; i < in_dim; ++i) {
            acc += row[i] * x[i];
        }
        y[o] = b ? (acc + b[o]) : acc;
    }
#endif
}

static void layer_norm_f32(
    const float* restrict x,
    const float* restrict w,
    const float* restrict b,
    int32_t dim,
    float eps,
    float* restrict y
) {
    float sum = 0.0f;
    for (int32_t i = 0; i < dim; ++i) sum += x[i];
    float mean = sum / (float)dim;

    float vsum = 0.0f;
    for (int32_t i = 0; i < dim; ++i) {
        float d = x[i] - mean;
        vsum += d * d;
    }
    float inv_std = 1.0f / sqrtf(vsum / (float)dim + eps);
    for (int32_t i = 0; i < dim; ++i) {
        y[i] = ((x[i] - mean) * inv_std) * w[i] + b[i];
    }
}

static void group_norm_f32(
    const float* restrict x,
    const float* restrict w,
    const float* restrict b,
    int32_t groups,
    int32_t group_size,
    float eps,
    float* restrict y
) {
    for (int32_t g = 0; g < groups; ++g) {
        int32_t off = g * group_size;
        float sum = 0.0f;
        for (int32_t i = 0; i < group_size; ++i) sum += x[off + i];
        float mean = sum / (float)group_size;

        float vsum = 0.0f;
        for (int32_t i = 0; i < group_size; ++i) {
            float d = x[off + i] - mean;
            vsum += d * d;
        }
        float inv_std = 1.0f / sqrtf(vsum / (float)group_size + eps);
        for (int32_t i = 0; i < group_size; ++i) {
            y[off + i] = ((x[off + i] - mean) * inv_std) * w[off + i] + b[off + i];
        }
    }
}

static void l2_normalize_heads_f32(
    const float* restrict x,
    int32_t n_heads,
    int32_t head_size,
    float eps,
    float* restrict y
) {
    for (int32_t h = 0; h < n_heads; ++h) {
        int32_t off = h * head_size;
        float s = 0.0f;
        for (int32_t k = 0; k < head_size; ++k) {
            s += x[off + k] * x[off + k];
        }
        float norm = sqrtf(s);
        float denom = (norm > eps) ? norm : eps;
        float inv = 1.0f / denom;
        for (int32_t k = 0; k < head_size; ++k) {
            y[off + k] = x[off + k] * inv;
        }
    }
}

/* ============================================================================
 * Weight structures
 * ========================================================================== */

typedef struct {
    char* name;
    float* data;
    size_t count;
} RawTensor;

typedef struct {
    RawTensor* items;
    size_t count;
} TensorStore;

static void tensor_store_free(TensorStore* ts) {
    if (!ts) return;
    for (size_t i = 0; i < ts->count; ++i) {
        free(ts->items[i].name);
        free(ts->items[i].data);
    }
    free(ts->items);
    ts->items = NULL;
    ts->count = 0;
}

static int read_exact(FILE* fp, void* dst, size_t n) {
    return fread(dst, 1, n, fp) == n ? 0 : -1;
}

static int tensor_store_load_f32(const char* path, TensorStore* out) {
    memset(out, 0, sizeof(*out));
    FILE* fp = fopen(path, "rb");
    if (!fp) return -1;

    char magic[13];
    if (read_exact(fp, magic, 13) != 0 || memcmp(magic, "ARWKVWEIGHTS1", 13) != 0) {
        fclose(fp);
        return -2;
    }

    uint32_t count = 0;
    if (read_exact(fp, &count, 4) != 0) {
        fclose(fp);
        return -3;
    }

    out->items = (RawTensor*)calloc(count, sizeof(RawTensor));
    if (!out->items) {
        fclose(fp);
        return -4;
    }
    out->count = count;

    for (uint32_t i = 0; i < count; ++i) {
        uint16_t name_len = 0;
        if (read_exact(fp, &name_len, 2) != 0) goto fail;

        out->items[i].name = (char*)malloc((size_t)name_len + 1);
        if (!out->items[i].name) goto fail;
        if (read_exact(fp, out->items[i].name, name_len) != 0) goto fail;
        out->items[i].name[name_len] = '\0';

        uint8_t rank = 0;
        if (read_exact(fp, &rank, 1) != 0) goto fail;
        size_t nelem = 1;
        for (uint8_t r = 0; r < rank; ++r) {
            uint32_t dim = 0;
            if (read_exact(fp, &dim, 4) != 0) goto fail;
            nelem *= (size_t)dim;
        }
        out->items[i].count = nelem;
        out->items[i].data = (float*)malloc(nelem * sizeof(float));
        if (!out->items[i].data) goto fail;
        if (read_exact(fp, out->items[i].data, nelem * sizeof(float)) != 0) goto fail;
    }

    fclose(fp);
    return 0;

fail:
    fclose(fp);
    tensor_store_free(out);
    return -5;
}

static const float* find_tensor(const TensorStore* ts, const char* name, int required) {
    for (size_t i = 0; i < ts->count; ++i) {
        if (strcmp(ts->items[i].name, name) == 0) {
            return ts->items[i].data;
        }
    }
    if (required) {
        fprintf(stderr, "[rwkv_big] missing required tensor: %s\n", name);
    }
    return NULL;
}

typedef struct {
    /* Time mixer */
    const float* tm_rkvdag_lerp;  /* [8, C] */
    const float* tm_bonus;        /* [C] */
    const float* tm_ln_w;
    const float* tm_ln_b;
    const float* tm_W_r;
    const float* tm_W_k;
    const float* tm_W_v;
    const float* tm_W_o;
    const float* tm_k_scale_w;
    const float* tm_k_scale_b;
    const float* tm_v_scale_w;
    const float* tm_v_scale_b;
    const float* tm_v_lora_A;
    const float* tm_v_lora_B;
    const float* tm_v_lora_b;
    const float* tm_a_lora_A;
    const float* tm_a_lora_B;
    const float* tm_a_lora_b;
    const float* tm_d_lora_A;
    const float* tm_d_lora_B;
    const float* tm_d_lora_b;
    const float* tm_g_lora_A;
    const float* tm_g_lora_B;
    const float* tm_gn_w;
    const float* tm_gn_b;

    /* Channel mixer */
    int has_channel_mixer;
    const float* cm_lerp_k;
    const float* cm_ln_w;
    const float* cm_ln_b;
    const float* cm_W_k;
    const float* cm_W_v;
} BlockWeights;

typedef struct {
    const float* f2c_0_w;
    const float* f2c_0_b;
    const float* f2c_2_w;
    const float* f2c_2_b;
    const float* f2c_3_w;
    const float* f2c_3_b;

    BlockWeights blocks[RWKV_MAX_STREAMS][RWKV_MAX_LAYERS_PER_STREAM];

    const float* prehead_ln_w;
    const float* prehead_ln_b;
    const float* head_p_0_w;
    const float* head_p_0_b;
    const float* p_linear_w;
    const float* p_linear_b;
} ModelWeights;

/* ============================================================================
 * Per-entity state hash table (open addressing with tombstones, int64_t keys)
 * Each entity in stream s holds `n_layers` layers of:
 *   S[H * K * K] + shift[C] + cshift[C]  (all float32)
 * ========================================================================== */

static size_t layer_state_floats(const RwkvArchConfig* cfg, int32_t s_idx) {
    const RwkvStreamConfig* sc = &cfg->streams[s_idx];
    size_t S_floats = (size_t)sc->n_heads * (size_t)sc->head_size * (size_t)sc->head_size;
    size_t C = (size_t)cfg->d_model;
    return S_floats + 2 * C;
}

static size_t entity_state_floats(const RwkvArchConfig* cfg, int32_t s_idx) {
    return (size_t)cfg->streams[s_idx].n_layers * layer_state_floats(cfg, s_idx);
}

typedef struct {
    int64_t key;
    uint8_t state; /* 0 = empty, 1 = occupied, 2 = tombstone */
    float* data;   /* entity_state_floats(cfg, s_idx) floats */
} EntitySlot;

typedef struct {
    EntitySlot* slots;
    size_t capacity;
    size_t count;
    size_t tombstones;
} EntityTable;

static inline uint64_t hash_i64(int64_t k) {
    uint64_t x = (uint64_t)k;
    x ^= x >> 33;
    x *= 0xff51afd7ed558ccdULL;
    x ^= x >> 33;
    x *= 0xc4ceb9fe1a85ec53ULL;
    x ^= x >> 33;
    return x;
}

static int entity_table_init(EntityTable* t, size_t initial_cap) {
    size_t cap = 64;
    while (cap < initial_cap) cap <<= 1;
    t->slots = (EntitySlot*)calloc(cap, sizeof(EntitySlot));
    if (!t->slots) return -1;
    t->capacity = cap;
    t->count = 0;
    t->tombstones = 0;
    return 0;
}

static void entity_table_clear(EntityTable* t) {
    if (!t->slots) return;
    for (size_t i = 0; i < t->capacity; ++i) {
        if (t->slots[i].state == 1) {
            free(t->slots[i].data);
        }
        t->slots[i].state = 0;
        t->slots[i].data = NULL;
    }
    t->count = 0;
    t->tombstones = 0;
}

static void entity_table_destroy(EntityTable* t) {
    entity_table_clear(t);
    free(t->slots);
    t->slots = NULL;
    t->capacity = 0;
}

static int entity_table_rehash(EntityTable* t, size_t new_cap) {
    EntitySlot* old_slots = t->slots;
    size_t old_cap = t->capacity;

    EntitySlot* new_slots = (EntitySlot*)calloc(new_cap, sizeof(EntitySlot));
    if (!new_slots) return -1;

    size_t mask = new_cap - 1;
    for (size_t i = 0; i < old_cap; ++i) {
        if (old_slots[i].state == 1) {
            size_t idx = (size_t)(hash_i64(old_slots[i].key) & mask);
            while (new_slots[idx].state == 1) {
                idx = (idx + 1) & mask;
            }
            new_slots[idx] = old_slots[i];
        }
    }
    free(old_slots);
    t->slots = new_slots;
    t->capacity = new_cap;
    t->tombstones = 0;
    return 0;
}

static float* entity_table_get(const EntityTable* t, int64_t key) {
    if (!t->slots || t->capacity == 0) return NULL;
    size_t mask = t->capacity - 1;
    size_t idx = (size_t)(hash_i64(key) & mask);
    for (;;) {
        uint8_t st = t->slots[idx].state;
        if (st == 0) return NULL;
        if (st == 1 && t->slots[idx].key == key) return t->slots[idx].data;
        idx = (idx + 1) & mask;
    }
}

static float* entity_table_get_or_create(EntityTable* t, int64_t key, size_t n_floats) {
    if ((t->count + t->tombstones + 1) * 10 >= t->capacity * 7) {
        size_t new_cap = (t->count * 2 >= t->capacity) ? (t->capacity * 2) : t->capacity;
        if (new_cap < 64) new_cap = 64;
        if (entity_table_rehash(t, new_cap) != 0) return NULL;
    }
    size_t mask = t->capacity - 1;
    size_t idx = (size_t)(hash_i64(key) & mask);
    size_t first_tomb = (size_t)-1;
    for (;;) {
        uint8_t st = t->slots[idx].state;
        if (st == 0) {
            size_t target = (first_tomb != (size_t)-1) ? first_tomb : idx;
            if (first_tomb != (size_t)-1) t->tombstones--;
            float* data = (float*)calloc(n_floats, sizeof(float));
            if (!data) return NULL;
            t->slots[target].key = key;
            t->slots[target].state = 1;
            t->slots[target].data = data;
            t->count++;
            return data;
        }
        if (st == 1 && t->slots[idx].key == key) {
            return t->slots[idx].data;
        }
        if (st == 2 && first_tomb == (size_t)-1) {
            first_tomb = idx;
        }
        idx = (idx + 1) & mask;
    }
}

static int entity_table_remove(EntityTable* t, int64_t key) {
    if (!t->slots || t->capacity == 0) return 0;
    size_t mask = t->capacity - 1;
    size_t idx = (size_t)(hash_i64(key) & mask);
    for (;;) {
        uint8_t st = t->slots[idx].state;
        if (st == 0) return 0;
        if (st == 1 && t->slots[idx].key == key) {
            free(t->slots[idx].data);
            t->slots[idx].data = NULL;
            t->slots[idx].state = 2;
            t->count--;
            t->tombstones++;
            return 1;
        }
        idx = (idx + 1) & mask;
    }
}

/* ============================================================================
 * Engine & Undo Structures
 * ========================================================================== */

struct RwkvEngine {
    RwkvArchConfig cfg;
    TensorStore store;
    ModelWeights w;

    pthread_rwlock_t state_lock;
    EntityTable tables[RWKV_MAX_STREAMS];
    uint64_t global_step_count;
};

struct RwkvUndoToken {
    int32_t n_streams;
    uint64_t prev_global_step_count;
    int64_t entity_ids[RWKV_MAX_STREAMS];
    uint8_t existed[RWKV_MAX_STREAMS];
    float* prev_states[RWKV_MAX_STREAMS];
    size_t state_floats[RWKV_MAX_STREAMS];
};

/* ============================================================================
 * Engine creation & destruction
 * ========================================================================== */

static int bind_weights(const RwkvArchConfig* cfg, const TensorStore* ts, ModelWeights* w) {
    memset(w, 0, sizeof(*w));
    w->f2c_0_w = find_tensor(ts, "features2card.0.weight", 1);
    w->f2c_0_b = find_tensor(ts, "features2card.0.bias", 1);
    w->f2c_2_w = find_tensor(ts, "features2card.2.weight", 1);
    w->f2c_2_b = find_tensor(ts, "features2card.2.bias", 1);
    w->f2c_3_w = find_tensor(ts, "features2card.3.weight", 1);
    w->f2c_3_b = find_tensor(ts, "features2card.3.bias", 1);

    w->prehead_ln_w = find_tensor(ts, "prehead_norm.weight", 1);
    w->prehead_ln_b = find_tensor(ts, "prehead_norm.bias", 1);
    w->head_p_0_w   = find_tensor(ts, "head_p.0.weight", 1);
    w->head_p_0_b   = find_tensor(ts, "head_p.0.bias", 1);
    w->p_linear_w   = find_tensor(ts, "p_linear.weight", 1);
    w->p_linear_b   = find_tensor(ts, "p_linear.bias", 1);

    if (!w->f2c_0_w || !w->f2c_0_b || !w->f2c_2_w || !w->f2c_2_b ||
        !w->f2c_3_w || !w->f2c_3_b || !w->prehead_ln_w || !w->prehead_ln_b ||
        !w->head_p_0_w || !w->head_p_0_b || !w->p_linear_w || !w->p_linear_b) {
        return -1;
    }

    char name[160];
    for (int32_t s = 0; s < cfg->n_streams; ++s) {
        const RwkvStreamConfig* sc = &cfg->streams[s];
        for (int32_t l = 0; l < sc->n_layers; ++l) {
            BlockWeights* bw = &w->blocks[s][l];
            #define LOAD_TM(field, suffix, req) do { \
                snprintf(name, sizeof(name), "rwkv_modules.%d.blocks.%d.time_mixer.%s", s, l, suffix); \
                bw->field = find_tensor(ts, name, req); \
                if ((req) && !bw->field) return -2; \
            } while (0)

            LOAD_TM(tm_rkvdag_lerp, "rkvdag_lerp", 1);
            LOAD_TM(tm_bonus, "bonus", 1);
            LOAD_TM(tm_ln_w, "layer_norm.weight", 1);
            LOAD_TM(tm_ln_b, "layer_norm.bias", 1);
            LOAD_TM(tm_W_r, "W_r.weight", 1);
            LOAD_TM(tm_W_k, "W_k.weight", 1);
            LOAD_TM(tm_W_v, "W_v.weight", 1);
            LOAD_TM(tm_W_o, "W_o.weight", 1);
            LOAD_TM(tm_k_scale_w, "k_scale_linear.weight", 1);
            LOAD_TM(tm_k_scale_b, "k_scale_linear.bias", 1);
            LOAD_TM(tm_v_scale_w, "v_scale_linear.weight", 1);
            LOAD_TM(tm_v_scale_b, "v_scale_linear.bias", 1);
            LOAD_TM(tm_v_lora_A, "v_lora_simple.A.weight", (l > 0));
            LOAD_TM(tm_v_lora_B, "v_lora_simple.B_and_lamb.weight", (l > 0));
            LOAD_TM(tm_v_lora_b, "v_lora_simple.B_and_lamb.bias", (l > 0));
            LOAD_TM(tm_a_lora_A, "a_lora_simple.A.weight", 1);
            LOAD_TM(tm_a_lora_B, "a_lora_simple.B_and_lamb.weight", 1);
            LOAD_TM(tm_a_lora_b, "a_lora_simple.B_and_lamb.bias", 1);
            LOAD_TM(tm_d_lora_A, "d_lora_mlp.A.weight", 1);
            LOAD_TM(tm_d_lora_B, "d_lora_mlp.B_and_lamb.weight", 1);
            LOAD_TM(tm_d_lora_b, "d_lora_mlp.B_and_lamb.bias", 1);
            LOAD_TM(tm_g_lora_A, "lora_A_g.weight", 1);
            LOAD_TM(tm_g_lora_B, "lora_B_g.weight", 1);
            LOAD_TM(tm_gn_w, "out_group_norm.weight", 1);
            LOAD_TM(tm_gn_b, "out_group_norm.bias", 1);
            #undef LOAD_TM

            bw->has_channel_mixer = ((sc->channel_mixer_stripped_mask & (1u << l)) == 0);
            if (bw->has_channel_mixer) {
                #define LOAD_CM(field, suffix) do { \
                    snprintf(name, sizeof(name), "rwkv_modules.%d.blocks.%d.channel_mixer.%s", s, l, suffix); \
                    bw->field = find_tensor(ts, name, 1); \
                    if (!bw->field) return -3; \
                } while (0)
                LOAD_CM(cm_lerp_k, "lerp_k");
                LOAD_CM(cm_ln_w, "layer_norm.weight");
                LOAD_CM(cm_ln_b, "layer_norm.bias");
                LOAD_CM(cm_W_k, "W_k.weight");
                LOAD_CM(cm_W_v, "W_v.weight");
                #undef LOAD_CM
            }
        }
    }
    return 0;
}

RwkvEngine* rwkv_engine_create(const RwkvArchConfig* cfg, const char* weights_f32_path) {
    if (!cfg || !weights_f32_path) return NULL;
    if (cfg->n_streams <= 0 || cfg->n_streams > RWKV_MAX_STREAMS) return NULL;
    if (cfg->d_model <= 0 || cfg->d_model > 512) return NULL;

    RwkvEngine* e = (RwkvEngine*)calloc(1, sizeof(RwkvEngine));
    if (!e) return NULL;
    e->cfg = *cfg;

    if (tensor_store_load_f32(weights_f32_path, &e->store) != 0) {
        free(e);
        return NULL;
    }
    if (bind_weights(&e->cfg, &e->store, &e->w) != 0) {
        tensor_store_free(&e->store);
        free(e);
        return NULL;
    }
    if (pthread_rwlock_init(&e->state_lock, NULL) != 0) {
        tensor_store_free(&e->store);
        free(e);
        return NULL;
    }
    for (int32_t s = 0; s < e->cfg.n_streams; ++s) {
        if (entity_table_init(&e->tables[s], 256) != 0) {
            for (int32_t j = 0; j < s; ++j) entity_table_destroy(&e->tables[j]);
            pthread_rwlock_destroy(&e->state_lock);
            tensor_store_free(&e->store);
            free(e);
            return NULL;
        }
    }
    e->global_step_count = 0;
    return e;
}

void rwkv_engine_destroy(RwkvEngine* engine) {
    if (!engine) return;
    for (int32_t s = 0; s < engine->cfg.n_streams; ++s) {
        entity_table_destroy(&engine->tables[s]);
    }
    pthread_rwlock_destroy(&engine->state_lock);
    tensor_store_free(&engine->store);
    free(engine);
}

void rwkv_engine_reset_state(RwkvEngine* engine) {
    if (!engine) return;
    pthread_rwlock_wrlock(&engine->state_lock);
    for (int32_t s = 0; s < engine->cfg.n_streams; ++s) {
        entity_table_clear(&engine->tables[s]);
    }
    engine->global_step_count = 0;
    pthread_rwlock_unlock(&engine->state_lock);
}

/* ============================================================================
 * Core Forward Pass (lock-free internal helper; caller holds rdlock or wrlock)
 * ========================================================================== */

static void run_time_mixer(
    const RwkvArchConfig* cfg,
    const RwkvStreamConfig* sc,
    const BlockWeights* bw,
    int32_t layer,
    float* restrict x,           /* [C] in/out */
    float* restrict v0,          /* [C] in/out */
    const float* restrict old_S, /* [H*K*K] or NULL */
    const float* restrict old_shift, /* [C] or NULL */
    float* restrict out_S,       /* [H*K*K] */
    float* restrict out_shift    /* [C] */
) {
    const int32_t C = cfg->d_model;
    const int32_t H = sc->n_heads;
    const int32_t K = sc->head_size;

    float xl[512];
    layer_norm_f32(x, bw->tm_ln_w, bw->tm_ln_b, C, cfg->layer_norm_eps, xl);
    const float* xs = old_shift ? old_shift : xl;

    float xr[512], xk[512], xv[512], xd[512], xa[512], xg[512], xks[512], xvs[512];
    const float* lerp = bw->tm_rkvdag_lerp;
    for (int32_t i = 0; i < C; ++i) {
        xr[i]  = lerpf_torch(xl[i], xs[i], lerp[0 * C + i]);
        xk[i]  = lerpf_torch(xl[i], xs[i], lerp[1 * C + i]);
        xv[i]  = lerpf_torch(xl[i], xs[i], lerp[2 * C + i]);
        xd[i]  = lerpf_torch(xl[i], xs[i], lerp[3 * C + i]);
        xa[i]  = lerpf_torch(xl[i], xs[i], lerp[4 * C + i]);
        xg[i]  = lerpf_torch(xl[i], xs[i], lerp[5 * C + i]);
        xks[i] = lerpf_torch(xl[i], xs[i], lerp[6 * C + i]);
        xvs[i] = lerpf_torch(xl[i], xs[i], lerp[7 * C + i]);
    }

    float r[512], k[512], v[512];
    linear_f32(xr, bw->tm_W_r, NULL, C, C, r);
    linear_f32(xk, bw->tm_W_k, NULL, C, C, k);
    linear_f32(xv, bw->tm_W_v, NULL, C, C, v);

    float k_scale[16], v_scale[16];
    linear_f32(xks, bw->tm_k_scale_w, bw->tm_k_scale_b, C, H, k_scale);
    linear_f32(xvs, bw->tm_v_scale_w, bw->tm_v_scale_b, C, H, v_scale);
    for (int32_t h = 0; h < H; ++h) {
        k_scale[h] = fast_sigmoidf(k_scale[h]);
        v_scale[h] = fast_sigmoidf(v_scale[h]);
    }

    if (layer == 0) {
        memcpy(v0, v, (size_t)C * sizeof(float));
    } else {
        float tmp[64], v_lerp[512];
        linear_f32(xv, bw->tm_v_lora_A, NULL, C, sc->v0_mix_amt_lora, tmp);
        linear_f32(tmp, bw->tm_v_lora_B, bw->tm_v_lora_b, sc->v0_mix_amt_lora, C, v_lerp);
        for (int32_t i = 0; i < C; ++i) {
            float vl = fast_sigmoidf(v_lerp[i]);
            v[i] = lerpf_torch(v[i], v0[i], vl);
        }
    }

    float tmp_lora[64];
    float a[512], g[512], dd[512], w_decay[512];

    linear_f32(xa, bw->tm_a_lora_A, NULL, C, sc->a_lora, tmp_lora);
    linear_f32(tmp_lora, bw->tm_a_lora_B, bw->tm_a_lora_b, sc->a_lora, C, a);
    for (int32_t i = 0; i < C; ++i) a[i] = fast_sigmoidf(a[i]);

    linear_f32(xg, bw->tm_g_lora_A, NULL, C, sc->gate_lora, tmp_lora);
    for (int32_t i = 0; i < sc->gate_lora; ++i) tmp_lora[i] = fast_sigmoidf(tmp_lora[i]);
    linear_f32(tmp_lora, bw->tm_g_lora_B, NULL, sc->gate_lora, C, g);

    linear_f32(xd, bw->tm_d_lora_A, NULL, C, sc->decay_lora, tmp_lora);
    for (int32_t i = 0; i < sc->decay_lora; ++i) tmp_lora[i] = tanhf(tmp_lora[i]);
    linear_f32(tmp_lora, bw->tm_d_lora_B, bw->tm_d_lora_b, sc->decay_lora, C, dd);
    for (int32_t i = 0; i < C; ++i) {
        float dval = -0.5f - softplusf_th(-dd[i], cfg->softplus_threshold);
        w_decay[i] = expf(-expf(dval));
    }

    float kk[512], vv[512];
    l2_normalize_heads_f32(k, H, K, cfg->normalize_eps, kk);
    l2_normalize_heads_f32(v, H, K, cfg->normalize_eps, vv);
    for (int32_t h = 0; h < H; ++h) {
        float ks = k_scale[h];
        float vs = v_scale[h];
        int32_t off = h * K;
        for (int32_t j = 0; j < K; ++j) {
            kk[off + j] *= ks;
            vv[off + j] *= vs;
        }
    }

    float out_raw[512];
    float bonus_vec[512];

    for (int32_t h = 0; h < H; ++h) {
        const int32_t off = h * K;
        const float* restrict rr_h = r + off;
        const float* restrict kk_h = kk + off;
        const float* restrict vv_h = vv + off;
        const float* restrict aa_h = a + off;
        const float* restrict w_h  = w_decay + off;
        const float* restrict bn_h = bw->tm_bonus + off;

        float kb_h[64];
        float bdot = 0.0f;
        for (int32_t j = 0; j < K; ++j) {
            kb_h[j] = kk_h[j] * aa_h[j];
            bdot += rr_h[j] * bn_h[j] * kb_h[j];
        }
        for (int32_t i = 0; i < K; ++i) {
            bonus_vec[off + i] = bdot * vv_h[i];
        }

        const float* restrict S_in_h = old_S ? (old_S + (size_t)h * (size_t)K * (size_t)K) : NULL;
        float* restrict S_out_h = out_S + (size_t)h * (size_t)K * (size_t)K;

        for (int32_t i = 0; i < K; ++i) {
            const float* restrict S_row = S_in_h ? (S_in_h + (size_t)i * (size_t)K) : NULL;
            float* restrict S_new_row = S_out_h + (size_t)i * (size_t)K;

            float s_kk_i = 0.0f;
            if (S_row) {
                for (int32_t j = 0; j < K; ++j) {
                    s_kk_i += S_row[j] * kk_h[j];
                }
            }
            float vv_i = vv_h[i];
            float out_i = 0.0f;
            for (int32_t j = 0; j < K; ++j) {
                float s_val = S_row ? S_row[j] : 0.0f;
                float sn = s_val * w_h[j] - s_kk_i * kb_h[j] + vv_i * kb_h[j];
                S_new_row[j] = sn;
                out_i += sn * rr_h[j];
            }
            out_raw[off + i] = out_i;
        }
    }

    float out_gn[512], gated[512], out_proj[512];
    group_norm_f32(out_raw, bw->tm_gn_w, bw->tm_gn_b, H, K, cfg->group_norm_eps, out_gn);
    for (int32_t i = 0; i < C; ++i) {
        gated[i] = g[i] * (out_gn[i] + bonus_vec[i]);
    }
    linear_f32(gated, bw->tm_W_o, NULL, C, C, out_proj);
    for (int32_t i = 0; i < C; ++i) {
        x[i] += out_proj[i];
    }
    memcpy(out_shift, xl, (size_t)C * sizeof(float));
}

static void run_channel_mixer(
    const RwkvArchConfig* cfg,
    const RwkvStreamConfig* sc,
    const BlockWeights* bw,
    float* restrict x,
    const float* restrict old_cshift,
    float* restrict out_cshift
) {
    const int32_t C = cfg->d_model;
    const int32_t CM = sc->channel_mixer_dim;

    float xl[512];
    layer_norm_f32(x, bw->cm_ln_w, bw->cm_ln_b, C, cfg->layer_norm_eps, xl);
    const float* xs = old_cshift ? old_cshift : xl;

    float xk[512];
    for (int32_t i = 0; i < C; ++i) {
        xk[i] = lerpf_torch(xl[i], xs[i], bw->cm_lerp_k[i]);
    }

    float k[1024];
    linear_f32(xk, bw->cm_W_k, NULL, C, CM, k);
    for (int32_t i = 0; i < CM; ++i) {
        float v = (k[i] > 0.0f) ? k[i] : 0.0f;
        k[i] = v * v;
    }

    float out[512];
    linear_f32(k, bw->cm_W_v, NULL, CM, C, out);
    for (int32_t i = 0; i < C; ++i) {
        x[i] += out[i];
    }
    memcpy(out_cshift, xl, (size_t)C * sizeof(float));
}

static int engine_step_locked(
    RwkvEngine* e,
    const float* features,
    const int64_t* entity_ids,
    int skip,
    RwkvStepOutput* out
) {
    const RwkvArchConfig* cfg = &e->cfg;
    const int32_t C = cfg->d_model;
    const int32_t F = cfg->card_features;
    const int32_t FFC = cfg->features_fc_dim;
    const int32_t HFC = cfg->head_fc_dim;

    float f[256];
    memcpy(f, features, (size_t)F * sizeof(float));
    for (int32_t i = 0; i < cfg->n_zero_features; ++i) {
        int32_t idx = cfg->zero_features[i];
        if (idx >= 0 && idx < F) f[idx] = 0.0f;
    }

    /* features2card */
    float h0[1024], h1[1024], x[512];
    linear_f32(f, e->w.f2c_0_w, e->w.f2c_0_b, F, FFC, h0);
    for (int32_t i = 0; i < FFC; ++i) h0[i] = h0[i] * fast_sigmoidf(h0[i]);
    layer_norm_f32(h0, e->w.f2c_2_w, e->w.f2c_2_b, FFC, cfg->layer_norm_eps, h1);
    linear_f32(h1, e->w.f2c_3_w, e->w.f2c_3_b, FFC, C, x);
    for (int32_t i = 0; i < C; ++i) x[i] = x[i] * fast_sigmoidf(x[i]);

    /* Resolve existing entity states (or allocate if !skip) */
    float* entity_ptrs[RWKV_MAX_STREAMS];
    int existed[RWKV_MAX_STREAMS];
    for (int32_t s = 0; s < cfg->n_streams; ++s) {
        float* ptr = entity_table_get(&e->tables[s], entity_ids[s]);
        existed[s] = (ptr != NULL);
        if (!ptr && !skip) {
            ptr = entity_table_get_or_create(&e->tables[s], entity_ids[s], entity_state_floats(cfg, s));
            if (!ptr) return -1;
        }
        entity_ptrs[s] = ptr;
    }

    /* Temporary buffers for read-only skip=1 (or layer computation) */
    float v0[RWKV_MAX_STREAMS][512];
    float tmp_S[4096]; /* up to H*K*K <= 4096 */
    float tmp_shift[512];
    float tmp_cshift[512];

    for (int32_t step = 0; step < cfg->n_layer_steps; ++step) {
        int32_t s = cfg->layer_step_stream[step];
        int32_t l = cfg->layer_step_layer[step];
        const RwkvStreamConfig* sc = &cfg->streams[s];
        const BlockWeights* bw = &e->w.blocks[s][l];

        size_t S_floats = (size_t)sc->n_heads * (size_t)sc->head_size * (size_t)sc->head_size;
        size_t l_stride = S_floats + 2 * (size_t)C;

        const float* old_S = NULL;
        const float* old_shift = NULL;
        const float* old_cshift = NULL;

        if (existed[s] && entity_ptrs[s]) {
            const float* base = entity_ptrs[s] + (size_t)l * l_stride;
            old_S = base;
            old_shift = base + S_floats;
            old_cshift = base + S_floats + C;
        }

        float* dst_S = (!skip && entity_ptrs[s]) ? (entity_ptrs[s] + (size_t)l * l_stride) : tmp_S;
        float* dst_shift = (!skip && entity_ptrs[s]) ? (entity_ptrs[s] + (size_t)l * l_stride + S_floats) : tmp_shift;
        float* dst_cshift = (!skip && entity_ptrs[s]) ? (entity_ptrs[s] + (size_t)l * l_stride + S_floats + C) : tmp_cshift;

        run_time_mixer(cfg, sc, bw, l, x, v0[s], old_S, old_shift, dst_S, dst_shift);
        if (bw->has_channel_mixer) {
            run_channel_mixer(cfg, sc, bw, x, old_cshift, dst_cshift);
        }
    }

    if (!skip) {
        e->global_step_count += 1;
    }

    /* prehead_norm + instant rating head */
    float xn[512], hp[1024], logits[4];
    layer_norm_f32(x, e->w.prehead_ln_w, e->w.prehead_ln_b, C, cfg->layer_norm_eps, xn);
    linear_f32(xn, e->w.head_p_0_w, e->w.head_p_0_b, C, HFC, hp);
    for (int32_t i = 0; i < HFC; ++i) {
        if (hp[i] < 0.0f) hp[i] = 0.0f;
    }
    linear_f32(hp, e->w.p_linear_w, e->w.p_linear_b, HFC, 4, logits);

    float m = logits[0];
    for (int i = 1; i < 4; ++i) if (logits[i] > m) m = logits[i];
    float ex[4], ssum = 0.0f;
    for (int i = 0; i < 4; ++i) {
        ex[i] = expf(logits[i] - m);
        ssum += ex[i];
    }
    for (int i = 0; i < 4; ++i) {
        out->p_rating[i] = ex[i] / ssum;
    }
    float p_imm = 1.0f - out->p_rating[0];
    float eps = cfg->prob_clamp;
    if (p_imm < eps) p_imm = eps;
    if (p_imm > 1.0f - eps) p_imm = 1.0f - eps;
    out->p_imm = p_imm;
    return 0;
}

/* ============================================================================
 * Public Thread-Safe APIs
 * ========================================================================== */

int rwkv_engine_step(
    RwkvEngine* engine,
    const float* features,
    const int64_t* entity_ids,
    int skip,
    RwkvStepOutput* out
) {
    if (!engine || !features || !entity_ids || !out) return -1;
    if (skip) {
        pthread_rwlock_rdlock(&engine->state_lock);
    } else {
        pthread_rwlock_wrlock(&engine->state_lock);
    }
    int rc = engine_step_locked(engine, features, entity_ids, skip, out);
    pthread_rwlock_unlock(&engine->state_lock);
    return rc;
}

int rwkv_engine_query_batch(
    RwkvEngine* engine,
    int32_t count,
    const float* features_batch,
    const int64_t* entity_ids_batch,
    RwkvStepOutput* outs
) {
    if (!engine || count < 0 || (count > 0 && (!features_batch || !entity_ids_batch || !outs))) {
        return -1;
    }
    pthread_rwlock_rdlock(&engine->state_lock);
    int rc = 0;
    for (int32_t i = 0; i < count; ++i) {
        rc = engine_step_locked(
            engine,
            features_batch + (size_t)i * (size_t)engine->cfg.card_features,
            entity_ids_batch + (size_t)i * (size_t)engine->cfg.n_streams,
            1,
            &outs[i]
        );
        if (rc != 0) break;
    }
    pthread_rwlock_unlock(&engine->state_lock);
    return rc;
}

int rwkv_engine_step_with_undo(
    RwkvEngine* engine,
    const float* features,
    const int64_t* entity_ids,
    RwkvStepOutput* out,
    RwkvUndoToken** out_undo
) {
    if (!engine || !features || !entity_ids || !out || !out_undo) return -1;
    *out_undo = NULL;

    RwkvUndoToken* tok = (RwkvUndoToken*)calloc(1, sizeof(RwkvUndoToken));
    if (!tok) return -2;

    pthread_rwlock_wrlock(&engine->state_lock);
    tok->n_streams = engine->cfg.n_streams;
    tok->prev_global_step_count = engine->global_step_count;

    for (int32_t s = 0; s < engine->cfg.n_streams; ++s) {
        tok->entity_ids[s] = entity_ids[s];
        size_t nf = entity_state_floats(&engine->cfg, s);
        tok->state_floats[s] = nf;
        float* existing = entity_table_get(&engine->tables[s], entity_ids[s]);
        if (existing) {
            tok->existed[s] = 1;
            tok->prev_states[s] = (float*)malloc(nf * sizeof(float));
            if (!tok->prev_states[s]) {
                pthread_rwlock_unlock(&engine->state_lock);
                rwkv_undo_destroy(tok);
                return -3;
            }
            memcpy(tok->prev_states[s], existing, nf * sizeof(float));
        } else {
            tok->existed[s] = 0;
            tok->prev_states[s] = NULL;
        }
    }

    int rc = engine_step_locked(engine, features, entity_ids, 0, out);
    pthread_rwlock_unlock(&engine->state_lock);

    if (rc != 0) {
        rwkv_undo_destroy(tok);
        return rc;
    }
    *out_undo = tok;
    return 0;
}

int rwkv_engine_apply_undo(RwkvEngine* engine, RwkvUndoToken* undo) {
    if (!engine || !undo) return -1;
    pthread_rwlock_wrlock(&engine->state_lock);
    for (int32_t s = 0; s < undo->n_streams; ++s) {
        if (undo->existed[s]) {
            float* ptr = entity_table_get_or_create(&engine->tables[s], undo->entity_ids[s], undo->state_floats[s]);
            if (!ptr) {
                pthread_rwlock_unlock(&engine->state_lock);
                return -2;
            }
            memcpy(ptr, undo->prev_states[s], undo->state_floats[s] * sizeof(float));
        } else {
            entity_table_remove(&engine->tables[s], undo->entity_ids[s]);
        }
    }
    engine->global_step_count = undo->prev_global_step_count;
    pthread_rwlock_unlock(&engine->state_lock);
    return 0;
}

void rwkv_undo_destroy(RwkvUndoToken* undo) {
    if (!undo) return;
    for (int32_t s = 0; s < undo->n_streams; ++s) {
        free(undo->prev_states[s]);
    }
    free(undo);
}

int64_t rwkv_engine_prune_entities(
    RwkvEngine* engine,
    int32_t stream_idx,
    const int64_t* dead_ids,
    int32_t count
) {
    if (!engine || stream_idx < 0 || stream_idx >= engine->cfg.n_streams || count < 0) return -1;
    if (count == 0) return 0;
    if (!dead_ids) return -1;

    pthread_rwlock_wrlock(&engine->state_lock);
    int64_t removed = 0;
    for (int32_t i = 0; i < count; ++i) {
        removed += entity_table_remove(&engine->tables[stream_idx], dead_ids[i]);
    }
    pthread_rwlock_unlock(&engine->state_lock);
    return removed;
}

uint64_t rwkv_engine_global_step_count(RwkvEngine* engine) {
    if (!engine) return 0;
    pthread_rwlock_rdlock(&engine->state_lock);
    uint64_t c = engine->global_step_count;
    pthread_rwlock_unlock(&engine->state_lock);
    return c;
}

int64_t rwkv_engine_stream_entity_count(RwkvEngine* engine, int32_t stream_idx) {
    if (!engine || stream_idx < 0 || stream_idx >= engine->cfg.n_streams) return -1;
    pthread_rwlock_rdlock(&engine->state_lock);
    int64_t c = (int64_t)engine->tables[stream_idx].count;
    pthread_rwlock_unlock(&engine->state_lock);
    return c;
}

/* ============================================================================
 * Binary f32 State Snapshot Persistence
 * Format:
 *   magic[9] = "IRRWKVST1"
 *   sha256[64] (ASCII hex, zero-padded if shorter)
 *   u64 global_step_count
 *   u32 n_streams
 *   For each stream s:
 *     u64 entity_count
 *     u64 floats_per_entity
 *     For each entity:
 *       i64 entity_id
 *       f32 data[floats_per_entity]
 * ========================================================================== */

static const char STATE_MAGIC[10] = "IRRWKVST1";

int rwkv_engine_save_state(RwkvEngine* engine, const char* path, const char* model_sha256_hex) {
    if (!engine || !path) return -1;
    FILE* fp = fopen(path, "wb");
    if (!fp) return -2;

    char sha[64];
    memset(sha, 0, sizeof(sha));
    if (model_sha256_hex) {
        size_t len = strlen(model_sha256_hex);
        if (len > 64) len = 64;
        memcpy(sha, model_sha256_hex, len);
    }

    pthread_rwlock_rdlock(&engine->state_lock);
    int rc = 0;
    if (fwrite(STATE_MAGIC, 1, 9, fp) != 9 ||
        fwrite(sha, 1, 64, fp) != 64 ||
        fwrite(&engine->global_step_count, sizeof(uint64_t), 1, fp) != 1) {
        rc = -3;
        goto done;
    }
    uint32_t n_streams = (uint32_t)engine->cfg.n_streams;
    if (fwrite(&n_streams, sizeof(uint32_t), 1, fp) != 1) {
        rc = -3;
        goto done;
    }

    for (int32_t s = 0; s < engine->cfg.n_streams; ++s) {
        const EntityTable* t = &engine->tables[s];
        uint64_t ecount = (uint64_t)t->count;
        uint64_t fpe = (uint64_t)entity_state_floats(&engine->cfg, s);
        if (fwrite(&ecount, sizeof(uint64_t), 1, fp) != 1 ||
            fwrite(&fpe, sizeof(uint64_t), 1, fp) != 1) {
            rc = -4;
            goto done;
        }
        for (size_t i = 0; i < t->capacity; ++i) {
            if (t->slots[i].state == 1) {
                if (fwrite(&t->slots[i].key, sizeof(int64_t), 1, fp) != 1 ||
                    fwrite(t->slots[i].data, sizeof(float), (size_t)fpe, fp) != (size_t)fpe) {
                    rc = -5;
                    goto done;
                }
            }
        }
    }

    if (fflush(fp) != 0) rc = -6;
done:
    pthread_rwlock_unlock(&engine->state_lock);
    fclose(fp);
    return rc;
}

int rwkv_engine_load_state(RwkvEngine* engine, const char* path, const char* expected_model_sha256_hex) {
    if (!engine || !path) return -1;
    FILE* fp = fopen(path, "rb");
    if (!fp) return -2;

    char magic[9];
    char sha[64];
    uint64_t gsc = 0;
    uint32_t n_streams = 0;

    if (read_exact(fp, magic, 9) != 0 || memcmp(magic, STATE_MAGIC, 9) != 0) {
        fclose(fp);
        return -3;
    }
    if (read_exact(fp, sha, 64) != 0) {
        fclose(fp);
        return -4;
    }
    if (expected_model_sha256_hex && expected_model_sha256_hex[0] != '\0') {
        char exp_sha[64];
        memset(exp_sha, 0, sizeof(exp_sha));
        size_t len = strlen(expected_model_sha256_hex);
        if (len > 64) len = 64;
        memcpy(exp_sha, expected_model_sha256_hex, len);
        if (memcmp(sha, exp_sha, 64) != 0) {
            fclose(fp);
            return -5; /* model hash mismatch */
        }
    }
    if (read_exact(fp, &gsc, sizeof(uint64_t)) != 0 ||
        read_exact(fp, &n_streams, sizeof(uint32_t)) != 0 ||
        (int32_t)n_streams != engine->cfg.n_streams) {
        fclose(fp);
        return -6;
    }

    pthread_rwlock_wrlock(&engine->state_lock);
    for (int32_t s = 0; s < engine->cfg.n_streams; ++s) {
        entity_table_clear(&engine->tables[s]);
    }
    engine->global_step_count = gsc;

    int rc = 0;
    for (int32_t s = 0; s < engine->cfg.n_streams; ++s) {
        uint64_t ecount = 0, fpe = 0;
        if (read_exact(fp, &ecount, sizeof(uint64_t)) != 0 ||
            read_exact(fp, &fpe, sizeof(uint64_t)) != 0) {
            rc = -7;
            break;
        }
        if (fpe != (uint64_t)entity_state_floats(&engine->cfg, s)) {
            rc = -8;
            break;
        }
        for (uint64_t i = 0; i < ecount; ++i) {
            int64_t key = 0;
            if (read_exact(fp, &key, sizeof(int64_t)) != 0) {
                rc = -9;
                break;
            }
            float* dst = entity_table_get_or_create(&engine->tables[s], key, (size_t)fpe);
            if (!dst || read_exact(fp, dst, (size_t)fpe * sizeof(float)) != 0) {
                rc = -10;
                break;
            }
        }
        if (rc != 0) break;
    }

    pthread_rwlock_unlock(&engine->state_lock);
    fclose(fp);
    return rc;
}
