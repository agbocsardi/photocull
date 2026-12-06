//! JPEG in and out (docs/IMAGE-PIPELINE.md §4, §5): marker-level metadata
//! parsing, TurboJPEG decode/encode, and the preview pipeline.
//!
//! Everything here works on raw bytes. Parsing is bounds-checked and never
//! panics on garbage; the only floating point is in `color.rs`, and the resize
//! is fast_image_resize's integer convolution.

use turbojpeg::{Colorspace, Compressor, Decompressor, Image, PixelFormat, ScalingFactor, Subsamp};

use crate::{Edit, Error, Probe, Result, MAX_PIXELS};

/// Largest data payload an APP2 ICC chunk can carry:
/// 65535 (segment) - 2 (length field) - 12 (`ICC_PROFILE\0`, sequence, count).
const ICC_CHUNK_MAX: usize = 65_519;

/// The APP1 `Exif\0\0` prefix.
const EXIF_PREFIX: &[u8] = b"Exif\0\0";
/// The APP2 ICC prefix, before the sequence number and chunk count.
const ICC_PREFIX: &[u8] = b"ICC_PROFILE\0";

/// TIFF field types whose single value fits inline in an entry.
const TIFF_SHORT: u16 = 3;
const TIFF_LONG: u16 = 4;
const TIFF_IFD: u16 = 13;

/// Facts a JPEG's markers give us.
#[derive(Debug, Default)]
pub(crate) struct Header {
    /// Stored (coded) size, before orientation.
    pub width: u32,
    pub height: u32,
    pub orientation: u8,
    /// True only when the EXIF Orientation tag was actually present (a missing
    /// tag also reads as orientation 1).
    pub orientation_present: bool,
    /// The raw EXIF APP1 payload, `Exif\0\0` included.
    pub exif: Option<Vec<u8>>,
    /// The reassembled ICC profile, when every APP2 chunk was present.
    pub icc: Option<Vec<u8>>,
    /// No usable ICC, but EXIF says Adobe RGB (InteropIndex "R03").
    pub adobe_rgb_hint: bool,
}

// ---------------------------------------------------------------------------
// Public entry points

/// Probe a JPEG, or a RAW's embedded JPEG.
pub(crate) fn probe(bytes: &[u8]) -> Result<Probe> {
    let (header, _jpeg, is_raw) = read_source(bytes)?;
    let (oriented_width, oriented_height) =
        crate::orient::oriented_size(header.width, header.height, header.orientation);
    Ok(Probe {
        width: header.width,
        height: header.height,
        oriented_width,
        oriented_height,
        orientation: header.orientation,
        has_icc: header.icc.is_some(),
        is_raw,
    })
}

/// The remote-cull preview: orient, downscale so the long edge is at most
/// `max_edge` (never upscale), convert to sRGB, re-encode without metadata.
pub(crate) fn preview(bytes: &[u8], max_edge: u32) -> Result<Vec<u8>> {
    if max_edge == 0 {
        return Err(Error::InvalidArgument);
    }
    let (header, jpeg, _is_raw) = read_source(bytes)?;
    let scaling = preview_scaling(header.width, header.height, max_edge);
    let (pixels, width, height) = decode_rgb(jpeg, scaling)?;
    let (target_width, target_height) =
        preview_target(width, height, header.orientation, max_edge);
    let resized = resize_rgb(pixels, width, height, target_width, target_height)?;
    let mut oriented =
        crate::orient::apply_rgb(&resized, target_width, target_height, header.orientation)
            .ok_or(Error::Internal)?;
    // Keep the pixels when the profile is one the deterministic path cannot
    // reproduce (docs §5, rule 5): a slightly wrong preview beats no preview.
    let _ = crate::color::to_srgb_in_place(&mut oriented, header.icc.as_deref(), header.adobe_rgb_hint);
    let (width, height) =
        crate::orient::oriented_size(target_width, target_height, header.orientation);
    encode_jpeg(&oriented, width, height, crate::PREVIEW_QUALITY, None, None)
}

/// The full-resolution edited export (`pc_render` in the header): decode at full
/// size, then orientation, quarter turns, tilt and crop in one fused pass, then
/// re-encode at export quality.
///
/// Metadata policy (docs §9, owner decision 2): the source ICC profile is copied
/// unchanged, and the source EXIF is carried only when it can be made truthful
/// (`exported_exif`): Orientation = 1, ImageWidth/ImageLength and
/// PixelXDimension/PixelYDimension rewritten to the output size, IFD1 (the
/// embedded thumbnail) unlinked and its bytes zeroed. EXIF is dropped when that
/// is not possible. An identity edit is still re-encoded; callers that want a
/// byte copy for an identity edit do that themselves.
///
/// Memory: the decoded source plus the output, nothing else.
pub(crate) fn render(bytes: &[u8], edit: &Edit) -> Result<Vec<u8>> {
    // Exports are made from the JPG only. A RAW's embedded JPEG is a downscale,
    // so rendering from it would quietly export a smaller keeper than the user
    // asked for; the caller has to fall back to its own path instead.
    if !bytes.starts_with(&[0xFF, 0xD8]) && crate::raw::looks_like_raw(bytes) {
        return Err(Error::Unsupported);
    }
    // Reject bad edit values before spending a full-size decode on them.
    crate::geometry::validate(edit)?;
    let header = parse(bytes)?;
    // Full size, no DCT scaling: this is the keeper.
    let (pixels, width, height) = decode_rgb(bytes, None)?;
    let (edited, out_width, out_height) = crate::geometry::render_pixels(
        &pixels,
        width,
        height,
        width as usize * 3,
        3,
        header.orientation,
        edit,
    )?;
    drop(pixels);
    let exif = header
        .exif
        .as_deref()
        .and_then(|exif| exported_exif(exif, out_width, out_height));
    encode_jpeg(
        &edited,
        out_width,
        out_height,
        crate::EXPORT_QUALITY,
        exif.as_deref(),
        header.icc.as_deref(),
    )
}

// ---------------------------------------------------------------------------
// Source resolution (JPEG, or the JPEG embedded in a RAW)

/// The JPEG bytes to decode, its marker facts, and whether they came from a RAW.
fn read_source(bytes: &[u8]) -> Result<(Header, &[u8], bool)> {
    if !bytes.starts_with(&[0xFF, 0xD8]) && crate::raw::looks_like_raw(bytes) {
        let embedded = crate::raw::embedded_jpeg(bytes).ok_or(Error::DecodeFailed)?;
        let mut header = parse(embedded.jpeg)?;
        // A RAW rarely restates orientation in its preview; fall back to the
        // container's IFD0 only when the embedded JPEG has no Orientation tag at
        // all (docs §8). An explicit 1 means the preview is already upright.
        if !header.orientation_present {
            if let Some(orientation) = embedded.orientation.filter(|o| (1..=8).contains(o)) {
                header.orientation = orientation;
            }
        }
        return Ok((header, embedded.jpeg, true));
    }
    let header = parse(bytes)?;
    Ok((header, bytes, false))
}

// ---------------------------------------------------------------------------
// Marker parsing

/// Read the segments that matter from a JPEG, stopping at the first scan.
pub(crate) fn parse(bytes: &[u8]) -> Result<Header> {
    if !bytes.starts_with(&[0xFF, 0xD8]) {
        return Err(Error::DecodeFailed);
    }
    let mut header = Header { orientation: 1, ..Header::default() };
    let mut icc: Option<IccChunks> = None;
    let mut exif_seen = false;
    let mut position = 2usize;
    while position < bytes.len() {
        if bytes[position] != 0xFF {
            return Err(Error::DecodeFailed);
        }
        // Any number of 0xFF fill bytes may precede a marker code.
        let mut cursor = position;
        while cursor < bytes.len() && bytes[cursor] == 0xFF {
            cursor += 1;
        }
        let Some(&marker) = bytes.get(cursor) else {
            return Err(Error::DecodeFailed);
        };
        position = cursor + 1;
        match marker {
            0x00 => return Err(Error::DecodeFailed),
            // TEM and the restart markers carry no payload.
            0x01 | 0xD0..=0xD7 => continue,
            // A repeated SOI is harmless; EOI or the first SOS ends the header.
            0xD8 => continue,
            0xD9 | 0xDA => break,
            _ => {}
        }
        let Some(length_bytes) = bytes.get(position..position + 2) else {
            return Err(Error::DecodeFailed);
        };
        let segment_length = usize::from(u16::from_be_bytes([length_bytes[0], length_bytes[1]]));
        if segment_length < 2 {
            return Err(Error::DecodeFailed);
        }
        let payload_start = position + 2;
        let payload_end = position + segment_length;
        let Some(payload) = bytes.get(payload_start..payload_end) else {
            return Err(Error::DecodeFailed);
        };
        position = payload_end;
        match marker {
            // Only the first EXIF APP1 counts; other APP1s carry XMP.
            0xE1 if !exif_seen => {
                if let Some(tiff) = payload.strip_prefix(EXIF_PREFIX) {
                    exif_seen = true;
                    let facts = exif_facts(tiff);
                    header.orientation = facts.orientation;
                    header.orientation_present = facts.orientation_present;
                    header.adobe_rgb_hint = facts.adobe_rgb;
                    header.exif = Some(payload.to_vec());
                }
            }
            // ICC_PROFILE, a one-based chunk sequence number, the chunk count,
            // then the profile data. Chunks may arrive in any order.
            0xE2 => {
                if let Some(rest) = payload.strip_prefix(ICC_PREFIX) {
                    if let [sequence, count, data @ ..] = rest {
                        if *count > 0 {
                            let chunks =
                                icc.get_or_insert_with(|| IccChunks { count: *count, chunks: Vec::new() });
                            if chunks.count == *count {
                                chunks.chunks.push((*sequence, data.to_vec()));
                            }
                        }
                    }
                }
            }
            0xC0..=0xCF if !matches!(marker, 0xC4 | 0xC8 | 0xCC) => {
                // SOFn: precision, height, width, components, then the component
                // specs. The first frame header wins.
                if header.width == 0 && payload.len() >= 6 {
                    header.height = u32::from(u16::from_be_bytes([payload[1], payload[2]]));
                    header.width = u32::from(u16::from_be_bytes([payload[3], payload[4]]));
                }
            }
            _ => {}
        }
    }
    if header.width == 0 || header.height == 0 {
        return Err(Error::DecodeFailed);
    }
    header.icc = reassemble_icc(icc);
    Ok(header)
}

/// The APP2 chunks of one ICC profile, in the order they were found.
struct IccChunks {
    /// The chunk count every chunk declares.
    count: u8,
    chunks: Vec<(u8, Vec<u8>)>,
}

/// Join the APP2 chunks in sequence order. A profile with a missing chunk is
/// unusable, so it is reported as absent.
fn reassemble_icc(icc: Option<IccChunks>) -> Option<Vec<u8>> {
    let IccChunks { count, mut chunks } = icc?;
    chunks.sort_by_key(|(sequence, _)| *sequence);
    if chunks.len() != usize::from(count)
        || chunks.iter().enumerate().any(|(i, (sequence, _))| usize::from(*sequence) != i + 1)
    {
        return None;
    }
    let total: usize = chunks.iter().map(|(_, data)| data.len()).sum();
    if total == 0 {
        return None;
    }
    let mut profile = Vec::with_capacity(total);
    for (_, data) in chunks {
        profile.extend_from_slice(&data);
    }
    Some(profile)
}

// ---------------------------------------------------------------------------
// EXIF

#[derive(Debug, Default, Clone, Copy)]
struct ExifFacts {
    orientation: u8,
    orientation_present: bool,
    adobe_rgb: bool,
}

/// Orientation and the Adobe RGB hint from an EXIF APP1 payload's TIFF block.
fn exif_facts(tiff: &[u8]) -> ExifFacts {
    let mut facts = ExifFacts { orientation: 1, orientation_present: false, adobe_rgb: false };
    let Some(tiff) = Tiff::new(tiff) else {
        return facts;
    };
    let Some(ifd0) = tiff.u32(4).map(|offset| offset as usize) else {
        return facts;
    };
    if let Some(entry) = tiff.entry(ifd0, 0x0112) {
        // Orientation is normally a SHORT count 1, so it lives inline; some
        // writers use a LONG. Anything else is not a value we can read or
        // rewrite, and the export drops the EXIF rather than pass it through.
        if let Some(value) = tiff.inline_value(entry) {
            if (1..=8).contains(&value) {
                facts.orientation = value as u8;
                facts.orientation_present = true;
            }
        }
    }
    // The Adobe RGB signal is InteropIndex "R03" in the interoperability IFD
    // (EXIF IFD tag 0xA005). "R03" alone is enough: cameras that write it also
    // write ColorSpace = Uncalibrated, and the pair would only repeat it.
    let exif_ifd = tiff
        .entry(ifd0, 0x8769)
        .and_then(|entry| tiff.u32(entry + 8))
        .map(|offset| offset as usize);
    if let Some(exif_ifd) = exif_ifd {
        let interop = tiff
            .entry(exif_ifd, 0xA005)
            .and_then(|entry| tiff.u32(entry + 8))
            .map(|offset| offset as usize);
        if let Some(interop) = interop {
            if let Some(entry) = tiff.entry(interop, 0x0001) {
                if let Some(bytes) = tiff.ascii_value(entry) {
                    facts.adobe_rgb = bytes.starts_with(b"R03");
                }
            }
        }
    }
    facts
}

/// A bounds-checked TIFF view over an EXIF payload.
struct Tiff<'a> {
    data: &'a [u8],
    little_endian: bool,
}

impl<'a> Tiff<'a> {
    fn new(data: &'a [u8]) -> Option<Self> {
        let little_endian = match data.get(..2)? {
            b"II" => true,
            b"MM" => false,
            _ => return None,
        };
        let tiff = Tiff { data, little_endian };
        if tiff.u16(2)? != 42 {
            return None;
        }
        Some(tiff)
    }

    fn u16(&self, offset: usize) -> Option<u16> {
        let b = self.data.get(offset..offset + 2)?;
        Some(if self.little_endian {
            u16::from_le_bytes([b[0], b[1]])
        } else {
            u16::from_be_bytes([b[0], b[1]])
        })
    }

    fn u32(&self, offset: usize) -> Option<u32> {
        let b = self.data.get(offset..offset + 4)?;
        Some(if self.little_endian {
            u32::from_le_bytes([b[0], b[1], b[2], b[3]])
        } else {
            u32::from_be_bytes([b[0], b[1], b[2], b[3]])
        })
    }

    /// (first entry offset, entry count, offset of the next-IFD link).
    fn ifd(&self, offset: usize) -> Option<(usize, u16, usize)> {
        let count = self.u16(offset)?;
        let first_entry = offset + 2;
        let next_ifd = first_entry + usize::from(count) * 12;
        // The entries and the trailing next-IFD pointer must all exist.
        self.data.get(first_entry..next_ifd.checked_add(4)?)?;
        Some((first_entry, count, next_ifd))
    }

    /// The offset of the 12-byte entry for `tag` in the IFD at `offset`.
    fn entry(&self, offset: usize, tag: u16) -> Option<usize> {
        let (first_entry, count, _) = self.ifd(offset)?;
        for i in 0..usize::from(count) {
            let entry = first_entry + i * 12;
            if self.u16(entry)? == tag {
                return Some(entry);
            }
        }
        None
    }

    /// An ASCII entry's bytes (inline when they fit in the value field).
    fn ascii_value(&self, entry: usize) -> Option<&'a [u8]> {
        let count = self.u32(entry + 4)? as usize;
        if count == 0 {
            return None;
        }
        if count <= 4 {
            return self.data.get(entry + 8..entry + 8 + count);
        }
        let offset = self.u32(entry + 8)? as usize;
        self.data.get(offset..offset.checked_add(count)?)
    }

    /// The value of an inline count-1 SHORT or LONG entry: the two forms of the
    /// tags an export has to rewrite.
    fn inline_value(&self, entry: usize) -> Option<u32> {
        let typ = self.u16(entry + 2)?;
        if self.u32(entry + 4)? != 1 {
            return None;
        }
        match typ {
            TIFF_SHORT => Some(u32::from(self.u16(entry + 8)?)),
            TIFF_LONG => self.u32(entry + 8),
            _ => None,
        }
    }

    /// The inline count-1 value of `tag` in the IFD at `offset`.
    fn inline_tag(&self, offset: usize, tag: u16) -> Option<u32> {
        self.inline_value(self.entry(offset, tag)?)
    }

    /// An IFD pointer tag (LONG or TIFF-EP IFD type 13, count 1).
    fn ifd_pointer(&self, offset: usize, tag: u16) -> Option<u32> {
        let entry = self.entry(offset, tag)?;
        let typ = self.u16(entry + 2)?;
        if self.u32(entry + 4)? != 1 {
            return None;
        }
        match typ {
            TIFF_LONG | TIFF_IFD => self.u32(entry + 8),
            _ => None,
        }
    }
}

/// The EXIF APP1 payload for an export of `width` x `height` pixels: the source
/// EXIF made truthful, or `None` when it cannot be made truthful.
///
/// Rewritten in place, so every offset stays valid and the payload length is
/// unchanged: Orientation -> 1, IFD0 ImageWidth/ImageLength (0x0100/0x0101) and
/// the EXIF IFD's PixelXDimension/PixelYDimension (0xA002/0xA003) -> the output
/// size. IFD1 (the embedded thumbnail) is unlinked and the bytes it referenced
/// are zeroed, so a crop can never leave the discarded image region recoverable
/// in the exported file.
///
/// `None` (drop the EXIF) when the payload is not a TIFF this parser can walk,
/// or when a present tag is in a form that cannot be made truthful: a size or an
/// orientation that lies is worse than no metadata, and the pixels matter more.
pub(crate) fn exported_exif(source: &[u8], width: u32, height: u32) -> Option<Vec<u8>> {
    const TIFF_OFFSET: usize = EXIF_PREFIX.len();
    let tiff_data = source.get(TIFF_OFFSET..)?;
    let tiff = Tiff::new(tiff_data)?;
    let ifd0 = tiff.u32(4)? as usize;
    let (_, _, next_ifd) = tiff.ifd(ifd0)?;
    let mut out = source.to_vec();
    let base = TIFF_OFFSET;

    rewrite_tag(&mut out, &tiff, ifd0, 0x0112, base, 1)?; // Orientation
    rewrite_tag(&mut out, &tiff, ifd0, 0x0100, base, width)?;
    rewrite_tag(&mut out, &tiff, ifd0, 0x0101, base, height)?;
    if let Some(exif_ifd) = tiff.ifd_pointer(ifd0, 0x8769) {
        let exif_ifd = exif_ifd as usize;
        rewrite_tag(&mut out, &tiff, exif_ifd, 0xA002, base, width)?;
        rewrite_tag(&mut out, &tiff, exif_ifd, 0xA003, base, height)?;
    }

    // Unlink IFD1 after zeroing what it points at: the thumbnail itself must not
    // survive in the file any more than a reference to it.
    // A zero link means there is no IFD1 (offset 0 would be the TIFF header).
    let ifd0_end = next_ifd.checked_add(4)?;
    if let Some(ifd1) = tiff.u32(next_ifd).filter(|&offset| offset != 0) {
        zero_thumbnail(&mut out, &tiff, ifd1 as usize, base, ifd0, ifd0_end)?;
    }
    let link = base + next_ifd;
    out.get_mut(link..link + 4)?.fill(0);
    Some(out)
}

/// Rewrite one inline count-1 SHORT or LONG entry of the IFD at `ifd`, when the
/// IFD has it. `None` when the tag is present in a form that cannot hold
/// `value` (another type, a count other than 1, or a SHORT above 65535).
fn rewrite_tag(
    out: &mut [u8],
    tiff: &Tiff,
    ifd: usize,
    tag: u16,
    base: usize,
    value: u32,
) -> Option<()> {
    match tiff.entry(ifd, tag) {
        Some(entry) => rewrite_inline(out, tiff, entry, base, value),
        None => Some(()),
    }
}

/// Write `value` into the inline value field of the 12-byte `entry` in `out`.
fn rewrite_inline(
    out: &mut [u8],
    tiff: &Tiff,
    entry: usize,
    base: usize,
    value: u32,
) -> Option<()> {
    let typ = tiff.u16(entry + 2)?;
    if tiff.u32(entry + 4)? != 1 {
        return None;
    }
    let start = base.checked_add(entry)?.checked_add(8)?;
    match typ {
        // A SHORT cannot hold 65536 or more, so that tag cannot be made truthful.
        TIFF_SHORT => {
            let short = u16::try_from(value).ok()?;
            let bytes =
                if tiff.little_endian { short.to_le_bytes() } else { short.to_be_bytes() };
            out.get_mut(start..start + 2)?.copy_from_slice(&bytes);
        }
        TIFF_LONG => {
            let bytes = if tiff.little_endian { value.to_le_bytes() } else { value.to_be_bytes() };
            out.get_mut(start..start + 4)?.copy_from_slice(&bytes);
        }
        _ => return None,
    }
    Some(())
}

/// Zero the thumbnail bytes IFD1 references: the JPEGInterchangeFormat extent
/// (0x0201/0x0202) or a single strip (0x0111/0x0117). Returns `None` (drop
/// EXIF) if a non-empty thumbnail overlaps the TIFF header or IFD0; an extent
/// pointing past the end of the payload zeroes nothing rather than failing.
fn zero_thumbnail(
    out: &mut [u8],
    tiff: &Tiff,
    ifd1: usize,
    base: usize,
    ifd0: usize,
    ifd0_end: usize,
) -> Option<()> {
    for (offset_tag, length_tag) in [(0x0201u16, 0x0202u16), (0x0111, 0x0117)] {
        let Some(start) = tiff.inline_tag(ifd1, offset_tag) else {
            continue;
        };
        let Some(length) = tiff.inline_tag(ifd1, length_tag) else {
            continue;
        };
        if length == 0 {
            return Some(());
        }
        let start = start as usize;
        let end = start.checked_add(length as usize)?;
        // Never overwrite the 8-byte TIFF header or IFD0 (malformed EXIF).
        if start < 8 || (start < ifd0_end && end > ifd0) {
            return None;
        }
        let Some(from) = base.checked_add(start) else {
            return Some(());
        };
        let Some(to) = base.checked_add(end) else {
            return Some(());
        };
        if let Some(bytes) = out.get_mut(from..to) {
            bytes.fill(0);
        }
        return Some(());
    }
    Some(())
}

// ---------------------------------------------------------------------------
// Decode

/// Decode to packed RGB8 at `scale` (a DCT-domain downscale), accurate DCT and
/// fancy upsampling: TurboJPEG's deterministic, highest-quality settings.
pub(crate) fn decode_rgb(bytes: &[u8], scale: Option<ScalingFactor>) -> Result<(Vec<u8>, u32, u32)> {
    let mut decompressor = Decompressor::new().map_err(|_| Error::DecodeFailed)?;
    let header = decompressor.read_header(bytes).map_err(|_| Error::DecodeFailed)?;
    match header.colorspace {
        Colorspace::CMYK | Colorspace::YCCK => return Err(Error::Unsupported),
        _ => {}
    }
    // DCT scaling only exists for lossy JPEG.
    let scale = scale.filter(|_| !header.is_lossless);
    if let Some(scale) = scale {
        decompressor.set_scaling_factor(scale).map_err(|_| Error::Unsupported)?;
    }
    let scaled = scale.map_or(header, |factor| header.scaled(factor));
    let (width, height) = (scaled.width, scaled.height);
    if width == 0 || height == 0 {
        return Err(Error::DecodeFailed);
    }
    // 65535 is JPEG's own dimension limit; MAX_PIXELS is ours.
    if width > 65535 || height > 65535 || width as u64 * height as u64 > MAX_PIXELS {
        return Err(Error::TooLarge);
    }
    let Some(length) = width.checked_mul(height).and_then(|pixels| pixels.checked_mul(3)) else {
        return Err(Error::TooLarge);
    };
    let mut pixels = vec![0u8; length];
    let image = Image {
        pixels: pixels.as_mut_slice(),
        width,
        pitch: width * 3,
        height,
        format: PixelFormat::RGB,
    };
    decompressor.decompress(bytes, image).map_err(|_| Error::DecodeFailed)?;
    Ok((pixels, width as u32, height as u32))
}

// ---------------------------------------------------------------------------
// Encode

/// Encode packed RGB8 as a baseline JPEG at `quality`, inserting `exif` as APP1
/// and `icc` as APP2 chunks right after SOI.
pub(crate) fn encode_jpeg(
    rgb: &[u8],
    width: u32,
    height: u32,
    quality: i32,
    exif: Option<&[u8]>,
    icc: Option<&[u8]>,
) -> Result<Vec<u8>> {
    if width == 0 || height == 0 || width > 65535 || height > 65535 {
        return Err(Error::TooLarge);
    }
    let Some(length) = (width as usize)
        .checked_mul(height as usize)
        .and_then(|pixels| pixels.checked_mul(3))
    else {
        return Err(Error::TooLarge);
    };
    let Some(rgb) = rgb.get(..length) else {
        return Err(Error::InvalidArgument);
    };
    let mut compressor = Compressor::new().map_err(|_| Error::Internal)?;
    compressor.set_quality(quality).map_err(|_| Error::Internal)?;
    compressor.set_subsamp(Subsamp::Sub2x2).map_err(|_| Error::Internal)?;
    compressor.set_optimize(true).map_err(|_| Error::Internal)?;
    compressor.set_progressive(false).map_err(|_| Error::Internal)?;
    let image = Image {
        pixels: rgb,
        width: width as usize,
        pitch: width as usize * 3,
        height: height as usize,
        format: PixelFormat::RGB,
    };
    let jpeg = compressor.compress_to_vec(image).map_err(|_| Error::Internal)?;
    insert_metadata(jpeg, exif, icc)
}

/// Drop TurboJPEG's JFIF APP0 and put APP1/APP2 directly after SOI, the order
/// EXIF 2.32 asks for (cameras write no APP0 either).
fn insert_metadata(jpeg: Vec<u8>, exif: Option<&[u8]>, icc: Option<&[u8]>) -> Result<Vec<u8>> {
    if !jpeg.starts_with(&[0xFF, 0xD8]) {
        return Err(Error::Internal);
    }
    let mut body = 2usize;
    while jpeg.get(body..body + 2) == Some(&[0xFF, 0xE0]) {
        let length = jpeg
            .get(body + 2..body + 4)
            .map(|b| usize::from(u16::from_be_bytes([b[0], b[1]])))
            .ok_or(Error::Internal)?;
        if length < 2 {
            return Err(Error::Internal);
        }
        body += 2 + length;
    }
    let Some(tail) = jpeg.get(body..) else {
        return Err(Error::Internal);
    };
    let mut out = Vec::with_capacity(jpeg.len() + 1024);
    out.extend_from_slice(&[0xFF, 0xD8]);
    // An EXIF block too long for one APP1 is dropped rather than failing the
    // whole export: the pixels matter more than the metadata.
    if let Some(exif) = exif.filter(|e| e.len() + 2 <= usize::from(u16::MAX)) {
        push_segment(&mut out, 0xE1, exif)?;
    }
    if let Some(icc) = icc {
        out.extend_from_slice(&icc_app2_segments(icc));
    }
    out.extend_from_slice(tail);
    Ok(out)
}

fn push_segment(out: &mut Vec<u8>, marker: u8, payload: &[u8]) -> Result<()> {
    let length = payload.len() + 2;
    if length > usize::from(u16::MAX) {
        return Err(Error::TooLarge);
    }
    out.push(0xFF);
    out.push(marker);
    out.extend_from_slice(&(length as u16).to_be_bytes());
    out.extend_from_slice(payload);
    Ok(())
}

/// `icc` as APP2 segments (`ICC_PROFILE\0`, sequence, count, data).
pub(crate) fn icc_app2_segments(icc: &[u8]) -> Vec<u8> {
    // 255 is the largest chunk count the one-byte field can express.
    // A larger profile cannot be written whole; dropping it beats writing a
    // truncated (corrupt) one. No real profile comes close.
    if icc.len() > ICC_CHUNK_MAX * 255 {
        return Vec::new();
    }
    let count = icc.len().div_ceil(ICC_CHUNK_MAX).max(1);
    let mut out = Vec::with_capacity(icc.len() + count * 16);
    for (index, chunk) in icc.chunks(ICC_CHUNK_MAX).enumerate() {
        let length = 2 + ICC_PREFIX.len() + 2 + chunk.len();
        out.push(0xFF);
        out.push(0xE2);
        out.extend_from_slice(&(length as u16).to_be_bytes());
        out.extend_from_slice(ICC_PREFIX);
        out.push(index as u8 + 1);
        out.push(count as u8);
        out.extend_from_slice(chunk);
    }
    out
}

// ---------------------------------------------------------------------------
// Preview geometry

/// The fixed DCT-scaling rule (docs §5, rule 2): the smallest of 1/8, 1/4, 1/2
/// whose decoded long edge is still at least the requested long edge, else full
/// size (the libvips shrink-on-load rule; Lanczos3 does the rest).
/// One rule everywhere, so the bytes are reproducible.
fn preview_scaling(width: u32, height: u32, max_edge: u32) -> Option<ScalingFactor> {
    let long_edge = u64::from(width.max(height));
    let needed = u64::from(max_edge);
    [ScalingFactor::ONE_EIGHTH, ScalingFactor::ONE_QUARTER, ScalingFactor::ONE_HALF]
        .into_iter()
        .find(|factor| factor.scale(long_edge as usize) as u64 >= needed)
}

/// Stored-orientation target size whose long edge is `min(max_edge, long edge)`,
/// derived from the oriented dimensions (round half up, at least 1 px).
fn preview_target(width: u32, height: u32, orientation: u8, max_edge: u32) -> (u32, u32) {
    let (oriented_width, oriented_height) = crate::orient::oriented_size(width, height, orientation);
    let long_edge = u64::from(oriented_width.max(oriented_height));
    let target_long = u64::from(max_edge).min(long_edge);
    let scale = |edge: u32| -> u32 {
        let scaled = (u64::from(edge) * target_long + long_edge / 2) / long_edge;
        scaled.max(1) as u32
    };
    let (target_width, target_height) = (scale(oriented_width), scale(oriented_height));
    if (5..=8).contains(&orientation) {
        // Back to stored orientation, which is what the resize works in.
        (target_height, target_width)
    } else {
        (target_width, target_height)
    }
}

/// Lanczos3 downscale of packed RGB8; a no-op when the size already matches.
fn resize_rgb(pixels: Vec<u8>, width: u32, height: u32, target_width: u32, target_height: u32) -> Result<Vec<u8>> {
    if width == target_width && height == target_height {
        return Ok(pixels);
    }
    use fast_image_resize::images::Image as FirImage;
    use fast_image_resize::{PixelType, Resizer};
    let source = FirImage::from_vec_u8(width, height, pixels, PixelType::U8x3)
        .map_err(|_| Error::Internal)?;
    let mut target = FirImage::new(target_width, target_height, PixelType::U8x3);
    Resizer::new()
        .resize(&source, &mut target, None)
        .map_err(|_| Error::Internal)?;
    Ok(target.into_vec())
}
