#include "local_llm_runtime.h"

#include <algorithm>
#include <array>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <dlfcn.h>
#include <fstream>
#include <mutex>
#include <string>
#include <sys/resource.h>
#include <thread>
#include <unistd.h>
#include <vector>

#ifdef __APPLE__
#include <mach/mach.h>
#endif

namespace {

constexpr uint32_t kGGUFMagic = 0x46554747U; // "GGUF" little-endian
constexpr uint32_t kMinGGUFVersion = 2;
constexpr uint32_t kMaxGGUFVersion = 3;

// Opaque llama.cpp C ABI types used via dynamic symbol lookup so DevType stays
// decoupled from a single upstream llama.cpp build layout while running 100%
// in-process when libllama is present.
struct llama_model;
struct llama_context;
struct llama_vocab;
struct llama_sampler;

typedef int32_t llama_token;
typedef int32_t llama_pos;
typedef int32_t llama_seq_id;

struct llama_batch {
    int32_t n_tokens;
    llama_token *token;
    float *embd;
    llama_pos *pos;
    int32_t *n_seq_id;
    llama_seq_id **seq_id;
    int8_t *logits;
};

struct llama_model_params {
    void *devices;
    void *tensor_buft_overrides;
    int32_t n_gpu_layers;
    int32_t split_mode;
    int32_t main_gpu;
    const float *tensor_split;
    bool (*progress_callback)(float progress, void *user_data);
    void *progress_callback_user_data;
    void *kv_overrides;
    bool vocab_only;
    bool use_mmap;
    bool use_mlock;
    bool check_tensors;
};

struct llama_context_params {
    uint32_t n_ctx;
    uint32_t n_batch;
    uint32_t n_ubatch;
    uint32_t n_seq_max;
    int32_t n_threads;
    int32_t n_threads_batch;
    int32_t rope_scaling_type;
    int32_t pooling_type;
    int32_t attention_type;
    float rope_freq_base;
    float rope_freq_scale;
    float yarn_ext_factor;
    float yarn_attn_factor;
    float yarn_beta_fast;
    float yarn_beta_slow;
    uint32_t yarn_orig_ctx;
    float defrag_thold;
    void *cb_eval;
    void *cb_eval_user_data;
    int32_t type_k;
    int32_t type_v;
    bool logits_all;
    bool embeddings;
    bool offload_kqv;
    bool flash_attn;
    bool no_perf;
    void *abort_callback;
    void *abort_callback_data;
};

struct llama_sampler_chain_params {
    bool no_perf;
};

struct LlamaAPI {
    void *dl_handle = nullptr;

    void (*backend_init)() = nullptr;
    void (*backend_free)() = nullptr;
    llama_model_params (*model_default_params)() = nullptr;
    llama_context_params (*context_default_params)() = nullptr;
    llama_model *(*model_load_from_file)(const char *, llama_model_params) = nullptr;
    void (*model_free)(llama_model *) = nullptr;
    const llama_vocab *(*model_get_vocab)(const llama_model *) = nullptr;
    llama_context *(*init_from_model)(llama_model *, llama_context_params) = nullptr;
    void (*free_context)(llama_context *) = nullptr;
    uint32_t (*n_ctx)(const llama_context *) = nullptr;
    int32_t (*tokenize)(const llama_vocab *, const char *, int32_t, llama_token *, int32_t, bool, bool) = nullptr;
    int32_t (*token_to_piece)(const llama_vocab *, llama_token, char *, int32_t, int32_t, bool) = nullptr;
    bool (*vocab_is_eog)(const llama_vocab *, llama_token) = nullptr;
    llama_batch (*batch_get_one)(llama_token *, int32_t) = nullptr;
    int32_t (*decode)(llama_context *, llama_batch) = nullptr;
    llama_sampler_chain_params (*sampler_chain_default_params)() = nullptr;
    llama_sampler *(*sampler_chain_init)(llama_sampler_chain_params) = nullptr;
    void (*sampler_chain_add)(llama_sampler *, llama_sampler *) = nullptr;
    llama_sampler *(*sampler_init_temp)(float) = nullptr;
    llama_sampler *(*sampler_init_dist)(uint32_t) = nullptr;
    llama_sampler *(*sampler_init_greedy)() = nullptr;
    llama_token (*sampler_sample)(llama_sampler *, llama_context *, int32_t) = nullptr;
    void (*sampler_free)(llama_sampler *) = nullptr;

    bool is_complete() const {
        return dl_handle != nullptr
            && model_default_params != nullptr
            && context_default_params != nullptr
            && model_load_from_file != nullptr
            && model_free != nullptr
            && model_get_vocab != nullptr
            && init_from_model != nullptr
            && free_context != nullptr
            && tokenize != nullptr
            && token_to_piece != nullptr
            && vocab_is_eog != nullptr
            && batch_get_one != nullptr
            && decode != nullptr
            && sampler_chain_default_params != nullptr
            && sampler_chain_init != nullptr
            && sampler_chain_add != nullptr
            && sampler_sample != nullptr
            && sampler_free != nullptr
            && (sampler_init_greedy != nullptr || (sampler_init_temp != nullptr && sampler_init_dist != nullptr));
    }
};

template <typename Fn>
void load_symbol(void *handle, const char *name, Fn &out_fn) {
    void *sym = dlsym(handle, name);
    if (sym != nullptr) {
        std::memcpy(&out_fn, &sym, sizeof(Fn));
    }
}

const LlamaAPI &resolve_llama_api() {
    static LlamaAPI api;
    static std::once_flag once;
    std::call_once(once, []() {
        const std::array<const char *, 6> candidates = {
            "@rpath/libllama.dylib",
            "@executable_path/../Frameworks/libllama.dylib",
            "/opt/homebrew/lib/libllama.dylib",
            "/usr/local/lib/libllama.dylib",
            "libllama.dylib",
            "libllama.so"
        };
        void *handle = nullptr;
        for (const char *path : candidates) {
            handle = dlopen(path, RTLD_NOW | RTLD_LOCAL);
            if (handle != nullptr) {
                break;
            }
        }
        if (handle == nullptr) {
            return;
        }
        api.dl_handle = handle;
        load_symbol(handle, "llama_backend_init", api.backend_init);
        load_symbol(handle, "llama_backend_free", api.backend_free);
        load_symbol(handle, "llama_model_default_params", api.model_default_params);
        load_symbol(handle, "llama_context_default_params", api.context_default_params);
        load_symbol(handle, "llama_model_load_from_file", api.model_load_from_file);
        if (api.model_load_from_file == nullptr) {
            load_symbol(handle, "llama_load_model_from_file", api.model_load_from_file);
        }
        load_symbol(handle, "llama_model_free", api.model_free);
        if (api.model_free == nullptr) {
            load_symbol(handle, "llama_free_model", api.model_free);
        }
        load_symbol(handle, "llama_model_get_vocab", api.model_get_vocab);
        load_symbol(handle, "llama_init_from_model", api.init_from_model);
        if (api.init_from_model == nullptr) {
            load_symbol(handle, "llama_new_context_with_model", api.init_from_model);
        }
        load_symbol(handle, "llama_free", api.free_context);
        load_symbol(handle, "llama_n_ctx", api.n_ctx);
        load_symbol(handle, "llama_tokenize", api.tokenize);
        load_symbol(handle, "llama_token_to_piece", api.token_to_piece);
        load_symbol(handle, "llama_vocab_is_eog", api.vocab_is_eog);
        load_symbol(handle, "llama_batch_get_one", api.batch_get_one);
        load_symbol(handle, "llama_decode", api.decode);
        load_symbol(handle, "llama_sampler_chain_default_params", api.sampler_chain_default_params);
        load_symbol(handle, "llama_sampler_chain_init", api.sampler_chain_init);
        load_symbol(handle, "llama_sampler_chain_add", api.sampler_chain_add);
        load_symbol(handle, "llama_sampler_init_temp", api.sampler_init_temp);
        load_symbol(handle, "llama_sampler_init_dist", api.sampler_init_dist);
        load_symbol(handle, "llama_sampler_init_greedy", api.sampler_init_greedy);
        load_symbol(handle, "llama_sampler_sample", api.sampler_sample);
        load_symbol(handle, "llama_sampler_free", api.sampler_free);

        if (api.is_complete() && api.backend_init != nullptr) {
            api.backend_init();
        }
    });
    return api;
}

template <typename T>
bool read_le(std::ifstream &stream, T &out_value) {
    return static_cast<bool>(stream.read(reinterpret_cast<char *>(&out_value), sizeof(T)));
}

void query_process_memory(uint64_t &out_rss_bytes, uint64_t &out_peak_rss_bytes) {
    out_rss_bytes = 0;
    out_peak_rss_bytes = 0;
#ifdef __APPLE__
    mach_task_basic_info_data_t info{};
    mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(
            mach_task_self(),
            MACH_TASK_BASIC_INFO,
            reinterpret_cast<task_info_t>(&info),
            &count
        ) == KERN_SUCCESS) {
        out_rss_bytes = static_cast<uint64_t>(info.resident_size);
        out_peak_rss_bytes = static_cast<uint64_t>(info.resident_size_max);
    }
    struct rusage usage{};
    if (getrusage(RUSAGE_SELF, &usage) == 0) {
        // On Darwin ru_maxrss is in bytes.
        const uint64_t ru_peak = static_cast<uint64_t>(usage.ru_maxrss);
        if (ru_peak > out_peak_rss_bytes) {
            out_peak_rss_bytes = ru_peak;
        }
        if (out_rss_bytes == 0) {
            out_rss_bytes = ru_peak;
        }
    }
#else
    struct rusage usage{};
    if (getrusage(RUSAGE_SELF, &usage) == 0) {
        // On Linux ru_maxrss is in kilobytes.
        const uint64_t ru_peak = static_cast<uint64_t>(usage.ru_maxrss) * 1024ULL;
        out_rss_bytes = ru_peak;
        out_peak_rss_bytes = ru_peak;
    }
#endif
}

} // namespace

struct local_llm_handle {
    mutable std::mutex mutex;
    llama_model *model = nullptr;
    llama_context *context = nullptr;
    int32_t context_size = 0;
    int64_t last_load_ms = 0;
    int64_t last_decode_ms = 0;
    int32_t last_generated_tokens = 0;
    std::string loaded_path;
};

extern "C" {

local_llm_status local_llm_inspect_gguf(
    const char *model_path,
    local_llm_gguf_info *out_info
) {
    if (model_path == nullptr || model_path[0] == '\0') {
        return LOCAL_LLM_STATUS_INVALID_ARGUMENT;
    }

    std::ifstream file(model_path, std::ios::binary);
    if (!file.is_open()) {
        return LOCAL_LLM_STATUS_INVALID_GGUF;
    }

    uint32_t magic = 0;
    uint32_t version = 0;
    uint64_t tensor_count = 0;
    uint64_t metadata_kv_count = 0;

    if (!read_le(file, magic)
        || !read_le(file, version)
        || !read_le(file, tensor_count)
        || !read_le(file, metadata_kv_count)) {
        return LOCAL_LLM_STATUS_INVALID_GGUF;
    }

    if (magic != kGGUFMagic || version < kMinGGUFVersion || version > kMaxGGUFVersion) {
        return LOCAL_LLM_STATUS_INVALID_GGUF;
    }

    if (out_info != nullptr) {
        out_info->version = version;
        out_info->tensor_count = tensor_count;
        out_info->metadata_kv_count = metadata_kv_count;
    }
    return LOCAL_LLM_STATUS_OK;
}

bool local_llm_is_library_available(void) {
    return resolve_llama_api().is_complete();
}

local_llm_handle *local_llm_create(void) {
    return new local_llm_handle();
}

void local_llm_destroy(local_llm_handle *handle) {
    if (handle == nullptr) {
        return;
    }
    local_llm_unload_model(handle);
    delete handle;
}

local_llm_status local_llm_load_model(
    local_llm_handle *handle,
    const char *model_path,
    int32_t context_size,
    int32_t gpu_layers
) {
    if (handle == nullptr || model_path == nullptr || model_path[0] == '\0' || context_size <= 0) {
        return LOCAL_LLM_STATUS_INVALID_ARGUMENT;
    }

    const local_llm_status gguf_status = local_llm_inspect_gguf(model_path, nullptr);
    if (gguf_status != LOCAL_LLM_STATUS_OK) {
        return gguf_status;
    }

    const LlamaAPI &api = resolve_llama_api();
    if (!api.is_complete()) {
        return LOCAL_LLM_STATUS_LIBRARY_UNAVAILABLE;
    }

    std::lock_guard<std::mutex> lock(handle->mutex);
    if (handle->model != nullptr && handle->loaded_path == model_path && handle->context_size == context_size) {
        return LOCAL_LLM_STATUS_OK;
    }

    if (handle->context != nullptr) {
        api.free_context(handle->context);
        handle->context = nullptr;
    }
    if (handle->model != nullptr) {
        api.model_free(handle->model);
        handle->model = nullptr;
    }
    handle->context_size = 0;
    handle->loaded_path.clear();

    const auto load_started = std::chrono::steady_clock::now();

    llama_model_params mparams = api.model_default_params();
    mparams.n_gpu_layers = gpu_layers;

    llama_model *model = api.model_load_from_file(model_path, mparams);
    if (model == nullptr) {
        return LOCAL_LLM_STATUS_LOAD_FAILED;
    }

    llama_context_params cparams = api.context_default_params();
    cparams.n_ctx = static_cast<uint32_t>(context_size);
    const unsigned int hw_threads = std::max(1U, std::thread::hardware_concurrency());
    cparams.n_threads = static_cast<int32_t>(std::min(hw_threads, 8U));
    cparams.n_threads_batch = cparams.n_threads;

    llama_context *ctx = api.init_from_model(model, cparams);
    if (ctx == nullptr) {
        api.model_free(model);
        return LOCAL_LLM_STATUS_LOAD_FAILED;
    }

    const auto load_elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - load_started
    );
    handle->model = model;
    handle->context = ctx;
    handle->context_size = api.n_ctx != nullptr ? static_cast<int32_t>(api.n_ctx(ctx)) : context_size;
    handle->last_load_ms = std::max<int64_t>(0, load_elapsed.count());
    handle->loaded_path = model_path;
    return LOCAL_LLM_STATUS_OK;
}

void local_llm_unload_model(local_llm_handle *handle) {
    if (handle == nullptr) {
        return;
    }
    std::lock_guard<std::mutex> lock(handle->mutex);
    const LlamaAPI &api = resolve_llama_api();
    if (handle->context != nullptr && api.free_context != nullptr) {
        api.free_context(handle->context);
        handle->context = nullptr;
    }
    if (handle->model != nullptr && api.model_free != nullptr) {
        api.model_free(handle->model);
        handle->model = nullptr;
    }
    handle->context_size = 0;
    handle->loaded_path.clear();
}

bool local_llm_is_loaded(const local_llm_handle *handle) {
    if (handle == nullptr) {
        return false;
    }
    return handle->model != nullptr && handle->context != nullptr;
}

int32_t local_llm_context_size(const local_llm_handle *handle) {
    if (handle == nullptr) {
        return 0;
    }
    return handle->context_size;
}

local_llm_status local_llm_generate(
    local_llm_handle *handle,
    const char *prompt,
    local_llm_generation_params params,
    local_llm_token_callback callback,
    void *user_data
) {
    if (handle == nullptr || prompt == nullptr || params.max_tokens <= 0) {
        return LOCAL_LLM_STATUS_INVALID_ARGUMENT;
    }

    const LlamaAPI &api = resolve_llama_api();
    if (!api.is_complete()) {
        return LOCAL_LLM_STATUS_LIBRARY_UNAVAILABLE;
    }

    std::lock_guard<std::mutex> lock(handle->mutex);
    if (handle->model == nullptr || handle->context == nullptr) {
        return LOCAL_LLM_STATUS_NOT_LOADED;
    }

    const llama_vocab *vocab = api.model_get_vocab(handle->model);
    if (vocab == nullptr) {
        return LOCAL_LLM_STATUS_GENERATION_FAILED;
    }

    const int32_t prompt_len = static_cast<int32_t>(std::strlen(prompt));
    int32_t n_prompt = -api.tokenize(vocab, prompt, prompt_len, nullptr, 0, true, true);
    if (n_prompt <= 0) {
        return LOCAL_LLM_STATUS_GENERATION_FAILED;
    }

    std::vector<llama_token> prompt_tokens(static_cast<size_t>(n_prompt));
    if (api.tokenize(vocab, prompt, prompt_len, prompt_tokens.data(), n_prompt, true, true) < 0) {
        return LOCAL_LLM_STATUS_GENERATION_FAILED;
    }

    llama_sampler *sampler = api.sampler_chain_init(api.sampler_chain_default_params());
    if (sampler == nullptr) {
        return LOCAL_LLM_STATUS_GENERATION_FAILED;
    }

    if (params.temperature <= 0.01F && api.sampler_init_greedy != nullptr) {
        api.sampler_chain_add(sampler, api.sampler_init_greedy());
    } else if (api.sampler_init_temp != nullptr && api.sampler_init_dist != nullptr) {
        api.sampler_chain_add(sampler, api.sampler_init_temp(params.temperature));
        api.sampler_chain_add(sampler, api.sampler_init_dist(params.seed));
    } else if (api.sampler_init_greedy != nullptr) {
        api.sampler_chain_add(sampler, api.sampler_init_greedy());
    }

    llama_batch batch = api.batch_get_one(prompt_tokens.data(), n_prompt);
    local_llm_status status = LOCAL_LLM_STATUS_OK;
    std::array<char, 256> piece_buf{};
    const auto decode_started = std::chrono::steady_clock::now();
    int32_t generated_tokens = 0;

    for (int32_t generated = 0; generated < params.max_tokens; ++generated) {
        if (api.decode(handle->context, batch) != 0) {
            status = LOCAL_LLM_STATUS_GENERATION_FAILED;
            break;
        }

        llama_token next_token = api.sampler_sample(sampler, handle->context, -1);
        if (api.vocab_is_eog(vocab, next_token)) {
            break;
        }
        ++generated_tokens;

        const int32_t piece_len = api.token_to_piece(
            vocab,
            next_token,
            piece_buf.data(),
            static_cast<int32_t>(piece_buf.size()),
            0,
            true
        );

        if (piece_len > 0 && callback != nullptr) {
            const bool should_continue = callback(
                piece_buf.data(),
                static_cast<size_t>(piece_len),
                user_data
            );
            if (!should_continue) {
                status = LOCAL_LLM_STATUS_CANCELLED;
                break;
            }
        }

        batch = api.batch_get_one(&next_token, 1);
    }

    const auto decode_elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - decode_started
    );
    handle->last_decode_ms = std::max<int64_t>(0, decode_elapsed.count());
    handle->last_generated_tokens = generated_tokens;

    api.sampler_free(sampler);
    return status;
}

bool local_llm_get_resource_snapshot(
    const local_llm_handle *handle,
    local_llm_resource_snapshot *out_snapshot
) {
    if (out_snapshot == nullptr) {
        return false;
    }

    std::memset(out_snapshot, 0, sizeof(*out_snapshot));
    out_snapshot->pid = static_cast<int32_t>(getpid());
    query_process_memory(out_snapshot->rss_bytes, out_snapshot->peak_rss_bytes);

    if (handle != nullptr) {
        std::lock_guard<std::mutex> lock(handle->mutex);
        out_snapshot->last_load_ms = handle->last_load_ms;
        out_snapshot->last_decode_ms = handle->last_decode_ms;
        out_snapshot->last_generated_tokens = handle->last_generated_tokens;
        out_snapshot->context_size = handle->context_size;
        out_snapshot->is_loaded = (handle->model != nullptr && handle->context != nullptr);
    }
    return true;
}

} // extern "C"
