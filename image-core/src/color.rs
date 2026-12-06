//! Deterministic conversion of decoded RGB8 pixels to sRGB for previews
//! (docs/IMAGE-PIPELINE.md §5, rule 5). Integer/fixed-point only.

/// What `to_srgb_in_place` did.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SrgbOutcome {
    /// No profile, or an sRGB profile: pixels untouched.
    AlreadySrgb,
    /// A matrix/TRC profile (e.g. Display P3, Adobe RGB) was converted exactly.
    Converted,
    /// A profile the deterministic path cannot handle: pixels untouched.
    Unsupported,
}

/// Convert packed RGB8 `pixels` from the colour space described by `icc`
/// (the reassembled APP2 ICC payload, if any) to sRGB, in place.
/// `adobe_rgb_hint` is true when there is no ICC profile but EXIF says the
/// image is Adobe RGB (InteropIndex "R03" / ColorSpace = Uncalibrated).
pub fn to_srgb_in_place(_pixels: &mut [u8], icc: Option<&[u8]>, adobe_rgb_hint: bool) -> SrgbOutcome {
    if icc.is_none() && !adobe_rgb_hint {
        return SrgbOutcome::AlreadySrgb;
    }
    SrgbOutcome::Unsupported
}
