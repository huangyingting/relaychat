#ifndef RELAYCHAT_MOCK_CRISPASR_SESSION_H
#define RELAYCHAT_MOCK_CRISPASR_SESSION_H

typedef struct crispasr_session crispasr_session;
typedef struct crispasr_session_result crispasr_session_result;

crispasr_session* crispasr_session_open(const char* model_path, int n_threads);
void crispasr_session_close(crispasr_session* session);
crispasr_session_result* crispasr_session_transcribe(
    crispasr_session* session,
    const float* pcm,
    int n_samples);
crispasr_session_result* crispasr_session_transcribe_lang(
    crispasr_session* session,
    const float* pcm,
    int n_samples,
    const char* lang);
int crispasr_session_result_n_segments(const crispasr_session_result* res);
const char* crispasr_session_result_segment_text(
    const crispasr_session_result* res,
    int index);
void crispasr_session_result_free(crispasr_session_result* res);

#endif
