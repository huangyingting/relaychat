#ifndef RELAYCHAT_MOCK_SHERPA_C_API_H
#define RELAYCHAT_MOCK_SHERPA_C_API_H

#include <stdint.h>

typedef struct {
  int32_t sample_rate;
  int32_t feature_dim;
} SherpaOnnxFeatureConfig;

typedef struct {
  const char* model;
  const char* language;
  int32_t use_itn;
} SherpaOnnxOfflineSenseVoiceModelConfig;

typedef struct {
  const char* model;
} SherpaOnnxOfflineNemoEncDecCtcModelConfig;

typedef struct {
  SherpaOnnxOfflineSenseVoiceModelConfig sense_voice;
  SherpaOnnxOfflineNemoEncDecCtcModelConfig nemo_ctc;
  const char* tokens;
  int32_t num_threads;
  int32_t debug;
  const char* provider;
} SherpaOnnxOfflineModelConfig;

typedef struct {
  SherpaOnnxFeatureConfig feat_config;
  SherpaOnnxOfflineModelConfig model_config;
  const char* decoding_method;
} SherpaOnnxOfflineRecognizerConfig;

typedef struct SherpaOnnxOfflineRecognizer SherpaOnnxOfflineRecognizer;
typedef struct SherpaOnnxOfflineStream SherpaOnnxOfflineStream;

typedef struct {
  const char* text;
} SherpaOnnxOfflineRecognizerResult;

const SherpaOnnxOfflineRecognizer* SherpaOnnxCreateOfflineRecognizer(
    const SherpaOnnxOfflineRecognizerConfig* config);
void SherpaOnnxDestroyOfflineRecognizer(const SherpaOnnxOfflineRecognizer* rec);
void SherpaOnnxOfflineRecognizerSetConfig(
    const SherpaOnnxOfflineRecognizer* rec,
    const SherpaOnnxOfflineRecognizerConfig* config);
const SherpaOnnxOfflineStream* SherpaOnnxCreateOfflineStream(
    const SherpaOnnxOfflineRecognizer* rec);
void SherpaOnnxDestroyOfflineStream(const SherpaOnnxOfflineStream* stream);
void SherpaOnnxAcceptWaveformOffline(
    const SherpaOnnxOfflineStream* stream,
    int32_t sample_rate,
    const float* samples,
    int32_t n);
void SherpaOnnxDecodeOfflineStream(
    const SherpaOnnxOfflineRecognizer* rec,
    const SherpaOnnxOfflineStream* stream);
const SherpaOnnxOfflineRecognizerResult* SherpaOnnxGetOfflineStreamResult(
    const SherpaOnnxOfflineStream* stream);
void SherpaOnnxDestroyOfflineRecognizerResult(
    const SherpaOnnxOfflineRecognizerResult* r);

#endif
