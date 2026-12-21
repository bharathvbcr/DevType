#ifndef DEVTYPE_LOCAL_LLM_RUNTIME_H
#define DEVTYPE_LOCAL_LLM_RUNTIME_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct local_llm_handle local_llm_handle;

typedef enum local_llm_status {
    LOCAL_LLM_STATUS_OK = 0,
    LOCAL_LLM_STATUS_INVALID_ARGUMENT = 1,
    LOCAL_LLM_STATUS_LIBRARY_UNAVAILABLE = 2,
    LOCAL_LLM_STATUS_INVALID_GGUF = 3,
    LOCAL_LLM_STATUS_LOAD_FAILED = 4,
    LOCAL_LLM_STATUS_NOT_LOADED = 5,
    LOCAL_LLM_STATUS_GENERATION_FAILED = 6,
    LOCAL_LLM_STATUS_CANCELLED = 7
} local_llm_status;

typedef struct local_llm_gguf_info {
    uint32_t version;
    uint64_t tensor_count;
    uint64_t metadata_kv_count;
} local_llm_gguf_info;

typedef struct local_llm_generation_params {
    float temperature;
    int32_t max_tokens;
    uint32_t seed;
    int32_t threads;
} local_llm_generation_params;

typedef struct local_llm_resource_snapshot {
    int32_t pid;
    uint64_t rss_bytes;
    uint64_t peak_rss_bytes;
    int64_t last_load_ms;
    int64_t last_decode_ms;
    int32_t last_generated_tokens;
    int32_t context_size;
    bool is_loaded;
} local_llm_resource_snapshot;

/// Callback invoked for each decoded UTF-8 token piece.
/// Return `true` to continue generation, or `false` to cancel cooperatively.
typedef bool (*local_llm_token_callback)(const char *piece, size_t piece_length, void *user_data);

/// Validates the GGUF binary header (magic bytes and supported version) without loading weights.
local_llm_status local_llm_inspect_gguf(
    const char *model_path,
    local_llm_gguf_info *out_info
);

/// Returns true when an in-process llama.cpp shared library can be resolved on this host.
bool local_llm_is_library_available(void);

/// Creates a new runtime handle. Must be destroyed with `local_llm_destroy`.
local_llm_handle *local_llm_create(void);

/// Destroys a runtime handle, unloading any resident model weights first.
void local_llm_destroy(local_llm_handle *handle);

/// Loads GGUF model weights into memory with the requested context window size.
local_llm_status local_llm_load_model(
    local_llm_handle *handle,
    const char *model_path,
    int32_t context_size,
    int32_t gpu_layers
);

/// Immediately releases model weights and KV cache from memory.
void local_llm_unload_model(local_llm_handle *handle);

/// Returns true when model weights are currently resident in memory.
bool local_llm_is_loaded(const local_llm_handle *handle);

/// Returns the active context window size for the loaded model, or 0 if unloaded.
int32_t local_llm_context_size(const local_llm_handle *handle);

/// Runs in-process token generation for the formatted prompt, streaming UTF-8 pieces
/// to `callback`. Stops cleanly when `callback` returns false or EOS is reached.
local_llm_status local_llm_generate(
    local_llm_handle *handle,
    const char *prompt,
    local_llm_generation_params params,
    local_llm_token_callback callback,
    void *user_data
);

/// Populates a process-scoped resource and timing snapshot (PID, RSS, peak RSS,
/// last model load duration, last decode duration, and generated token count).
/// `handle` may be NULL to query process-only memory counters.
bool local_llm_get_resource_snapshot(
    const local_llm_handle *handle,
    local_llm_resource_snapshot *out_snapshot
);

#ifdef __cplusplus
}
#endif

#endif // DEVTYPE_LOCAL_LLM_RUNTIME_H
