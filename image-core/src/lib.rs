//! PhotoCull's portable image core (docs/IMAGE-PIPELINE.md).
//!
//! Bytes in, bytes out. No file-system access and no policy: path safety stays
//! in the Swift callers. Everything here must be deterministic: the same input
//! produces the same output bytes on every host (docs §5). Per-pixel math is
//! integer or fixed-point; trigonometry uses the pure-Rust `libm` crate.

pub mod color;
pub mod exif;
pub mod ffi;
pub mod geometry;
pub mod jpeg;
pub mod raw;
mod orient;

/// Bumped whenever a preview's or a render's bytes can change (docs §5).
pub const RENDER_VERSION: u32 = 1;

/// Preview JPEG quality (docs §8, calibration): q88, 4:2:0, optimized Huffman.
pub const PREVIEW_QUALITY: i32 = 88;
/// Edited export / Immich render quality: q95, 4:2:0, optimized Huffman.
pub const EXPORT_QUALITY: i32 = 95;

/// Decoded-pixel ceiling, mirrored by `PC_MAX_PIXELS` in the header.
pub const MAX_PIXELS: u64 = 150_000_000;

/// Errors, mirrored by the `PC_*` status codes in the header.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Error {
    InvalidArgument = 1,
    DecodeFailed = 2,
    Unsupported = 3,
    TooLarge = 4,
    Internal = 5,
}

pub type Result<T> = std::result::Result<T, Error>;

/// Facts about a JPEG (or a RAW's embedded preview). Mirrors `PcProbe`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Probe {
    pub width: u32,
    pub height: u32,
    pub oriented_width: u32,
    pub oriented_height: u32,
    pub orientation: u8,
    pub has_icc: bool,
    pub is_raw: bool,
}

/// One edit in sidecar terms. Order: EXIF orientation -> quarter turns -> tilt -> crop.
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct Edit {
    pub quarter_turns: i32,
    pub tilt_degrees: f64,
    /// Normalised (x, y, w, h), origin top-left; `None` = full frame.
    pub crop: Option<(f64, f64, f64, f64)>,
}

/// Probe a JPEG or a RAW's embedded JPEG.
pub fn probe(bytes: &[u8]) -> Result<Probe> {
    jpeg::probe(bytes)
}

/// Portable EXIF summary as compact JSON bytes (see `pc_exif_json` in the header).
/// Works for JPEG and the RAW containers `raw.rs` recognises; an image without
/// EXIF (or a CR3) gives a summary with only the fields it does know.
pub fn exif_json(bytes: &[u8]) -> Result<Vec<u8>> {
    exif::exif_summary(bytes).map(|summary| summary.to_json())
}

/// Remote-cull preview JPEG (see `pc_preview` in the header).
pub fn preview(bytes: &[u8], max_edge: u32) -> Result<Vec<u8>> {
    jpeg::preview(bytes, max_edge)
}

/// Full-resolution edited export JPEG (see `pc_render` in the header).
pub fn render(bytes: &[u8], edit: &Edit) -> Result<Vec<u8>> {
    jpeg::render(bytes, edit)
}

/// Edit geometry on oriented RGBA8 pixels; returns (pixels, width, height), tightly packed.
pub fn render_rgba(pixels: &[u8], width: u32, height: u32, stride: usize, edit: &Edit)
    -> Result<(Vec<u8>, u32, u32)> {
    crate::geometry::render_pixels(pixels, width, height, stride, 4, 1, edit)
}

/// Scale that keeps a `width` x `height` canvas covered when rotated by `degrees`.
/// Same formula as Swift's `ImagePipeline.coverScale`.
pub fn cover_scale(width: f64, height: f64, degrees: f64) -> f64 {
    let theta = degrees * core::f64::consts::PI / 180.0;
    let (c, s) = (libm::fabs(libm::cos(theta)), libm::fabs(libm::sin(theta)));
    f64::max((width * c + height * s) / width, (width * s + height * c) / height)
}

/// Normalised crop -> integer pixel rect, with `ImagePipeline.crop`'s rounding.
pub fn crop_rect(width: u32, height: u32, x: f64, y: f64, w: f64, h: f64) -> Result<[u32; 4]> {
    crate::geometry::crop_rect(width, height, x, y, w, h)
}

// ---------------------------------------------------------------------------
// Seams for `examples/golden.rs` only. Not part of the C ABI, not a supported
// API, and nothing in the app calls them: they exist so the golden check can
// build its own inputs with the core's encoder and prove that the fused
// sampler's output bytes never depend on the band (thread) count.

/// Encode packed RGB8 exactly as the preview and export paths do, with optional
/// APP1 EXIF and APP2 ICC segments. Test seam for `examples/golden.rs`.
#[doc(hidden)]
pub fn encode_test_jpeg(
    rgb: &[u8],
    width: u32,
    height: u32,
    quality: i32,
    exif: Option<&[u8]>,
    icc: Option<&[u8]>,
) -> Result<Vec<u8>> {
    jpeg::encode_jpeg(rgb, width, height, quality, exif, icc)
}

/// The fused sampler on packed RGB8 with an explicit band count. Test seam for
/// `examples/golden.rs`, which runs the same edits through different band counts
/// and requires byte-identical output.
#[doc(hidden)]
pub fn render_test_bands(
    pixels: &[u8],
    width: u32,
    height: u32,
    channels: usize,
    orientation: u8,
    edit: &Edit,
    bands: usize,
) -> Result<(Vec<u8>, u32, u32)> {
    let stride = width as usize * channels;
    crate::geometry::render_pixels_bands(pixels, width, height, stride, channels, orientation, edit, bands)
}
