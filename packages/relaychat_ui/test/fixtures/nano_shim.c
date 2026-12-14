#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static char *model;

static void record(char event) {
  FILE *log = fopen(TEST_LOG_PATH, "a");
  if (log) {
    fputc(event, log);
    fclose(log);
  }
}

int32_t voxbar_shim_capabilities(void) { return 8; }

char *voxbar_crispasr_transcribe_pcm16(const char *path, const float *pcm,
                                      int32_t count, int32_t rate,
                                      const char *language, int32_t threads) {
  if (count != 2 || pcm[0] != -1.f || pcm[1] != .5f || rate != 16000 ||
      strcmp(language, "zh") || threads < 1)
    return NULL;
  if (!model) {
    model = strdup(path);
    record('O');
  }
  return strdup("你好");
}

void voxbar_free_string(char *text) {
  free(text);
  record('F');
}

void voxbar_release_cached_models(void) {
  if (model) {
    record('R');
    free(model);
    model = NULL;
  }
}
