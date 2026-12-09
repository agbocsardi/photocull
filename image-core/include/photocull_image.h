// photocull_image.h — the C ABI of image-core (docs/IMAGE-PIPELINE.md §4).
// Hand-written and committed; it must match src/ffi.rs exactly.
// Every function is thread-safe. Inputs are bytes, never paths.
#ifndef PHOTOCULL_IMAGE_H
#define PHOTOCULL_IMAGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Status codes returned by every fallible call.
enum {
    PC_OK = 0,
    PC_INVALID_ARGUMENT = 1,   // null pointer, bad edit values, zero sizes
    PC_DECODE_FAILED = 2,      // not a decodable JPEG (or no usable embedded JPEG in a RAW)
    PC_UNSUPPORTED = 3,        // valid file, but a kind the core does not handle
    PC_TOO_LARGE = 4,          // over PC_MAX_PIXELS or the 65535 px JPEG limit
    PC_INTERNAL = 5,           // caught panic or encoder failure
};

// Decoded-pixel ceiling, counted after DCT scaling (a 24 MP photo is far below it).
#define PC_MAX_PIXELS 150000000u

// Bytes owned by the core. Release with pc_free.
typedef struct {
    uint8_t *ptr;
    size_t len;
} PcBuf;

// Facts about a JPEG (or a RAW's embedded preview).
typedef struct {
    uint32_t width;          // stored (coded) width, before EXIF orientation
    uint32_t height;         // stored (coded) height
    uint32_t oriented_width; // width after EXIF orientation (swapped for 5...8)
    uint32_t oriented_height;
    uint8_t orientation;     // EXIF 1...8, 1 when absent or invalid
    uint8_t has_icc;         // 1 when an ICC profile is embedded
    uint8_t is_raw;          // 1 when the bytes were a RAW and this describes its embedded JPEG
    uint8_t reserved;
} PcProbe;

// One edit, in the same terms as the session sidecar.
// Order applied: EXIF orientation -> quarter_turns -> tilt -> crop.
typedef struct {
    int32_t quarter_turns;   // any integer, normalised mod 4; 1 = 90 degrees clockwise on screen
    double tilt_degrees;     // positive = clockwise on screen, |tilt| <= 45 (the slider's ends); rotate-to-fill (cover scale)
    uint8_t has_crop;        // 0 = full frame
    double crop_x, crop_y, crop_w, crop_h; // normalised 0...1, origin top-left, in the turned+tilted frame
} PcEdit;

// Version of the rendered output: bump whenever pixels or bytes of a preview or
// render can change. Swift folds it into PreviewStore.formatVersion and the
// edit fingerprint so caches regenerate.
uint32_t pc_render_version(void);

// Static English message for a status code. Never NULL.
const char *pc_status_message(int32_t status);

int32_t pc_probe(const uint8_t *bytes, size_t len, PcProbe *out);

// Portable EXIF summary as compact UTF-8 JSON: a stable key order, absent
// fields omitted, and `is_raw` always present. Works for a JPEG and for the
// TIFF-based RAW containers (DNG/NEF/ARW/PEF/CR2/RW2/ORF) and RAF; a CR3
// gives an empty summary (its vendor boxes are not parsed). An image with no
// EXIF gives a summary with only the fields the core does know. Free the
// buffer with pc_free. Returns PC_UNSUPPORTED for anything else.
//
// Keys: make, model, lens_model, iso, exposure_time ("1/250"),
// exposure_time_seconds, f_number, focal_length_mm, date_time_original
// ("YYYY-MM-DDTHH:MM:SS[+HH:MM]"), orientation (1...8), pixel_width,
// pixel_height (oriented), is_raw.
int32_t pc_exif_json(const uint8_t *bytes, size_t len, PcBuf *out);

// Remote-cull preview: EXIF orientation applied, long edge <= max_edge (never
// upscaled), converted to sRGB, written as a baseline JPEG at the core's preview
// quality with no metadata segments. Accepts a JPEG, or a RAW with an embedded JPEG.
int32_t pc_preview(const uint8_t *bytes, size_t len, uint32_t max_edge, PcBuf *out);

// Full-resolution edited export of a JPEG at the core's export quality.
// Keeps the source ICC profile byte for byte, and carries the source EXIF only
// when it can be made truthful: Orientation set to 1, ImageWidth/ImageLength
// (IFD0 0x0100/0x0101) and PixelXDimension/PixelYDimension (EXIF IFD
// 0xA002/0xA003) rewritten to the output size, and IFD1 (the embedded thumbnail)
// unlinked with the bytes it referenced zeroed. The whole EXIF is dropped when a
// tag cannot be rewritten (a size or orientation that lies is worse than none).
// An identity edit is still re-encoded (callers that want a byte copy for an
// identity edit do that themselves). A RAW input returns PC_UNSUPPORTED; the
// caller keeps its own path.
int32_t pc_render(const uint8_t *bytes, size_t len, const PcEdit *edit, PcBuf *out);

// The same edit geometry on already-decoded, already-oriented RGBA8 pixels
// (the Mac editor's display-resolution preview). `stride` is bytes per row.
// Output is tightly packed RGBA8 (stride = out_width * 4) in `out`.
int32_t pc_render_rgba(const uint8_t *pixels, uint32_t width, uint32_t height, size_t stride,
                       const PcEdit *edit, PcBuf *out, uint32_t *out_width, uint32_t *out_height);

// Scale that keeps a width x height canvas covered when rotated by degrees.
double pc_cover_scale(double width, double height, double degrees);

// Normalised crop -> integer pixel rect {x, y, w, h} in a width x height image,
// with ImagePipeline.crop's rounding (floor origin, round size, clamp, >= 1 px).
int32_t pc_crop_rect(uint32_t width, uint32_t height, double x, double y, double w, double h,
                     uint32_t out_rect[4]);

void pc_free(PcBuf buf);

#ifdef __cplusplus
}
#endif

#endif
