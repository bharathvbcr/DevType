#include "local_llm_runtime.h"

#if __has_include(<llama/llama.h>)
#include <llama/llama.h>
#else
#include "llama.h"
#endif

#include <algorithm>
#include <array>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <limits>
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

void ensure_llama_backend_initialized() {
    static std::once_flag once;
    std::call_once(once, []() {
        llama_backend_init();
    });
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
    return true;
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

    ensure_llama_backend_initialized();

    std::lock_guard<std::mutex> lock(handle->mutex);
    if (handle->model != nullptr && handle->loaded_path == model_path && handle->context_size == context_size) {
        return LOCAL_LLM_STATUS_OK;
    }

    if (handle->context != nullptr) {
        llama_free(handle->context);
        handle->context = nullptr;
    }
    if (handle->model != nullptr) {
        llama_model_free(handle->model);
        handle->model = nullptr;
    }
    handle->context_size = 0;
    handle->loaded_path.clear();

    const auto load_started = std::chrono::steady_clock::now();

    llama_model_params mparams = llama_model_default_params();
    mparams.n_gpu_layers = gpu_layers;

    llama_model *model = llama_model_load_from_file(model_path, mparams);
    if (model == nullptr) {
        return LOCAL_LLM_STATUS_LOAD_FAILED;
    }

    llama_context_params cparams = llama_context_default_params();
    cparams.n_ctx = static_cast<uint32_t>(context_size);
    // The whole prompt is decoded in one call, which fails past n_batch (2048 by default).
    cparams.n_batch = cparams.n_ctx;
    const unsigned int hw_threads = std::max(1U, std::thread::hardware_concurrency());
    cparams.n_threads = static_cast<int32_t>(std::min(hw_threads, 8U));
    cparams.n_threads_batch = cparams.n_threads;

    llama_context *ctx = llama_init_from_model(model, cparams);
    if (ctx == nullptr) {
        llama_model_free(model);
        return LOCAL_LLM_STATUS_LOAD_FAILED;
    }

    const auto load_elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - load_started
    );
    handle->model = model;
    handle->context = ctx;
    handle->context_size = static_cast<int32_t>(llama_n_ctx(ctx));
    handle->last_load_ms = std::max<int64_t>(0, load_elapsed.count());
    handle->loaded_path = model_path;
    return LOCAL_LLM_STATUS_OK;
}

void local_llm_unload_model(local_llm_handle *handle) {
    if (handle == nullptr) {
        return;
    }
    std::lock_guard<std::mutex> lock(handle->mutex);
    if (handle->context != nullptr) {
        llama_free(handle->context);
        handle->context = nullptr;
    }
    if (handle->model != nullptr) {
        llama_model_free(handle->model);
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

local_llm_status local_llm_format_chat(
    local_llm_handle *handle,
    const local_llm_chat_message *messages,
    size_t message_count,
    bool add_generation_prompt,
    char *out_buffer,
    size_t out_buffer_size,
    size_t *out_length
) {
    if (handle == nullptr || messages == nullptr || message_count == 0 || out_length == nullptr) {
        return LOCAL_LLM_STATUS_INVALID_ARGUMENT;
    }

    std::vector<llama_chat_message> llama_messages;
    llama_messages.reserve(message_count);
    for (size_t i = 0; i < message_count; ++i) {
        if (messages[i].role == nullptr || messages[i].content == nullptr) {
            return LOCAL_LLM_STATUS_INVALID_ARGUMENT;
        }
        llama_messages.push_back(llama_chat_message{messages[i].role, messages[i].content});
    }

    std::lock_guard<std::mutex> lock(handle->mutex);
    if (handle->model == nullptr) {
        return LOCAL_LLM_STATUS_NOT_LOADED;
    }

    const char *tmpl = llama_model_chat_template(handle->model, nullptr);
    if (tmpl == nullptr || tmpl[0] == '\0') {
        return LOCAL_LLM_STATUS_TEMPLATE_UNAVAILABLE;
    }

    const int32_t buffer_len = (out_buffer != nullptr && out_buffer_size > 0)
        ? static_cast<int32_t>(std::min<size_t>(
            out_buffer_size,
            static_cast<size_t>(std::numeric_limits<int32_t>::max())
        ))
        : 0;

    const int32_t required = llama_chat_apply_template(
        tmpl,
        llama_messages.data(),
        llama_messages.size(),
        add_generation_prompt,
        out_buffer,
        buffer_len
    );
    if (required < 0) {
        return LOCAL_LLM_STATUS_TEMPLATE_UNAVAILABLE;
    }

    const size_t required_size = static_cast<size_t>(required);
    *out_length = required_size;
    if (out_buffer != nullptr && required_size < out_buffer_size) {
        out_buffer[required_size] = '\0';
    }
    return LOCAL_LLM_STATUS_OK;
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

    std::lock_guard<std::mutex> lock(handle->mutex);
    if (handle->model == nullptr || handle->context == nullptr) {
        return LOCAL_LLM_STATUS_NOT_LOADED;
    }

    // Clear KV cache / memory state before every generation so prior turns never leak
    // across requests or exhaust the context window.
    if (llama_memory_t memory = llama_get_memory(handle->context); memory != nullptr) {
        llama_memory_clear(memory, true);
    }

    const llama_vocab *vocab = llama_model_get_vocab(handle->model);
    if (vocab == nullptr) {
        return LOCAL_LLM_STATUS_GENERATION_FAILED;
    }

    const int32_t prompt_len = static_cast<int32_t>(std::strlen(prompt));
    const int32_t n_prompt = -llama_tokenize(vocab, prompt, prompt_len, nullptr, 0, true, true);
    if (n_prompt <= 0 || n_prompt > handle->context_size) {
        return LOCAL_LLM_STATUS_GENERATION_FAILED;
    }

    std::vector<llama_token> prompt_tokens(static_cast<size_t>(n_prompt));
    if (llama_tokenize(vocab, prompt, prompt_len, prompt_tokens.data(), n_prompt, true, true) < 0) {
        return LOCAL_LLM_STATUS_GENERATION_FAILED;
    }

    llama_sampler *sampler = llama_sampler_chain_init(llama_sampler_chain_default_params());
    if (sampler == nullptr) {
        return LOCAL_LLM_STATUS_GENERATION_FAILED;
    }

    if (params.temperature <= 0.01F) {
        llama_sampler_chain_add(sampler, llama_sampler_init_greedy());
    } else {
        llama_sampler_chain_add(sampler, llama_sampler_init_temp(params.temperature));
        llama_sampler_chain_add(sampler, llama_sampler_init_dist(params.seed));
    }

#if defined(__clang__)
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#elif defined(__GNUC__)
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wdeprecated-declarations"
#endif

    llama_batch batch = llama_batch_get_one(prompt_tokens.data(), n_prompt);
    local_llm_status status = LOCAL_LLM_STATUS_OK;
    llama_token next_token = 0;
    std::vector<char> piece_buf(256);
    const auto decode_started = std::chrono::steady_clock::now();
    int32_t generated_tokens = 0;
    const int32_t max_tokens = std::min(params.max_tokens, handle->context_size - n_prompt);

    while (true) {
        if (llama_decode(handle->context, batch) != 0) {
            status = LOCAL_LLM_STATUS_GENERATION_FAILED;
            break;
        }

        next_token = llama_sampler_sample(sampler, handle->context, -1);
        // Control tokens are never answer text; one outside the end-of-generation set still
        // marks the end of the turn.
        if (llama_vocab_is_eog(vocab, next_token) || llama_vocab_is_control(vocab, next_token)) {
            break;
        }
        // Checked after sampling, so an answer that exactly fills the budget is still complete.
        if (generated_tokens >= max_tokens) {
            status = LOCAL_LLM_STATUS_TRUNCATED;
            break;
        }
        ++generated_tokens;

        int32_t piece_len = llama_token_to_piece(
            vocab,
            next_token,
            piece_buf.data(),
            static_cast<int32_t>(piece_buf.size()),
            0,
            false
        );
        if (piece_len < 0) {
            piece_buf.resize(static_cast<size_t>(-piece_len));
            piece_len = llama_token_to_piece(
                vocab,
                next_token,
                piece_buf.data(),
                static_cast<int32_t>(piece_buf.size()),
                0,
                false
            );
        }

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

        batch = llama_batch_get_one(&next_token, 1);
    }

#if defined(__clang__)
#pragma clang diagnostic pop
#elif defined(__GNUC__)
#pragma GCC diagnostic pop
#endif

    const auto decode_elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - decode_started
    );
    handle->last_decode_ms = std::max<int64_t>(0, decode_elapsed.count());
    handle->last_generated_tokens = generated_tokens;

    llama_sampler_free(sampler);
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
