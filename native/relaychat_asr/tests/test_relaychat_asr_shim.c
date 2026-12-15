/*
 * Unit tests for RelayChat's first-party native offline ASR FFI shim
 * (`native/relaychat_asr/relaychat_asr_shim.c`).
 *
 * Built in two configurations via CMake/CTest:
 *   1. `test_relaychat_asr_stub` — links against the stub shared library to
 *      verify exported ABI symbols, null safety, and clean error reporting.
 *   2. `test_relaychat_asr_engines` — compiles with mock Sherpa-ONNX &
 *      CrispASR backends to exercise resampling, language normalization,
 *      SenseVoice/CTC file discovery, caching, hot language switching, and
 *      memory cleanup under ASan/UBSan.
 */

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(RELAYCHAT_ASR_TEST_MOCK_ENGINES)
#include <sys/stat.h>
#include <unistd.h>
#endif

#include "../relaychat_asr_shim.h"

#if defined(RELAYCHAT_ASR_TEST_MOCK_ENGINES)
#include "crispasr_session.h"
#include "sherpa-onnx/c-api/c-api.h"

struct SherpaOnnxOfflineRecognizer {
  char last_lang[32];
  int threads;
  int set_config_calls;
  int is_sensevoice;
};

struct SherpaOnnxOfflineStream {
  int32_t sample_rate;
  int32_t sample_count;
};

static int g_sherpa_create_count = 0;
static int g_sherpa_destroy_count = 0;
static int g_sherpa_set_config_count = 0;
static char g_sherpa_last_lang[32] = {0};

const SherpaOnnxOfflineRecognizer* SherpaOnnxCreateOfflineRecognizer(
    const SherpaOnnxOfflineRecognizerConfig* config) {
  if (!config || !config->model_config.tokens) return NULL;
  g_sherpa_create_count++;
  SherpaOnnxOfflineRecognizer* rec =
      (SherpaOnnxOfflineRecognizer*)calloc(1, sizeof(*rec));
  assert(rec != NULL);
  rec->threads = config->model_config.num_threads;
  rec->is_sensevoice = config->model_config.sense_voice.model != NULL;
  const char* lang =
      rec->is_sensevoice ? config->model_config.sense_voice.language : "";
  snprintf(rec->last_lang, sizeof(rec->last_lang), "%s", lang ? lang : "");
  snprintf(g_sherpa_last_lang, sizeof(g_sherpa_last_lang), "%s", rec->last_lang);
  return rec;
}

void SherpaOnnxDestroyOfflineRecognizer(const SherpaOnnxOfflineRecognizer* rec) {
  if (rec) {
    g_sherpa_destroy_count++;
    free((void*)rec);
  }
}

void SherpaOnnxOfflineRecognizerSetConfig(
    const SherpaOnnxOfflineRecognizer* rec,
    const SherpaOnnxOfflineRecognizerConfig* config) {
  assert(rec != NULL && config != NULL);
  g_sherpa_set_config_count++;
  SherpaOnnxOfflineRecognizer* mut = (SherpaOnnxOfflineRecognizer*)rec;
  mut->set_config_calls++;
  const char* lang =
      mut->is_sensevoice ? config->model_config.sense_voice.language : "";
  snprintf(mut->last_lang, sizeof(mut->last_lang), "%s", lang ? lang : "");
  snprintf(g_sherpa_last_lang, sizeof(g_sherpa_last_lang), "%s", mut->last_lang);
}

const SherpaOnnxOfflineStream* SherpaOnnxCreateOfflineStream(
    const SherpaOnnxOfflineRecognizer* rec) {
  assert(rec != NULL);
  return (const SherpaOnnxOfflineStream*)calloc(1, sizeof(SherpaOnnxOfflineStream));
}

void SherpaOnnxDestroyOfflineStream(const SherpaOnnxOfflineStream* stream) {
  free((void*)stream);
}

void SherpaOnnxAcceptWaveformOffline(
    const SherpaOnnxOfflineStream* stream,
    int32_t sample_rate,
    const float* samples,
    int32_t n) {
  assert(stream != NULL && samples != NULL && n > 0);
  SherpaOnnxOfflineStream* mut = (SherpaOnnxOfflineStream*)stream;
  mut->sample_rate = sample_rate;
  mut->sample_count = n;
}

void SherpaOnnxDecodeOfflineStream(
    const SherpaOnnxOfflineRecognizer* rec,
    const SherpaOnnxOfflineStream* stream) {
  assert(rec != NULL && stream != NULL);
}

const SherpaOnnxOfflineRecognizerResult* SherpaOnnxGetOfflineStreamResult(
    const SherpaOnnxOfflineStream* stream) {
  assert(stream != NULL);
  SherpaOnnxOfflineRecognizerResult* res =
      (SherpaOnnxOfflineRecognizerResult*)calloc(1, sizeof(*res));
  assert(res != NULL);
  char* buf = (char*)malloc(128);
  assert(buf != NULL);
  snprintf(buf, 128, "sherpa:%s:%d:%d", g_sherpa_last_lang, stream->sample_rate,
           stream->sample_count);
  res->text = buf;
  return res;
}

void SherpaOnnxDestroyOfflineRecognizerResult(
    const SherpaOnnxOfflineRecognizerResult* r) {
  if (r) {
    free((void*)r->text);
    free((void*)r);
  }
}

struct crispasr_session {
  int threads;
};

struct crispasr_session_result {
  char seg0[64];
  char seg1[64];
};

static int g_crisp_open_count = 0;
static int g_crisp_close_count = 0;
static int g_crisp_last_samples = 0;
static char g_crisp_last_lang[32] = {0};

crispasr_session* crispasr_session_open(const char* model_path, int n_threads) {
  if (!model_path || strstr(model_path, "missing") != NULL) return NULL;
  g_crisp_open_count++;
  crispasr_session* s = (crispasr_session*)calloc(1, sizeof(*s));
  assert(s != NULL);
  s->threads = n_threads;
  return s;
}

void crispasr_session_close(crispasr_session* session) {
  if (session) {
    g_crisp_close_count++;
    free(session);
  }
}

crispasr_session_result* crispasr_session_transcribe(
    crispasr_session* session,
    const float* pcm,
    int n_samples) {
  return crispasr_session_transcribe_lang(session, pcm, n_samples, "auto");
}

crispasr_session_result* crispasr_session_transcribe_lang(
    crispasr_session* session,
    const float* pcm,
    int n_samples,
    const char* lang) {
  assert(session != NULL && pcm != NULL && n_samples > 0);
  g_crisp_last_samples = n_samples;
  snprintf(g_crisp_last_lang, sizeof(g_crisp_last_lang), "%s", lang ? lang : "");
  crispasr_session_result* r =
      (crispasr_session_result*)calloc(1, sizeof(*r));
  assert(r != NULL);
  snprintf(r->seg0, sizeof(r->seg0), "hello");
  snprintf(r->seg1, sizeof(r->seg1), "%s", g_crisp_last_lang);
  return r;
}

int crispasr_session_result_n_segments(const crispasr_session_result* res) {
  return res ? 2 : 0;
}

const char* crispasr_session_result_segment_text(
    const crispasr_session_result* res,
    int index) {
  if (!res) return NULL;
  return index == 0 ? res->seg0 : res->seg1;
}

void crispasr_session_result_free(crispasr_session_result* res) { free(res); }

static void touch_file(const char* path) {
  FILE* f = fopen(path, "wb");
  assert(f != NULL);
  fputs("stub", f);
  fclose(f);
}

static void run_mock_engine_tests(void) {
  assert(relaychat_asr_capabilities() ==
         (RELAYCHAT_ASR_CAP_SHERPA | RELAYCHAT_ASR_CAP_CRISPASR));

  float pcm[480];
  for (int i = 0; i < 480; i++) pcm[i] = 0.01f * (float)(i % 10);

  /* Null / invalid argument checks */
  assert(relaychat_sherpa_transcribe_pcm16(NULL, pcm, 160, 16000, "zh", 2) == NULL);
  assert(strlen(relaychat_asr_last_error()) > 0);
  assert(relaychat_sherpa_transcribe_pcm16("/tmp", NULL, 160, 16000, "zh", 2) == NULL);
  assert(relaychat_sherpa_transcribe_pcm16("/tmp", pcm, 0, 16000, "zh", 2) == NULL);
  assert(relaychat_crispasr_transcribe_pcm16(NULL, pcm, 160, 16000, "en", 2) == NULL);
  assert(relaychat_crispasr_transcribe_pcm16("", pcm, 160, 16000, "en", 2) == NULL);
  assert(relaychat_crispasr_transcribe_pcm16("/tmp/missing.gguf", pcm, 160, 16000, "en", 2) == NULL);
  assert(strstr(relaychat_asr_last_error(), "load failed") != NULL);

  /* CrispASR resampling (48kHz -> 16kHz), lang normalization (zh-CN -> zh), and session caching */
  char* c1 = relaychat_crispasr_transcribe_pcm16(
      "/tmp/cohere.gguf", pcm, 480, 48000, "  ZH-CN ", 4);
  assert(c1 != NULL);
  assert(strcmp(c1, "hello zh") == 0);
  assert(g_crisp_open_count == 1);
  assert(g_crisp_last_samples == 160);
  relaychat_asr_free_string(c1);

  /* Second call reuses cached session and normalizes "auto" -> untagged transcribe */
  char* c2 = relaychat_crispasr_transcribe_pcm16(
      "/tmp/cohere.gguf", pcm, 160, 16000, "auto", 4);
  assert(c2 != NULL);
  assert(strcmp(c2, "hello auto") == 0);
  assert(g_crisp_open_count == 1);
  relaychat_asr_free_string(c2);

  /* SenseVoice directory discovery, language hot-switch, and release */
  char tmpl[] = "/tmp/rc_sensevoice_test_XXXXXX";
  char* dir = mkdtemp(tmpl);
  assert(dir != NULL);
  char onnx_path[512];
  char tok_path[512];
  snprintf(onnx_path, sizeof(onnx_path), "%s/model.int8.onnx", dir);
  snprintf(tok_path, sizeof(tok_path), "%s/tokens.txt", dir);
  touch_file(onnx_path);
  touch_file(tok_path);

  char* s1 = relaychat_sherpa_transcribe_pcm16(dir, pcm, 160, 16000, "zh-CN", 2);
  assert(s1 != NULL);
  assert(strcmp(s1, "sherpa:zh:16000:160") == 0);
  assert(g_sherpa_create_count == 1);
  relaychat_asr_free_string(s1);

  /* Hot-switch language to Cantonese ("yue") without recreating recognizer */
  char* s2 = relaychat_sherpa_transcribe_pcm16(dir, pcm, 160, 16000, "yue", 2);
  assert(s2 != NULL);
  assert(strcmp(s2, "sherpa:yue:16000:160") == 0);
  assert(g_sherpa_create_count == 1);
  assert(g_sherpa_set_config_count == 1);
  relaychat_asr_free_string(s2);

  /* Unsupported language ("de") falls back to "" auto detection */
  char* s3 = relaychat_sherpa_transcribe_pcm16(dir, pcm, 160, 16000, "de-DE", 2);
  assert(s3 != NULL);
  assert(strcmp(s3, "sherpa::16000:160") == 0);
  relaychat_asr_free_string(s3);

  /* Releasing cached models frees both backends cleanly and is idempotent */
  relaychat_asr_release_cached_models();
  relaychat_asr_release_cached_models();
  assert(g_sherpa_destroy_count == 1);
  assert(g_crisp_close_count == 1);

  unlink(onnx_path);
  unlink(tok_path);
  rmdir(dir);
}
#endif /* RELAYCHAT_ASR_TEST_MOCK_ENGINES */

int main(void) {
  relaychat_asr_free_string(NULL);
  relaychat_asr_release_cached_models();

#if defined(RELAYCHAT_ASR_TEST_MOCK_ENGINES)
  run_mock_engine_tests();
#else
  assert(relaychat_asr_capabilities() == 0);
  float pcm[4] = {0.0f, 0.1f, -0.1f, 0.0f};
  assert(relaychat_sherpa_transcribe_pcm16("/nonexistent", pcm, 4, 16000, "zh", 2) == NULL);
  assert(strstr(relaychat_asr_last_error(), "not compiled") != NULL);
  assert(relaychat_crispasr_transcribe_pcm16("/nonexistent", pcm, 4, 16000, "en", 2) == NULL);
  assert(strstr(relaychat_asr_last_error(), "not compiled") != NULL);
#endif

  puts("relaychat_asr_shim tests passed");
  return 0;
}
