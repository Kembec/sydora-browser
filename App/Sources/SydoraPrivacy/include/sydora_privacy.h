// The Sydora Privacy Engine as the app sees it: a static library built
// from sydora/privacy-ffi (Rust, over Brave's adblock-rust) by
// sydora/scripts/build-privacy-engine.sh. Kept in step with
// sydora/privacy-ffi/src/lib.rs (its tests use the same numbers).
// The request filter itself is sydora_privacy_filter, handed to the engine
// with +[OACEngine setRequestFilter:] (SydoraRequestFilter.h).
#ifndef SYDORA_PRIVACY_H_
#define SYDORA_PRIVACY_H_

#include <stdint.h>

#include "SydoraRequestFilter.h"

#ifdef __cplusplus
extern "C" {
#endif

// sydora_privacy_load results.
enum {
  kSydoraPrivacyLoadOK = 0,
  kSydoraPrivacyLoadBadArgument = -1,
  kSydoraPrivacyLoadBadManifest = -2,  // lists.json missing or malformed
  kSydoraPrivacyLoadBadList = -3,      // a list missing, too big or wrong size
  kSydoraPrivacyLoadHashMismatch = -4, // a list doesn't match its pinned SHA-256
  kSydoraPrivacyLoadFailed = -5,
};

// SydoraPrivacyStats.state
enum {
  kSydoraPrivacyNoLists = 0,  // nothing loaded yet: requests pass unfiltered
  kSydoraPrivacyProtected = 1,
  kSydoraPrivacyOff = 2,      // turned off by the user
};

typedef struct SydoraPrivacyStats {
  int32_t state;
  uint32_t list_count;
  uint32_t compiled_from_cache;
  uint64_t checked;
  uint64_t blocked;
  uint64_t unfiltered;
} SydoraPrivacyStats;

// The SydoraRequestFilter the engine calls. Thread-safe.
int32_t sydora_privacy_filter(const SydoraFilterRequest* request);

// Loads the lists the manifest at `lists_json` describes (each pinned by
// size and SHA-256) and makes them active; `cache` (may be NULL) keeps the
// compiled engine between launches. Up to ~0.1 s on a cache miss: call it
// off the main thread. A failure keeps the engine that was active.
int32_t sydora_privacy_load(const char* lists_json, const char* cache);

void sydora_privacy_set_enabled(int32_t enabled);

// 0, or -1 when `host` isn't a host name or no lists are loaded.
int32_t sydora_privacy_set_site_exception(const char* host, int32_t enabled);

// 0, or -1 for a NULL `out`.
int32_t sydora_privacy_stats(SydoraPrivacyStats* out);

void sydora_privacy_reset(void);

#ifdef __cplusplus
}  // extern "C"
#endif

#endif  // SYDORA_PRIVACY_H_
