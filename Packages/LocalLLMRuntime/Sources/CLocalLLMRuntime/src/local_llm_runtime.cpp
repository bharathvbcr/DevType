#include "local_llm_runtime.h"

#if __has_include(<llama/llama.h>)
#include <llama/llama.h>
#else
#include "llama.h"
#endif

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <limits>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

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

} // namespace

struct local_llm_handle {
    std::mutex mutex;
    llama_model *model = nullptr;
    llama_context *context = nullptr;
    int32_t context_size = 0;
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

    llama_model_params mparams = llama_model_default_params();
    mparams.n_gpu_layers = gpu_layers;

    llama_model *model = llama_model_load_from_file(model_path, mparams);
    if (model == nullptr) {
        return LOCAL_LLM_STATUS_LOAD_FAILED;
    }

    llama_context_params cparams = llama_context_default_params();
    cparams.n_ctx = static_cast<uint32_t>(context_size);
    const unsigned int hw_threads = std::max(1U, std::thread::hardware_concurrency());
    cparams.n_threads = static_cast<int32_t>(std::min(hw_threads, 8U));
    cparams.n_threads_batch = cparams.n_threads;

    llama_context *ctx = llama_init_from_model(model, cparams);
    if (ctx == nullptr) {
        llama_model_free(model);
        return LOCAL_LLM_STATUS_LOAD_FAILED;
    }

    handle->model = model;
    handle->context = ctx;
    handle->context_size = static_cast<int32_t>(llama_n_ctx(ctx));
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

    for (int32_t generated = 0; generated < params.max_tokens; ++generated) {
        if (llama_decode(handle->context, batch) != 0) {
            status = LOCAL_LLM_STATUS_GENERATION_FAILED;
            break;
        }

        next_token = llama_sampler_sample(sampler, handle->context, -1);
        if (llama_vocab_is_eog(vocab, next_token)) {
            break;
        }

        int32_t piece_len = llama_token_to_piece(
            vocab,
            next_token,
            piece_buf.data(),
            static_cast<int32_t>(piece_buf.size()),
            0,
            true
        );
        if (piece_len < 0) {
            piece_buf.resize(static_cast<size_t>(-piece_len));
            piece_len = llama_token_to_piece(
                vocab,
                next_token,
                piece_buf.data(),
                static_cast<int32_t>(piece_buf.size()),
                0,
                true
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

    llama_sampler_free(sampler);
    return status;
}

} // extern "C"
