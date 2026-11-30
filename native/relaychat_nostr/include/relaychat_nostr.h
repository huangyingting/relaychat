#ifndef RELAYCHAT_NOSTR_H
#define RELAYCHAT_NOSTR_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Synchronous UTF-8 JSON request, at most 65536 bytes; call off the UI thread. */
char *relaychat_nostr_request(const uint8_t *data, size_t length);

/* Free each response once, with this function rather than the host allocator. */
void relaychat_nostr_free(char *response);

#ifdef __cplusplus
}
#endif
#endif
