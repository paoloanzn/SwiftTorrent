#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct STSession STSession;
typedef enum { STChecking, STMetadata, STDownloading, STSeeding } STPhase;
typedef struct {
    const char *name, *path, *error;
    int64_t done, total;
    int32_t down, up, peers, known, connecting, candidates;
    int32_t trackerPeers, dhtPeers, retrySeconds;
    float progress;
    STPhase phase;
    bool paused, dirty;
} STStatus;

typedef struct {
    int32_t descriptors, limit, connections, files, rtt;
    bool pressure;
} STNetwork;

// A single owner serializes calls. Errors are NULL on success; copy all
// returned strings and byte spans before the next bridge call.
int32_t st_raise_file_limit(void);
const char *st_open(bool loopback, STSession **result);
void st_close(STSession *s);
const char *st_add(STSession *s, const char *source, const char *path);
const char *st_restore(STSession *s, const void *bytes, size_t count);
const char *st_checkpoint(STSession *s, size_t index, bool flush, const void **bytes, size_t *count);
const char *st_reannounce(STSession *s, size_t index);
const char *st_tune(STSession *s, int32_t upload, int32_t attempts, int32_t queueSeconds);
const char *st_network(STSession *s, STNetwork *out);
const char *st_back_off(STSession *s);
const char *st_pause(STSession *s, size_t index, bool paused);
const char *st_remove(STSession *s, size_t index);
const char *st_refresh(STSession *s);
const char *st_status(STSession *s, size_t index, STStatus *out);
const char *st_port(STSession *s, uint16_t *port);

#ifdef __cplusplus
}
#endif
