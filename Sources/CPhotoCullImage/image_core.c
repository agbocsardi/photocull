// This target exists only to publish image-core's C header as a module and to
// link the Rust staticlib (docs/IMAGE-PIPELINE.md §4). SwiftPM refuses a C
// target with no sources, so this one source just includes the header; the
// implementation is libphotocull_image.a, built by scripts/build-image-core.sh.
#include "photocull_image.h"
