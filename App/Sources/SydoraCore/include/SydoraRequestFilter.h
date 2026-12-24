// Sydora's request filter: the contract between Sydora's Chromium layer
// (engine/chromium/sydora/request_filter.mm) and the app, which registers a
// filter with +[OACEngine setRequestFilter:]. The engine asks the filter
// about every request a page, frame or worker makes, before it reaches the
// network service, in normal and private windows alike. A blocked request
// fails with net::ERR_BLOCKED_BY_CLIENT; nothing is intercepted or
// decrypted (no TLS interception, no proxy).
//
// Plain C on purpose: the app's filter is the Sydora Privacy Engine
// (sydora/privacy-ffi, Rust over Brave's adblock-rust), and the engine
// never links Rust itself.
//
// Asked again for every address an allowed request is redirected to.
//
// Threading: called on background sequences, possibly several at once; only
// a WebSocket is asked about on the main thread, when a page opens one. A filter must be thread-safe,
// must not block, and should answer within the budget in
// sydora/docs/PRIVACY-ENGINE.md (p99 <= 25 us). Any value other than
// kSydoraFilterBlock lets the request through.
#ifndef SYDORA_REQUEST_FILTER_H_
#define SYDORA_REQUEST_FILTER_H_

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// What a request loads, from network::mojom::RequestDestination (mapped in
// request_filter.mm). Stable numbers: they cross the engine/app boundary.
enum {
  kSydoraDestinationOther = 0,
  kSydoraDestinationDocument = 1,     // a top-level page: never blocked
  kSydoraDestinationSubdocument = 2,  // an iframe
  kSydoraDestinationScript = 3,
  kSydoraDestinationStylesheet = 4,
  kSydoraDestinationImage = 5,
  kSydoraDestinationFont = 6,
  kSydoraDestinationMedia = 7,
  kSydoraDestinationXhr = 8,  // fetch() and XMLHttpRequest
  kSydoraDestinationPing = 9,  // sendBeacon, <a ping>, keepalive requests
  kSydoraDestinationWebSocket = 10,
};

enum {
  kSydoraFilterAllow = 0,
  kSydoraFilterBlock = 1,
};

typedef struct SydoraFilterRequest {
  // sizeof(SydoraFilterRequest) as the engine was built: a filter ignores
  // (allows) requests from an engine whose struct is smaller than its own.
  uint32_t struct_size;
  int32_t destination;  // kSydoraDestination*
  // NUL-terminated UTF-8, valid only during the call. `url` is never NULL;
  // the origins are "" when unknown or opaque.
  const char* url;
  const char* top_frame_origin;  // the page the user sees (first party)
  const char* initiator_origin;  // the frame or worker making the request
  uint8_t off_the_record;        // 1 for a private window's profile
} SydoraFilterRequest;

typedef int32_t (*SydoraRequestFilter)(const SydoraFilterRequest* request);

#ifdef __cplusplus
}  // extern "C"
#endif

#endif  // SYDORA_REQUEST_FILTER_H_
