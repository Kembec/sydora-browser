// Sydora's core (sydora/core, Rust), as Swift calls it. Kept by hand next to
// src/ffi.rs; tests/header.rs fails when a function is in only one of them.
#ifndef SYDORA_CORE_H
#define SYDORA_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// UTF-8, not NUL-terminated.
typedef struct SydoraText {
  const uint8_t *_Nullable bytes;
  size_t length;
} SydoraText;

typedef struct SydoraPage {
  SydoraText profile;
  SydoraText url;
  SydoraText title;
  int64_t visits;
  double last_visit;  // seconds since 1970
} SydoraPage;

// Valid, with every text in it, until sydora_pages_free.
typedef struct SydoraPages {
  const SydoraPage *_Nullable pages;
  size_t count;
  void *_Nullable owner;
} SydoraPages;

typedef struct SydoraHistory SydoraHistory;

// Returns at once; History.sqlite is read on a thread of its own, and the
// first question waits for it. Any thread may call any of these.
SydoraHistory *_Nullable sydora_history_open(SydoraText path);
void sydora_history_close(SydoraHistory *_Nullable history);

void sydora_history_record(const SydoraHistory *_Nullable history, SydoraText profile, SydoraText url,
                           SydoraText title, double at);
void sydora_history_set_title(const SydoraHistory *_Nullable history, SydoraText profile, SydoraText url,
                              SydoraText title);

SydoraPages sydora_history_search(const SydoraHistory *_Nullable history, SydoraText query, SydoraText profile,
                                  bool all_profiles, size_t limit);
SydoraPages sydora_history_recent(const SydoraHistory *_Nullable history, SydoraText profile, bool all_profiles,
                                  size_t limit);
// None, or one page: its address, and the completed text as its title.
SydoraPages sydora_history_complete(const SydoraHistory *_Nullable history, SydoraText typed, SydoraText profile);
SydoraPages sydora_history_entry(const SydoraHistory *_Nullable history, SydoraText url, SydoraText profile);
void sydora_pages_free(SydoraPages pages);

// Waits until everything recorded so far is on disk.
void sydora_history_flush(const SydoraHistory *_Nullable history);
// The app changed the file itself (an import): read it again.
void sydora_history_reload(const SydoraHistory *_Nullable history);
// Visits and titles the disk refused for good.
uint64_t sydora_history_lost_writes(const SydoraHistory *_Nullable history);

// What was typed, compared with many texts: true when every word is in the
// text, in any order, whatever the case.
typedef struct SydoraFilter SydoraFilter;
SydoraFilter *_Nullable sydora_filter_new(SydoraText typed);
bool sydora_filter_matches(const SydoraFilter *_Nullable filter, SydoraText text);
void sydora_filter_free(SydoraFilter *_Nullable filter);

#endif
