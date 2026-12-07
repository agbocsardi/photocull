// This target exists only to publish image-core's C header as a module and to
// link the Rust staticlib (docs/IMAGE-PIPELINE.md §4). SwiftPM refuses a C
// target with no sources, so this one source just includes the header; the
// implementation is libphotocull_image.a, built by scripts/build-image-core.sh.
#include <stddef.h>
#include "photocull_image.h"

_Static_assert(sizeof(PcProbe) == 20, "PcProbe ABI size mismatch with Rust");
_Static_assert(sizeof(PcEdit) == 56, "PcEdit ABI size mismatch with Rust");
_Static_assert(offsetof(PcEdit, crop_x) == 24, "PcEdit.crop_x ABI offset mismatch with Rust");
