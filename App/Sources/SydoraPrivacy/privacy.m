// The Sydora Privacy Engine is Rust (sydora/privacy-ffi, in the library
// sydora/scripts/build-rust.sh builds and Package.swift links);
// this target only carries its header (include/sydora_privacy.h). SwiftPM
// needs one source file in a target (Objective-C: the header comes with
// SydoraCore's module, which is Objective-C).
#include "sydora_privacy.h"
