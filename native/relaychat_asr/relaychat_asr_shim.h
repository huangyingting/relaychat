/*
 * RelayChat Native Offline ASR FFI Shim (librelaychat_sherpa / librelaychat_crispasr)
 *
 * ABI-stable C entrypoints consumed by RelayChat's Dart FFI worker isolate:
 *   - relaychat_asr_capabilities()
 *   - relaychat_sherpa_transcribe_pcm16(...)
 *   - relaychat_crispasr_transcribe_pcm16(...)
 *   - relaychat_asr_release_cached_models()
 *   - relaychat_asr_free_string(...)
 *   - relaychat_asr_last_error()
 *
 * Adapted from huangyingting/voxbar native speech FFI shim for RelayChat.
 */

#ifndef RELAYCHAT_ASR_SHIM_H
#define RELAYCHAT_ASR_SHIM_H

#include <stdint.h>

#if defined(_WIN32)
#define RELAYCHAT_ASR_EXPORT __declspec(dllexport)
#else
#define RELAYCHAT_ASR_EXPORT __attribute__((visibility("default")))
#endif

#define RELAYCHAT_ASR_CAP_SHERPA   (1 << 1)
#define RELAYCHAT_ASR_CAP_CRISPASR (1 << 3)

#ifdef __cplusplus
extern "C" {
#endif

RELAYCHAT_ASR_EXPORT int32_t relaychat_asr_capabilities(void);
RELAYCHAT_ASR_EXPORT void relaychat_asr_release_cached_models(void);
RELAYCHAT_ASR_EXPORT void relaychat_asr_free_string(char* ptr);
RELAYCHAT_ASR_EXPORT const char* relaychat_asr_last_error(void);

/*
 * Transcribes mono normalized float32 PCM samples in [-1.0, 1.0].
 * Returns a heap-allocated UTF-8 string owned by caller (free via
 * relaychat_asr_free_string), or NULL on error (inspect relaychat_asr_last_error).
 */
RELAYCHAT_ASR_EXPORT char* relaychat_crispasr_transcribe_pcm16(
    const char* model_path,
    const float* pcm_float,
    int32_t sample_count,
    int32_t sample_rate,
    const char* language,
    int32_t threads);

RELAYCHAT_ASR_EXPORT char* relaychat_sherpa_transcribe_pcm16(
    const char* model_dir,
    const float* pcm_float,
    int32_t sample_count,
    int32_t sample_rate,
    const char* language,
    int32_t threads);

#ifdef __cplusplus
}
#endif

#endif /* RELAYCHAT_ASR_SHIM_H */
