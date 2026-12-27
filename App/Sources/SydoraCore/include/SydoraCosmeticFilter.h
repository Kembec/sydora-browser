// Sydora's cosmetic filter: the contract between Sydora's Chromium layer
// (engine/chromium/sydora/cosmetic_filter.mm) and the app, which registers
// one with +[OACEngine setCosmeticFilter:]. It hides what a blocked ad leaves
// behind, in every frame of every page Sydora shows, private windows
// included.
//
// The engine runs the app's scripts in an isolated world: they see the
// page's DOM, the page sees neither them nor their variables. The scripts
// are the app's own, fixed at build time; text from a filter list only ever
// reaches them as JSON data (sydora/privacy-ffi/src/cosmetic.rs).
//
//   a document commits  -> document_script, run at once
//   elements appear     -> report_script, whose value (null: nothing new)
//                          goes as JSON to report; what that returns is run
//
// Plain C on purpose, like SydoraRequestFilter.h.
#ifndef SYDORA_COSMETIC_FILTER_H_
#define SYDORA_COSMETIC_FILTER_H_

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct SydoraDocument {
  uint32_t struct_size;  // sizeof(SydoraDocument) as the engine was built
  // NUL-terminated UTF-8, valid only during the call. `url` is an http(s)
  // address: a frame without one (about:blank, srcdoc) has its origin's.
  const char* url;
  const char* top_frame_origin;  // the page the user sees; "" when opaque
  uint8_t off_the_record;        // 1 for a private window's profile
} SydoraDocument;

// Takes a script the filter returns: UTF-8, `length` bytes, copied before it
// returns. A filter calls it at most once, and not at all for "no script".
typedef void (*SydoraScriptSink)(void* context, const char* script, size_t length);

typedef struct SydoraCosmeticFilter {
  uint32_t struct_size;  // sizeof(SydoraCosmeticFilter) as the app was built
  // Called on the main thread when a document commits: must not block, and
  // should answer within the budget in sydora/docs/PRIVACY-ENGINE.md.
  void (*document_script)(const SydoraDocument* document, SydoraScriptSink sink, void* context);
  // NUL-terminated UTF-8, never changes, lives as long as the process.
  const char* report_script;
  // Called on a background sequence, possibly several at once. `report` is
  // JSON a renderer sent: untrusted input.
  void (*report)(const SydoraDocument* document, const char* report, SydoraScriptSink sink, void* context);
} SydoraCosmeticFilter;

#ifdef __cplusplus
}  // extern "C"
#endif

#endif  // SYDORA_COSMETIC_FILTER_H_
