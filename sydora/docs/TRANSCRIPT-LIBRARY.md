# Transcript library

Where Sydora keeps local transcripts, and what it guarantees about them.
The code is the package `sydora/transcripts` (`SydoraTranscripts`):
Foundation, CryptoKit and Security, no AppKit, no engine, no network.
Capture and speech recognition are not part of it; they hand a finished
`TranscriptDraft` to `TranscriptLibrary.save`. The app does not use the
library yet: wiring it to a recognizer and to the UI is separate work.

## What is stored

| Kept | Never kept |
|---|---|
| Opaque session id, text, creation date, language tag, segment and word timing, state (`complete` / `partial`) | Audio, page addresses, credentials, the profile name on disk |

A draft outside the contract is refused, not cleaned: empty text, a
session id that is not opaque (only letters, digits, `_` and `-`), a malformed language tag, timing that is
negative, infinite, reversed or a word outside its segment.

## Guarantees

| Guarantee | How |
|---|---|
| Per profile, like the command bar history ([IDENTITY-ISOLATION.md](IDENTITY-ISOLATION.md)) | One folder per profile, named by a digest of the profile; one key per profile; every read, search, export and delete is scoped to the library's profile |
| Encrypted at rest | AES-GCM per record with a subkey (HKDF) of the profile key; the additional data binds the file to its profile and record id, so a file copied to another profile or renamed does not open |
| Keys protected by the system | `KeychainKeyProvider`: login keychain, as Chromium's Safe Storage key; not synchronizable; account named by digest. The data protection keychain would need an access-group entitlement the app does not have |
| Private windows | Store nothing by default: opening a private scope is refused and no key is made |
| A cut write never corrupts | Stage, flush to the medium (`F_FULLFSYNC`), rename over the final name, flush the folder. At the next open, staged leftovers are discarded; records that were read but do not open are moved to `quarantine/`, never deleted; records that cannot be read right now are skipped and tried again (all counted in `RecoveryReport`, never shown) |
| Full disk | `ENOSPC` / `EDQUOT` → `LibraryError.diskFull`; the half write is removed and the library is unchanged |
| Bounded | `LibraryLimits`: bytes per record, number of records, total bytes |
| Search without a plaintext index | The index lives in memory, rebuilt from the sealed records at open; nothing auxiliary is written, so deleting a record leaves nothing of it |
| Retention and deletion | `delete`, `applyRetention(maxAge:)` (quarantined files too, by their write date), and `eraseAll`: the key first (if that fails, nothing changes), then the files; the library is closed afterwards |
| Backups | The profile's folder is excluded from Time Machine, so a backup never holds the records next to the login keychain that holds their key. A local volume snapshot can still hold both until it expires |
| Export only by choice | `export(_:as:)` needs a non-empty selection of this profile's records; there is no export-all; the profile name is not exported |
| Nothing leaves the Mac | No network API, logger or print in the package (checked by a test); errors carry no text, profile or path (file system errors are reduced to their errno) |
| Off the main thread | `TranscriptLibrary` is an actor with an async initializer: opening (reading and decrypting every record), encoding and disk writes never run on the caller's thread |

Web pages cannot reach the library: it is native code with no bridge to
page scripts. Records are files of the user only (folders 0700, files 0600).

## Verification

| Check | Command |
|---|---|
| Unit tests (roundtrip, search, restart, cut writes, quarantine, full disk, bounds, cross-profile, private windows, contract refusals, no plaintext, retention, erase) | `swift test --package-path sydora/transcripts` |
| Real keychain key roundtrip (opt-in: a throwaway `com.example` item, deleted at the end) | `SYDORA_KEYCHAIN_TEST=1 swift test --package-path sydora/transcripts --filter keychainKeys` |

With only the Command Line Tools (no Xcode), `swift test` needs the
Testing framework's paths: add `-Xswiftc -F -Xswiftc $F -Xlinker -F -Xlinker $F
-Xlinker -rpath -Xlinker $F -Xlinker -rpath -Xlinker $L` with
`F=/Library/Developer/CommandLineTools/Library/Developer/Frameworks` and
`L=/Library/Developer/CommandLineTools/Library/Developer/usr/lib`.

Not covered yet: a real full disk (the test injects the failure at the
write; the errno mapping is tested on its own), and the library inside the
app (a recognizer, the UI, the export save panel).
