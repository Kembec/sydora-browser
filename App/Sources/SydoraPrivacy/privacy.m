// The Sydora Privacy Engine is a Rust static library (sydora/privacy-ffi,
// built by sydora/scripts/build-privacy-engine.sh, linked by Package.swift);
// this target only carries its header (include/sydora_privacy.h). SwiftPM
// needs one source file in a target (Objective-C: the header comes with
// SydoraCore's module, which is Objective-C).
#include "sydora_privacy.h"
