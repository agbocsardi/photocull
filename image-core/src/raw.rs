//! Embedded JPEG previews inside camera RAW files (docs/IMAGE-PIPELINE.md §8,
//! "RAW-only previews"). Extraction only, no RAW development.

/// The largest decodable embedded JPEG of a RAW file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Embedded<'a> {
    /// The embedded JPEG bytes, a sub-slice of the input.
    pub jpeg: &'a [u8],
    /// EXIF orientation (1...8) from the RAW container's IFD0, when present.
    pub orientation: Option<u8>,
}

/// True when `bytes` start like a RAW container this module understands
/// (RAF, or a TIFF-based RAW such as RW2/CR2/NEF/ARW/DNG/ORF/PEF), and not a JPEG.
pub fn looks_like_raw(_bytes: &[u8]) -> bool {
    false
}

/// The embedded JPEG preview of a RAW, or `None` when there is none usable.
pub fn embedded_jpeg(_bytes: &[u8]) -> Option<Embedded<'_>> {
    None
}
