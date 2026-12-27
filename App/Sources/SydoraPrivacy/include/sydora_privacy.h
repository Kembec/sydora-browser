// The Sydora Privacy Engine as the app sees it: the C
// interface of sydora/privacy-ffi (Rust, over Brave's adblock-rust), built
// into the app's Rust library by sydora/scripts/build-rust.sh. Kept in step with
// sydora/privacy-ffi/src/lib.rs (its tests use the same numbers).
// The request filter itself is sydora_privacy_filter, handed to the engine
// with +[OACEngine setRequestFilter:] (SydoraRequestFilter.h).
#ifndef SYDORA_PRIVACY_H_
#define SYDORA_PRIVACY_H_

#include <stdint.h>

#include "SydoraCosmeticFilter.h"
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

// The SydoraCosmeticFilter for +[OACEngine setCosmeticFilter:]; valid
// forever.
const SydoraCosmeticFilter* sydora_privacy_cosmetic_filter(void);

// Loads the lists the manifest at `lists_json` describes (each pinned by
// size and SHA-256) and makes them active; `cache` (may be NULL) keeps the
// compiled engine between launches. Up to ~0.1 s on a cache miss: call it
// off the main thread. A failure keeps the engine that was active.
int32_t sydora_privacy_load(const char* lists_json, const char* cache);

void sydora_privacy_set_enabled(int32_t enabled);

// Makes `hosts` (separated by newlines) the sites, with their subdomains,
// the filter leaves alone, instead of the previous ones. Returns how many
// were refused (not a host name), or -1 when `hosts` isn't text.
int32_t sydora_privacy_set_site_exceptions(const char* hosts);

// Requests blocked on the pages of `host` since the app started or the
// counts were cleared; a private window's are counted apart. Memory only.
uint64_t sydora_privacy_site_blocked(const char* host, int32_t off_the_record);

// Forgets those counts, or only the private windows'.
void sydora_privacy_clear_site_counts(int32_t only_off_the_record);

// 0, or -1 for a NULL `out`.
int32_t sydora_privacy_stats(SydoraPrivacyStats* out);

void sydora_privacy_reset(void);

#ifdef __cplusplus
}  // extern "C"
#endif

#endif  // SYDORA_PRIVACY_H_
