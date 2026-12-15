/*
 * RelayChat Native Offline ASR FFI Shim (librelaychat_sherpa / librelaychat_crispasr)
 *
 * Loaded models/sessions are cached in-process under a cross-platform mutex so
 * consecutive voice notes avoid reloading hundreds of MB of weights on every
 * call. Call relaychat_asr_release_cached_models() on idle timeout or memory
 * pressure to reclaim native RAM.
 *
 * Adapted from huangyingting/voxbar app/native/voxbar_ffi_shim.c.
 */

#if defined(_MSC_VER) && !defined(_CRT_SECURE_NO_WARNINGS)
#define _CRT_SECURE_NO_WARNINGS
#endif

#include <ctype.h>
#include <limits.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "relaychat_asr_shim.h"

#ifdef RELAYCHAT_ASR_WITH_CRISPASR
#include "crispasr_session.h"
#endif

#ifdef RELAYCHAT_ASR_WITH_SHERPA_ONNX
#include "sherpa-onnx/c-api/c-api.h"
#if !defined(_WIN32)
#include <dirent.h>
#include <sys/stat.h>
#endif
#endif

#if defined(RELAYCHAT_ASR_WITH_CRISPASR) || defined(RELAYCHAT_ASR_WITH_SHERPA_ONNX)
#define RELAYCHAT_ASR_HAS_ANY_ENGINE 1
#endif

#ifdef RELAYCHAT_ASR_HAS_ANY_ENGINE
#if defined(_WIN32)
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
static SRWLOCK g_rc_asr_lock = SRWLOCK_INIT;
static void rc_asr_lock(void) { AcquireSRWLockExclusive(&g_rc_asr_lock); }
static void rc_asr_unlock(void) { ReleaseSRWLockExclusive(&g_rc_asr_lock); }
#else
#include <pthread.h>
static pthread_mutex_t g_rc_asr_lock = PTHREAD_MUTEX_INITIALIZER;
static void rc_asr_lock(void) { pthread_mutex_lock(&g_rc_asr_lock); }
static void rc_asr_unlock(void) { pthread_mutex_unlock(&g_rc_asr_lock); }
#endif

static char* rc_asr_strdup(const char* src) {
  if (!src) return NULL;
  size_t len = strlen(src);
  char* copy = (char*)malloc(len + 1);
  if (!copy) return NULL;
  memcpy(copy, src, len + 1);
  return copy;
}

static int rc_asr_str_eq(const char* a, const char* b) {
  if (a == b) return 1;
  if (!a || !b) return 0;
  return strcmp(a, b) == 0;
}
#endif

#if defined(_MSC_VER)
#define RC_ASR_THREAD_LOCAL __declspec(thread)
#else
#define RC_ASR_THREAD_LOCAL _Thread_local
#endif
static RC_ASR_THREAD_LOCAL char g_rc_asr_last_error[512];

static void rc_asr_clear_error(void) { g_rc_asr_last_error[0] = '\0'; }

static void rc_asr_set_error(const char* stage, const char* detail) {
  snprintf(g_rc_asr_last_error, sizeof(g_rc_asr_last_error), "%s%s%s",
           stage ? stage : "error", detail ? ": " : "", detail ? detail : "");
}

#if defined(RELAYCHAT_ASR_WITH_CRISPASR) || defined(RELAYCHAT_ASR_WITH_SHERPA_ONNX)
static const char* rc_asr_normalize_lang_code(
    const char* raw,
    char* out,
    size_t out_size,
    const char* fallback) {
  if (!raw || !out || out_size < 2) {
    return fallback;
  }
  while (*raw == ' ' || *raw == '\t') {
    raw++;
  }
  if (!raw[0]) {
    return fallback;
  }
  size_t n = 0;
  while (raw[n] && raw[n] != '-' && raw[n] != '_' && raw[n] != ' ' &&
         raw[n] != '\t' && n + 1 < out_size) {
    char c = raw[n];
    if (c >= 'A' && c <= 'Z') {
      c = (char)(c - 'A' + 'a');
    }
    out[n++] = c;
  }
  out[n] = '\0';
  if (n == 0 || strcmp(out, "auto") == 0) {
    return fallback;
  }
  return out;
}
#endif

#ifdef RELAYCHAT_ASR_WITH_CRISPASR
static crispasr_session* g_crispasr_session = NULL;
static char* g_crispasr_path = NULL;
static int32_t g_crispasr_threads = 0;

#if !defined(_WIN32)
#include <dlfcn.h>
#endif

/* Prevent OpenBLAS + ggml OpenMP thread-pool livelock on long recordings. */
static void rc_asr_single_threaded_blas(void) {
  static int done = 0;
  if (done) return;
  done = 1;
  typedef void (*set_threads_fn)(int);
  set_threads_fn set_threads = NULL;
#if defined(_WIN32)
  static const char* const names[] = {"libopenblas.dll", "openblas.dll"};
  for (size_t i = 0; i < sizeof(names) / sizeof(names[0]) && !set_threads; i++) {
    HMODULE module = GetModuleHandleA(names[i]);
    if (module) {
      set_threads =
          (set_threads_fn)(void*)GetProcAddress(module, "openblas_set_num_threads");
    }
  }
#else
  void* self = dlopen(NULL, RTLD_NOW);
  if (self) {
    set_threads = (set_threads_fn)dlsym(self, "openblas_set_num_threads");
    dlclose(self);
  }
  static const char* const names[] = {"libopenblas.so.0", "libopenblas.so",
                                      "libopenblas.0.dylib", "libopenblas.dylib"};
  for (size_t i = 0; i < sizeof(names) / sizeof(names[0]) && !set_threads; i++) {
    void* handle = dlopen(names[i], RTLD_NOW | RTLD_NOLOAD);
    if (handle) {
      set_threads = (set_threads_fn)dlsym(handle, "openblas_set_num_threads");
      dlclose(handle);
    }
  }
#endif
  if (set_threads) set_threads(1);
}

typedef struct {
  char* data;
  size_t len;
  size_t cap;
} rc_asr_strbuf;

static int rc_asr_strbuf_append(rc_asr_strbuf* sb, const char* src, size_t n) {
  if (!sb || !src || n == 0) return 1;
  if (sb->len + n + 1 < sb->len) return 0;
  if (sb->len + n + 1 > sb->cap) {
    size_t next_cap = sb->cap == 0 ? 256 : sb->cap * 2;
    while (next_cap < sb->len + n + 1) {
      if (next_cap > (size_t)64 * 1024 * 1024) return 0;
      next_cap *= 2;
    }
    char* grown = (char*)realloc(sb->data, next_cap);
    if (!grown) return 0;
    sb->data = grown;
    sb->cap = next_cap;
  }
  memcpy(sb->data + sb->len, src, n);
  sb->len += n;
  sb->data[sb->len] = '\0';
  return 1;
}

static int rc_asr_resample_linear(
    const float* in_pcm,
    int32_t in_len,
    int32_t in_rate,
    int32_t out_rate,
    float** out_pcm,
    int32_t* out_len) {
  if (!in_pcm || in_len <= 0 || in_rate <= 0 || out_rate <= 0 ||
      !out_pcm || !out_len) {
    return -1;
  }
  int64_t computed = ((int64_t)in_len * (int64_t)out_rate + (in_rate / 2)) /
                     (int64_t)in_rate;
  if (computed <= 0 || computed > (int64_t)INT32_MAX / 2) {
    return -1;
  }
  int32_t target_len = (int32_t)computed;
  float* buf = (float*)malloc((size_t)target_len * sizeof(float));
  if (!buf) return -1;
  if (in_len == 1 || target_len == 1) {
    for (int32_t i = 0; i < target_len; i++) buf[i] = in_pcm[0];
  } else {
    double ratio = (double)in_rate / (double)out_rate;
    for (int32_t i = 0; i < target_len; i++) {
      double pos = (double)i * ratio;
      int32_t idx = (int32_t)pos;
      if (idx < 0) idx = 0;
      if (idx >= in_len - 1) {
        buf[i] = in_pcm[in_len - 1];
      } else {
        double frac = pos - (double)idx;
        buf[i] = (float)((double)in_pcm[idx] * (1.0 - frac) +
                         (double)in_pcm[idx + 1] * frac);
      }
    }
  }
  *out_pcm = buf;
  *out_len = target_len;
  return 0;
}
#endif /* RELAYCHAT_ASR_WITH_CRISPASR */

#ifdef RELAYCHAT_ASR_WITH_SHERPA_ONNX
static const SherpaOnnxOfflineRecognizer* g_sherpa_rec = NULL;
static char* g_sherpa_dir = NULL;
static char* g_sherpa_lang = NULL;

static char rc_ascii_lower(char c) {
  return (c >= 'A' && c <= 'Z') ? (char)(c - 'A' + 'a') : c;
}

static int rc_strcasestr(const char* haystack, const char* needle) {
  if (!haystack || !needle || !needle[0]) return 0;
  size_t nlen = strlen(needle);
  for (const char* p = haystack; *p; p++) {
    size_t i = 0;
    while (i < nlen && p[i] &&
           rc_ascii_lower(p[i]) == rc_ascii_lower(needle[i])) {
      i++;
    }
    if (i == nlen) return 1;
  }
  return 0;
}

static int rc_starts_with_ci(const char* s, const char* prefix) {
  if (!s || !prefix) return 0;
  while (*prefix) {
    if (!*s || rc_ascii_lower(*s) != rc_ascii_lower(*prefix)) return 0;
    s++;
    prefix++;
  }
  return 1;
}

static int rc_ends_with_ci(const char* s, const char* suffix) {
  if (!s || !suffix) return 0;
  size_t slen = strlen(s);
  size_t flen = strlen(suffix);
  if (flen > slen) return 0;
  return rc_starts_with_ci(s + (slen - flen), suffix);
}

static int rc_join_path(char* out, size_t out_size, const char* dir, const char* name) {
  if (!out || out_size < 2 || !dir || !name || !name[0]) return 0;
  size_t dlen = strlen(dir);
  while (dlen > 1 && (dir[dlen - 1] == '/' || dir[dlen - 1] == '\\')) dlen--;
  int n = snprintf(out, out_size, "%.*s/%s", (int)dlen, dir, name);
  return (n > 0 && (size_t)n < out_size);
}

static int rc_path_is_dir(const char* path) {
  if (!path || !path[0]) return 0;
#if defined(_WIN32)
  int wlen = MultiByteToWideChar(CP_UTF8, 0, path, -1, NULL, 0);
  if (wlen <= 0) return 0;
  wchar_t* wpath = (wchar_t*)malloc((size_t)wlen * sizeof(wchar_t));
  if (!wpath) return 0;
  int ok = 0;
  if (MultiByteToWideChar(CP_UTF8, 0, path, -1, wpath, wlen) > 0) {
    DWORD attrs = GetFileAttributesW(wpath);
    if (attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY)) ok = 1;
  }
  free(wpath);
  return ok;
#else
  struct stat st;
  return (stat(path, &st) == 0 && S_ISDIR(st.st_mode));
#endif
}

static int rc_path_is_file(const char* path) {
  if (!path || !path[0]) return 0;
#if defined(_WIN32)
  int wlen = MultiByteToWideChar(CP_UTF8, 0, path, -1, NULL, 0);
  if (wlen <= 0) return 0;
  wchar_t* wpath = (wchar_t*)malloc((size_t)wlen * sizeof(wchar_t));
  if (!wpath) return 0;
  int ok = 0;
  if (MultiByteToWideChar(CP_UTF8, 0, path, -1, wpath, wlen) > 0) {
    DWORD attrs = GetFileAttributesW(wpath);
    if (attrs != INVALID_FILE_ATTRIBUTES && !(attrs & FILE_ATTRIBUTE_DIRECTORY)) ok = 1;
  }
  free(wpath);
  return ok;
#else
  struct stat st;
  return (stat(path, &st) == 0 && S_ISREG(st.st_mode));
#endif
}

typedef struct {
  char resolved_dir[2048];
  char tokens[2048];
  char single_model[2048];
  int tokens_rank;
  int single_is_int8;
  int onnx_count;
  int unsupported_layout;
} rc_sherpa_files;

static int rc_sherpa_is_aux_onnx(const char* name) {
  return rc_strcasestr(name, "silero_vad") ||
         rc_strcasestr(name, "ten-vad") ||
         rc_strcasestr(name, "ten_vad");
}

static int rc_paths_equal(const char* a, const char* b) {
  if (!a || !b) return 0;
  while (*a && *b) {
    unsigned char ca = (unsigned char)*a++;
    unsigned char cb = (unsigned char)*b++;
#if defined(_WIN32)
    if (ca == '\\') ca = '/';
    if (cb == '\\') cb = '/';
    if (tolower(ca) != tolower(cb)) return 0;
#else
    if (ca != cb) return 0;
#endif
  }
  return *a == '\0' && *b == '\0';
}

static void rc_sherpa_consider_file(
    rc_sherpa_files* out,
    const char* dir,
    const char* name,
    const char* preferred_file) {
  if (!name || !name[0] || name[0] == '.') return;
  char full[2048];
  if (!rc_join_path(full, sizeof(full), dir, name)) return;

  if (rc_ends_with_ci(name, ".txt")) {
    int rank = 0;
    if (rc_starts_with_ci(name, "tokens.txt") && strlen(name) == 10) {
      rank = 2;
    } else if (rc_strcasestr(name, "tokens")) {
      rank = 1;
    }
    if (rank > out->tokens_rank) {
      snprintf(out->tokens, sizeof(out->tokens), "%s", full);
      out->tokens_rank = rank;
    }
    return;
  }

  if (!rc_ends_with_ci(name, ".onnx")) return;
  if (rc_sherpa_is_aux_onnx(name)) return;

  out->onnx_count++;
  if (rc_starts_with_ci(name, "encoder") ||
      rc_starts_with_ci(name, "decoder") ||
      rc_starts_with_ci(name, "joiner") ||
      rc_strcasestr(name, "nemo128") ||
      rc_strcasestr(name, "-model.")) {
    out->unsupported_layout = 1;
    return;
  }
  int is_int8 = rc_strcasestr(name, ".int8.onnx") ||
                rc_strcasestr(name, "-int8.onnx") ||
                rc_strcasestr(name, "_int8.onnx");
  int is_preferred = (preferred_file && preferred_file[0] &&
                      rc_paths_equal(preferred_file, full));
  if (!out->single_model[0] || is_preferred ||
      (is_int8 && !out->single_is_int8)) {
    snprintf(out->single_model, sizeof(out->single_model), "%s", full);
    out->single_is_int8 = is_int8;
  }
}

static int rc_sherpa_scan_one_dir(
    const char* dir,
    const char* preferred_file,
    rc_sherpa_files* out,
    char* single_subdir,
    size_t single_subdir_size,
    int* subdir_count) {
  memset(out, 0, sizeof(*out));
  snprintf(out->resolved_dir, sizeof(out->resolved_dir), "%s", dir);
  if (single_subdir && single_subdir_size > 0) single_subdir[0] = '\0';
  if (subdir_count) *subdir_count = 0;

#if defined(_WIN32)
  char pattern[2064];
  size_t dlen = strlen(dir);
  while (dlen > 1 && (dir[dlen - 1] == '/' || dir[dlen - 1] == '\\')) dlen--;
  int plen = snprintf(pattern, sizeof(pattern), "%.*s\\*", (int)dlen, dir);
  if (plen <= 0 || (size_t)plen >= sizeof(pattern)) return 0;

  int wlen = MultiByteToWideChar(CP_UTF8, 0, pattern, -1, NULL, 0);
  if (wlen <= 0) return 0;
  wchar_t* wpat = (wchar_t*)malloc((size_t)wlen * sizeof(wchar_t));
  if (!wpat) return 0;
  if (MultiByteToWideChar(CP_UTF8, 0, pattern, -1, wpat, wlen) <= 0) {
    free(wpat);
    return 0;
  }
  WIN32_FIND_DATAW fd;
  HANDLE h = FindFirstFileW(wpat, &fd);
  free(wpat);
  if (h == INVALID_HANDLE_VALUE) return 0;
  do {
    char name[1024];
    int ulen = WideCharToMultiByte(
        CP_UTF8, 0, fd.cFileName, -1, name, (int)sizeof(name), NULL, NULL);
    if (ulen <= 0 || name[0] == '.') continue;
    if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) {
      if (subdir_count) {
        (*subdir_count)++;
        if (*subdir_count == 1 && single_subdir) {
          rc_join_path(single_subdir, single_subdir_size, dir, name);
        }
      }
    } else {
      rc_sherpa_consider_file(out, dir, name, preferred_file);
    }
  } while (FindNextFileW(h, &fd));
  FindClose(h);
  return 1;
#else
  DIR* dp = opendir(dir);
  if (!dp) return 0;
  struct dirent* ent;
  while ((ent = readdir(dp)) != NULL) {
    const char* name = ent->d_name;
    if (!name || !name[0] || name[0] == '.') continue;
    char full[2048];
    if (!rc_join_path(full, sizeof(full), dir, name)) continue;
    if (rc_path_is_dir(full)) {
      if (subdir_count) {
        (*subdir_count)++;
        if (*subdir_count == 1 && single_subdir) {
          snprintf(single_subdir, single_subdir_size, "%s", full);
        }
      }
    } else if (rc_path_is_file(full)) {
      rc_sherpa_consider_file(out, dir, name, preferred_file);
    }
  }
  closedir(dp);
  return 1;
#endif
}

static int rc_sherpa_discover(const char* input_path, rc_sherpa_files* out) {
  if (!input_path || !input_path[0] || !out) return 0;
  char base_dir[2048];
  char preferred_file[2048];
  preferred_file[0] = '\0';

  if (rc_path_is_dir(input_path)) {
    snprintf(base_dir, sizeof(base_dir), "%s", input_path);
  } else if (rc_path_is_file(input_path)) {
    snprintf(preferred_file, sizeof(preferred_file), "%s", input_path);
    const char* slash = strrchr(input_path, '/');
    const char* bslash = strrchr(input_path, '\\');
    const char* sep = (bslash && (!slash || bslash > slash)) ? bslash : slash;
    if (!sep || sep == input_path) return 0;
    size_t dlen = (size_t)(sep - input_path);
    if (dlen >= sizeof(base_dir)) return 0;
    memcpy(base_dir, input_path, dlen);
    base_dir[dlen] = '\0';
  } else {
    return 0;
  }

  char cur_dir[2048];
  snprintf(cur_dir, sizeof(cur_dir), "%s", base_dir);
  for (int depth = 0; depth < 3; depth++) {
    char sub[2048];
    int subdir_count = 0;
    if (!rc_sherpa_scan_one_dir(
            cur_dir, preferred_file, out, sub, sizeof(sub), &subdir_count)) {
      return 0;
    }
    if (out->onnx_count > 0) {
      return out->tokens[0] != '\0';
    }
    if (subdir_count == 1 && sub[0]) {
      snprintf(cur_dir, sizeof(cur_dir), "%s", sub);
    } else {
      break;
    }
  }
  return 0;
}

static rc_sherpa_files g_sherpa_files;
static SherpaOnnxOfflineRecognizerConfig g_sherpa_cfg;
static char g_sherpa_cfg_lang[16];
static int g_sherpa_family = 0;
static int g_sherpa_threads = 0;

enum {
  RC_SHERPA_SENSEVOICE = 1,
  RC_SHERPA_CTC = 2
};

static const char* rc_sherpa_lang_for(int family, const char* lang) {
  static const char* const sensevoice[] = {"zh", "en", "ja", "ko", "yue", NULL};
  if (family != RC_SHERPA_SENSEVOICE || !lang) return "";
  for (const char* const* l = sensevoice; *l; ++l) {
    if (rc_asr_str_eq(lang, *l)) return lang;
  }
  return "";
}

static void rc_sherpa_apply_lang(int family, const char* lang) {
  snprintf(g_sherpa_cfg_lang, sizeof(g_sherpa_cfg_lang), "%s",
           rc_sherpa_lang_for(family, lang));
  if (family == RC_SHERPA_SENSEVOICE) {
    g_sherpa_cfg.model_config.sense_voice.language = g_sherpa_cfg_lang;
  }
}
#endif /* RELAYCHAT_ASR_WITH_SHERPA_ONNX */

RELAYCHAT_ASR_EXPORT int32_t relaychat_asr_capabilities(void) {
  int32_t caps = 0;
#ifdef RELAYCHAT_ASR_WITH_SHERPA_ONNX
  caps |= RELAYCHAT_ASR_CAP_SHERPA;
#endif
#ifdef RELAYCHAT_ASR_WITH_CRISPASR
  caps |= RELAYCHAT_ASR_CAP_CRISPASR;
#endif
  return caps;
}

RELAYCHAT_ASR_EXPORT void relaychat_asr_release_cached_models(void) {
#ifdef RELAYCHAT_ASR_HAS_ANY_ENGINE
  rc_asr_lock();
#ifdef RELAYCHAT_ASR_WITH_CRISPASR
  if (g_crispasr_session) {
    crispasr_session_close(g_crispasr_session);
    g_crispasr_session = NULL;
  }
  free(g_crispasr_path);
  g_crispasr_path = NULL;
  g_crispasr_threads = 0;
#endif
#ifdef RELAYCHAT_ASR_WITH_SHERPA_ONNX
  if (g_sherpa_rec) {
    SherpaOnnxDestroyOfflineRecognizer(g_sherpa_rec);
    g_sherpa_rec = NULL;
  }
  free(g_sherpa_dir);
  g_sherpa_dir = NULL;
  free(g_sherpa_lang);
  g_sherpa_lang = NULL;
  g_sherpa_threads = 0;
#endif
  rc_asr_unlock();
#endif
}

RELAYCHAT_ASR_EXPORT void relaychat_asr_free_string(char* ptr) {
  if (ptr != NULL) free(ptr);
}

RELAYCHAT_ASR_EXPORT const char* relaychat_asr_last_error(void) {
  return g_rc_asr_last_error;
}

RELAYCHAT_ASR_EXPORT char* relaychat_crispasr_transcribe_pcm16(
    const char* model_path,
    const float* pcm_float,
    int32_t sample_count,
    int32_t sample_rate,
    const char* language,
    int32_t threads) {
  rc_asr_clear_error();
#ifdef RELAYCHAT_ASR_WITH_CRISPASR
  if (!model_path || !model_path[0] || !pcm_float || sample_count <= 0) {
    rc_asr_set_error("invalid argument", "empty model path or audio");
    return NULL;
  }
  if (sample_rate <= 0 || sample_rate > 192000) sample_rate = 16000;
  int n_threads = (threads > 0 && threads <= 32) ? threads : 4;
  const float* audio_ptr = pcm_float;
  int audio_len = sample_count;
  float* resampled = NULL;
  if (sample_rate != 16000) {
    int32_t out_len = 0;
    if (rc_asr_resample_linear(pcm_float, sample_count, sample_rate, 16000,
                               &resampled, &out_len) != 0 ||
        !resampled || out_len <= 0) {
      free(resampled);
      return NULL;
    }
    audio_ptr = resampled;
    audio_len = out_len;
  }

  char lang_buf[16];
  const char* norm_lang =
      rc_asr_normalize_lang_code(language, lang_buf, sizeof(lang_buf), "");

  rc_asr_lock();
  rc_asr_single_threaded_blas();
  if (!g_crispasr_session ||
      !rc_asr_str_eq(g_crispasr_path, model_path) ||
      g_crispasr_threads != n_threads) {
    if (g_crispasr_session) {
      crispasr_session_close(g_crispasr_session);
      g_crispasr_session = NULL;
    }
    free(g_crispasr_path);
    g_crispasr_path = NULL;
    g_crispasr_threads = 0;

    crispasr_session* session = crispasr_session_open(model_path, n_threads);
    if (!session) {
      rc_asr_set_error("crispasr model load failed", model_path);
      rc_asr_unlock();
      free(resampled);
      return NULL;
    }
    char* path_copy = rc_asr_strdup(model_path);
    if (!path_copy) {
      crispasr_session_close(session);
      rc_asr_unlock();
      free(resampled);
      return NULL;
    }
    g_crispasr_session = session;
    g_crispasr_path = path_copy;
    g_crispasr_threads = n_threads;
  }

  crispasr_session_result* res = NULL;
  if (norm_lang[0]) {
    res = crispasr_session_transcribe_lang(
        g_crispasr_session, audio_ptr, audio_len, norm_lang);
  } else {
    res = crispasr_session_transcribe(g_crispasr_session, audio_ptr, audio_len);
  }
  free(resampled);
  if (!res) {
    rc_asr_set_error("crispasr transcription failed", NULL);
    rc_asr_unlock();
    return NULL;
  }

  int n_segments = crispasr_session_result_n_segments(res);
  rc_asr_strbuf sb = {NULL, 0, 0};
  for (int i = 0; i < n_segments; i++) {
    const char* seg = crispasr_session_result_segment_text(res, i);
    if (seg && seg[0]) {
      if (sb.len > 0 && sb.data[sb.len - 1] != ' ' && seg[0] != ' ') {
        if (!rc_asr_strbuf_append(&sb, " ", 1)) {
          free(sb.data);
          crispasr_session_result_free(res);
          rc_asr_unlock();
          return NULL;
        }
      }
      if (!rc_asr_strbuf_append(&sb, seg, strlen(seg))) {
        free(sb.data);
        crispasr_session_result_free(res);
        rc_asr_unlock();
        return NULL;
      }
    }
  }
  crispasr_session_result_free(res);
  rc_asr_unlock();
  return sb.data;
#else
  (void)model_path;
  (void)pcm_float;
  (void)sample_count;
  (void)sample_rate;
  (void)language;
  (void)threads;
  rc_asr_set_error("crispasr backend not compiled into this shim", NULL);
  return NULL;
#endif
}

RELAYCHAT_ASR_EXPORT char* relaychat_sherpa_transcribe_pcm16(
    const char* model_dir,
    const float* pcm_float,
    int32_t sample_count,
    int32_t sample_rate,
    const char* language,
    int32_t threads) {
  rc_asr_clear_error();
#ifdef RELAYCHAT_ASR_WITH_SHERPA_ONNX
  if (!model_dir || !model_dir[0] || !pcm_float || sample_count <= 0) {
    rc_asr_set_error("invalid argument", "empty model path or audio");
    return NULL;
  }
  if (sample_rate <= 0 || sample_rate > 192000) sample_rate = 16000;
  int n_threads = (threads > 0 && threads <= 32) ? threads : 2;
  char lang_buf[16];
  const char* lang_key =
      rc_asr_normalize_lang_code(language, lang_buf, sizeof(lang_buf), "");

  rc_asr_lock();
  if (g_sherpa_rec && rc_asr_str_eq(g_sherpa_dir, model_dir) &&
      g_sherpa_threads == n_threads) {
    const char* want = rc_sherpa_lang_for(g_sherpa_family, lang_key);
    if (!rc_asr_str_eq(g_sherpa_cfg_lang, want)) {
      rc_sherpa_apply_lang(g_sherpa_family, lang_key);
      SherpaOnnxOfflineRecognizerSetConfig(g_sherpa_rec, &g_sherpa_cfg);
    }
  } else {
    if (g_sherpa_rec) {
      SherpaOnnxDestroyOfflineRecognizer(g_sherpa_rec);
      g_sherpa_rec = NULL;
    }
    free(g_sherpa_dir);
    g_sherpa_dir = NULL;
    free(g_sherpa_lang);
    g_sherpa_lang = NULL;

    memset(&g_sherpa_files, 0, sizeof(g_sherpa_files));
    rc_sherpa_files* files = &g_sherpa_files;
    if (!rc_sherpa_discover(model_dir, files)) {
      rc_asr_set_error("sherpa model files not found (need *.onnx + tokens.txt)", model_dir);
      rc_asr_unlock();
      return NULL;
    }
    if (files->unsupported_layout || !files->single_model[0]) {
      rc_asr_set_error(
          "unsupported speech model: relaychat_sherpa runs SenseVoice and "
          "single-file NeMo CTC sherpa-onnx exports only",
          files->resolved_dir);
      rc_asr_unlock();
      return NULL;
    }

    SherpaOnnxOfflineRecognizerConfig* cfg = &g_sherpa_cfg;
    memset(cfg, 0, sizeof(*cfg));
    cfg->feat_config.sample_rate = 16000;
    cfg->feat_config.feature_dim = 80;
    cfg->model_config.tokens = files->tokens;
    cfg->model_config.num_threads = n_threads;
    cfg->model_config.provider = "cpu";
    cfg->model_config.debug = 0;

    int family;
    if (rc_strcasestr(files->resolved_dir, "sensevoice") ||
        rc_strcasestr(files->resolved_dir, "sense-voice") ||
        rc_strcasestr(files->resolved_dir, "sense_voice") ||
        rc_strcasestr(files->single_model, "sensevoice") ||
        rc_strcasestr(files->single_model, "sense-voice") ||
        rc_strcasestr(files->single_model, "sense_voice")) {
      cfg->model_config.sense_voice.model = files->single_model;
      cfg->model_config.sense_voice.use_itn = 1;
      family = RC_SHERPA_SENSEVOICE;
    } else {
      cfg->model_config.nemo_ctc.model = files->single_model;
      cfg->decoding_method = "greedy_search";
      family = RC_SHERPA_CTC;
    }
    rc_sherpa_apply_lang(family, lang_key);

    const SherpaOnnxOfflineRecognizer* rec = SherpaOnnxCreateOfflineRecognizer(cfg);
    if (!rec) {
      rc_asr_set_error("sherpa recognizer creation failed", files->resolved_dir);
      rc_asr_unlock();
      return NULL;
    }
    char* dir_copy = rc_asr_strdup(model_dir);
    char* lang_copy = rc_asr_strdup(lang_key);
    if (!dir_copy || !lang_copy) {
      free(dir_copy);
      free(lang_copy);
      SherpaOnnxDestroyOfflineRecognizer(rec);
      rc_asr_unlock();
      return NULL;
    }
    g_sherpa_rec = rec;
    g_sherpa_dir = dir_copy;
    g_sherpa_lang = lang_copy;
    g_sherpa_family = family;
    g_sherpa_threads = n_threads;
  }

  const SherpaOnnxOfflineStream* stream = SherpaOnnxCreateOfflineStream(g_sherpa_rec);
  if (!stream) {
    rc_asr_unlock();
    return NULL;
  }
  SherpaOnnxAcceptWaveformOffline(stream, sample_rate, pcm_float, sample_count);
  SherpaOnnxDecodeOfflineStream(g_sherpa_rec, stream);
  const SherpaOnnxOfflineRecognizerResult* res =
      SherpaOnnxGetOfflineStreamResult(stream);
  char* out = NULL;
  if (res && res->text) {
    out = rc_asr_strdup(res->text);
  }
  if (res) SherpaOnnxDestroyOfflineRecognizerResult(res);
  SherpaOnnxDestroyOfflineStream(stream);
  rc_asr_unlock();
  return out;
#else
  (void)model_dir;
  (void)pcm_float;
  (void)sample_count;
  (void)sample_rate;
  (void)language;
  (void)threads;
  rc_asr_set_error("sherpa-onnx backend not compiled into this shim", NULL);
  return NULL;
#endif
}
