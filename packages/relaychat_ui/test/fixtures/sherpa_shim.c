#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static char *model_dir;

static void record(char event) {
  FILE *log = fopen(TEST_LOG_PATH, "a");
  if (log) {
    fputc(event, log);
    fclose(log);
  }
}

/* RELAYCHAT_ASR_CAP_SHERPA = 1 << 1 = 2 */
int32_t relaychat_asr_capabilities(void) { return 2; }

char *relaychat_sherpa_transcribe_pcm16(const char *path, const float *pcm,
                                        int32_t count, int32_t rate,
                                        const char *language, int32_t threads) {
  if (count != 2 || pcm[0] != -1.f || pcm[1] != .5f || rate != 16000 ||
      threads != 2)
    return NULL;
  if (!model_dir) {
    model_dir = strdup(path);
    record('O');
  }
  if (strcmp(language, "yue") == 0) {
    return strdup("早晨你好");
  }
  if (strcmp(language, "") == 0) {
    return strdup("auto fallback ok");
  }
  if (strcmp(language, "zh") == 0) {
    return strdup("你好世界");
  }
  return NULL;
}

void relaychat_asr_free_string(char *text) {
  free(text);
  record('F');
}

void relaychat_asr_release_cached_models(void) {
  if (model_dir) {
    record('R');
    free(model_dir);
    model_dir = NULL;
  }
}
