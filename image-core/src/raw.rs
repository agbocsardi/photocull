//! Embedded JPEG previews inside camera RAW files (docs/IMAGE-PIPELINE.md §8,
//! "RAW-only previews"). Extraction only, no RAW development.
//!
//! The input is untrusted: every offset and length is checked against the buffer,
//! IFD visiting is capped and loop-detected, and nothing is allocated from counts
//! larger than the file. This module only ever returns a sub-slice of the input.

/// The largest decodable embedded JPEG of a RAW file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Embedded<'a> {
    /// The embedded JPEG bytes, a sub-slice of the input.
    pub jpeg: &'a [u8],
    /// EXIF orientation (1...8) from the RAW container's IFD0, when present.
    pub orientation: Option<u8>,
}

/// RAF files start with this, followed by a version and the camera model.
const RAF_MAGIC: &[u8] = b"FUJIFILMCCD-RAW";
/// Big-endian u32 fields in the RAF header: offset and byte length of the JPEG.
const RAF_JPEG_OFFSET_FIELD: usize = 84;
const RAF_JPEG_LENGTH_FIELD: usize = 88;

/// Hardening caps. Real files are far below these; the caps bound work on garbage.
const MAX_IFDS: usize = 32;
/// SubIFD nesting levels below IFD0 that are still visited (IFD0 is depth 0).
const MAX_DEPTH: u32 = 4;
const MAX_IFD_ENTRIES: u32 = 512;

const TAG_COMPRESSION: u16 = 0x0103;
const TAG_ORIENTATION: u16 = 0x0112;
const TAG_STRIP_OFFSETS: u16 = 0x0111;
const TAG_STRIP_BYTE_COUNTS: u16 = 0x0117;
const TAG_SUB_IFDS: u16 = 0x014A;
const TAG_JPEG_INTERCHANGE_FORMAT: u16 = 0x0201;
const TAG_JPEG_INTERCHANGE_FORMAT_LENGTH: u16 = 0x0202;
const TAG_JPG_FROM_RAW: u16 = 0x002E;
const TAG_EXIF_IFD: u16 = 0x8769;

const TYPE_SHORT: u16 = 3;
const TYPE_LONG: u16 = 4;
const TYPE_UNDEFINED: u16 = 7;
const TYPE_IFD: u16 = 13;

/// True when `bytes` start with the RAF container's fixed magic.
pub(crate) fn is_raf(bytes: &[u8]) -> bool {
    bytes.starts_with(RAF_MAGIC)
}

/// True when `bytes` start like a RAW container this module understands
/// (RAF, or a TIFF-based RAW such as RW2/CR2/NEF/ARW/DNG/ORF/PEF), and not a JPEG.
/// This is a container check only: a plain TIFF also passes, so callers decide
/// RAW-ness by the configured extensions. ORF is recognised, but its previews
/// live in the MakerNote, which is not walked yet, so ORFs usually yield none.
/// Multi-strip and tiled JPEG IFDs are not used as candidates.
pub fn looks_like_raw(bytes: &[u8]) -> bool {
    bytes.starts_with(RAF_MAGIC) || tiff_header(bytes).is_some()
}

/// The embedded JPEG preview of a RAW, or `None` when there is none usable.
pub fn embedded_jpeg(bytes: &[u8]) -> Option<Embedded<'_>> {
    if bytes.starts_with(RAF_MAGIC) {
        let offset = read_u32(bytes, Endian::Big, RAF_JPEG_OFFSET_FIELD)? as u64;
        let length = read_u32(bytes, Endian::Big, RAF_JPEG_LENGTH_FIELD)? as u64;
        let (start, len) = candidate_bounds(bytes, offset, length)?;
        // The RAF preview carries its own EXIF, so the container has no orientation
        // to add (docs §8).
        return Some(Embedded { jpeg: &bytes[start..start + len], orientation: None });
    }

    let (endian, ifd0) = tiff_header(bytes)?;
    let mut walker = Walker { bytes, endian, visited: Vec::new(), best: None, orientation: None };
    walker.walk_ifds(ifd0, 0, true);
    let (start, len) = walker.best?;
    Some(Embedded { jpeg: &bytes[start..start + len], orientation: walker.orientation })
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Endian {
    Little,
    Big,
}

/// Byte order and the magic variants of the TIFF family, plus IFD0's offset.
fn tiff_header(bytes: &[u8]) -> Option<(Endian, u32)> {
    let endian = match bytes.get(0..2)? {
        b"II" => Endian::Little,
        b"MM" => Endian::Big,
        _ => return None,
    };
    let known = match (endian, read_u16(bytes, endian, 2)?) {
        // 42: TIFF, and the DNG/NEF/ARW/PEF/CR2 containers built on it.
        (_, 42) => true,
        // 85: Panasonic RW2 ("IIU\0").
        (Endian::Little, 85) => true,
        // 0x4F52 / 0x5352: Olympus ORF ("IIRO" / "IIRS" / "MMOR").
        (_, 0x4F52) | (Endian::Little, 0x5352) => true,
        _ => false,
    };
    if !known {
        return None;
    }
    Some((endian, read_u32(bytes, endian, 4)?))
}

fn read_u16(bytes: &[u8], endian: Endian, at: usize) -> Option<u16> {
    let raw = bytes.get(at..at.checked_add(2)?)?;
    Some(match endian {
        Endian::Little => u16::from_le_bytes([raw[0], raw[1]]),
        Endian::Big => u16::from_be_bytes([raw[0], raw[1]]),
    })
}

fn read_u32(bytes: &[u8], endian: Endian, at: usize) -> Option<u32> {
    let raw = bytes.get(at..at.checked_add(4)?)?;
    Some(match endian {
        Endian::Little => u32::from_le_bytes([raw[0], raw[1], raw[2], raw[3]]),
        Endian::Big => u32::from_be_bytes([raw[0], raw[1], raw[2], raw[3]]),
    })
}

/// A single SHORT or LONG value stored inline in an IFD entry's value field.
fn read_scalar(bytes: &[u8], endian: Endian, value_at: usize, field_type: u16, count: u32)
    -> Option<u64> {
    if count != 1 {
        return None;
    }
    match field_type {
        TYPE_SHORT => Some(read_u16(bytes, endian, value_at)? as u64),
        TYPE_LONG => Some(read_u32(bytes, endian, value_at)? as u64),
        _ => None,
    }
}

/// Bounds of a (offset, length) that must be a JPEG (starts with FF D8) fully
/// inside `bytes`. Used for every candidate and for the RAF header fields.
fn candidate_bounds(bytes: &[u8], offset: u64, length: u64) -> Option<(usize, usize)> {
    if length < 2 {
        return None;
    }
    let start = usize::try_from(offset).ok()?;
    let len = usize::try_from(length).ok()?;
    let end = start.checked_add(len)?;
    let jpeg = bytes.get(start..end)?;
    if jpeg[0] == 0xFF && jpeg[1] == 0xD8 && is_preview_jpeg(jpeg) {
        Some((start, len))
    } else {
        None
    }
}

/// True when the JPEG's first frame header is an 8-bit baseline, extended or
/// progressive DCT frame (SOF0/1/2). This rejects the RAW image itself where a
/// container stores it as JPEG: DNG `Compression 7` raw IFDs and CR2's raw are
/// lossless JPEG (SOF3), start with FF D8 too, and would otherwise win as the
/// largest candidate.
fn is_preview_jpeg(jpeg: &[u8]) -> bool {
    let mut i = 2;
    while let (Some(&0xFF), Some(&marker)) = (jpeg.get(i), jpeg.get(i + 1)) {
        match marker {
            0xFF => { i += 1; continue; }                     // fill byte
            0x01 | 0xD0..=0xD7 => { i += 2; continue; }      // markers without a length
            0xC0..=0xC2 => return jpeg.get(i + 4) == Some(&8), // sample precision
            // Other SOF markers (e.g. SOF3 lossless JPEG raw strips) and SOI/EOI/SOS
            // before a frame are rejected. 0xC4 (DHT), 0xC8 (JPG) and 0xCC (DAC) are
            // table/extension markers that real cameras commonly emit before SOF0.
            0xC3 | 0xC5..=0xC7 | 0xC9..=0xCB | 0xCD..=0xCF | 0xD8..=0xDA => return false,
            _ => {}
        }
        let (Some(&hi), Some(&lo)) = (jpeg.get(i + 2), jpeg.get(i + 3)) else { return false };
        let len = (usize::from(hi) << 8) | usize::from(lo);
        if len < 2 { return false; }
        i += 2 + len;
    }
    false
}

/// The IFD links we still need to visit after the entry scan.
struct IfdLinks {
    sub_ifds: Vec<u32>,
    exif_ifd: Option<u32>,
    next_ifd: Option<u32>,
}

struct Walker<'a> {
    bytes: &'a [u8],
    endian: Endian,
    /// Offsets already read: loop detection, kept in visit order for determinism.
    visited: Vec<u32>,
    /// (offset, length) of the largest candidate seen so far; ties keep the first.
    best: Option<(usize, usize)>,
    orientation: Option<u8>,
}

impl Walker<'_> {
    /// Walk one IFD and its next-IFD chain at this depth, plus SubIFDs and the EXIF
    /// IFD one level deeper.
    fn walk_ifds(&mut self, offset: u32, depth: u32, is_ifd0: bool) {
        let mut current = Some(offset);
        let mut ifd0 = is_ifd0;
        while let Some(at) = current {
            let Some(links) = self.read_ifd(at, depth, ifd0) else { break };
            ifd0 = false;
            for index in 0..links.sub_ifds.len() {
                self.walk_ifds(links.sub_ifds[index], depth + 1, false);
            }
            if let Some(exif) = links.exif_ifd {
                self.walk_ifds(exif, depth + 1, false);
            }
            current = links.next_ifd;
        }
    }

    /// Read one IFD: bounds-check it, collect its candidates, and return the links to
    /// its SubIFDs, EXIF IFD and successor. `None` means malformed, over budget or
    /// already seen, and stops that chain.
    fn read_ifd(&mut self, offset: u32, depth: u32, is_ifd0: bool) -> Option<IfdLinks> {
        if depth > MAX_DEPTH || self.visited.len() >= MAX_IFDS || self.visited.contains(&offset) {
            return None;
        }
        let bytes = self.bytes;
        let endian = self.endian;
        let start = usize::try_from(offset).ok()?;
        let count = read_u16(bytes, endian, start)? as u32;
        if count > MAX_IFD_ENTRIES {
            return None;
        }
        let entries = start.checked_add(2)?;
        let entries_len = usize::try_from(count).ok()?.checked_mul(12)?;
        let next_at = entries.checked_add(entries_len)?;
        // Requirements: every entry plus the 4-byte next pointer inside the file.
        read_u32(bytes, endian, next_at)?;

        self.visited.push(offset);

        let mut links = IfdLinks { sub_ifds: Vec::new(), exif_ifd: None, next_ifd: None };
        let mut orientation = None;
        let mut compression = None;
        let mut strip_offsets = None;
        let mut strip_counts = None;
        let mut jpeg_offset = None;
        let mut jpeg_length = None;
        let mut jpg_from_raw = None;

        for index in 0..count {
            let entry = entries.checked_add(usize::try_from(index).ok()?.checked_mul(12)?)?;
            let tag = read_u16(bytes, endian, entry)?;
            let field_type = read_u16(bytes, endian, entry.checked_add(2)?)?;
            let value_count = read_u32(bytes, endian, entry.checked_add(4)?)?;
            let value_at = entry.checked_add(8)?;

            match tag {
                TAG_ORIENTATION => {
                    // Only IFD0's orientation describes the RAW as a whole. Accept
                    // both SHORT and LONG count-1, matching `jpeg::exif_facts`.
                    if is_ifd0 {
                        if let Some(value) =
                            read_scalar(bytes, endian, value_at, field_type, value_count)
                        {
                            if (1..=8).contains(&value) {
                                orientation = Some(value as u8);
                            }
                        }
                    }
                }
                TAG_COMPRESSION => {
                    compression = read_scalar(bytes, endian, value_at, field_type, value_count);
                }
                TAG_STRIP_OFFSETS => {
                    strip_offsets = read_scalar(bytes, endian, value_at, field_type, value_count);
                }
                TAG_STRIP_BYTE_COUNTS => {
                    strip_counts = read_scalar(bytes, endian, value_at, field_type, value_count);
                }
                TAG_JPEG_INTERCHANGE_FORMAT => {
                    jpeg_offset = read_scalar(bytes, endian, value_at, field_type, value_count);
                }
                TAG_JPEG_INTERCHANGE_FORMAT_LENGTH => {
                    jpeg_length = read_scalar(bytes, endian, value_at, field_type, value_count);
                }
                TAG_JPG_FROM_RAW => {
                    // UNDEFINED blob. Values of up to 4 bytes are inline and can never
                    // be a JPEG, so only the offset form is useful.
                    if field_type == TYPE_UNDEFINED && value_count > 4 {
                        jpg_from_raw =
                            Some((read_u32(bytes, endian, value_at)? as u64, value_count as u64));
                    }
                }
                TAG_SUB_IFDS => {
                    if field_type == TYPE_LONG || field_type == TYPE_IFD {
                        self.collect_u32_values(value_at, value_count, &mut links.sub_ifds);
                    }
                }
                TAG_EXIF_IFD => {
                    links.exif_ifd =
                        read_scalar(bytes, endian, value_at, field_type, value_count)
                            .and_then(|value| u32::try_from(value).ok());
                }
                _ => {}
            }
        }

        if orientation.is_some() {
            self.orientation = orientation;
        }

        if let (Some(offset), Some(length)) = (jpeg_offset, jpeg_length) {
            self.record_candidate(offset, length);
        }
        if let Some((offset, length)) = jpg_from_raw {
            self.record_candidate(offset, length);
        }
        // Old-style (6) and new-style (7) JPEG strips: a single strip whose bytes are
        // the JPEG itself, as in DNG preview and some NEF preview IFDs. Tiles are out
        // of scope (docs §8).
        if matches!(compression, Some(6) | Some(7)) {
            if let (Some(offset), Some(length)) = (strip_offsets, strip_counts) {
                self.record_candidate(offset, length);
            }
        }

        let next = read_u32(bytes, endian, next_at)?;
        links.next_ifd = if next == 0 { None } else { Some(next) };
        Some(links)
    }

    /// Append the u32 array behind a LONG/IFD entry, using the standard TIFF rule that
    /// up to 4 bytes live in the entry itself. Bounded by MAX_IFDS.
    fn collect_u32_values(&self, value_at: usize, count: u32, out: &mut Vec<u32>) {
        if count == 0 || count > MAX_IFD_ENTRIES {
            return;
        }
        let Ok(bytes_len) = usize::try_from(count) else { return };
        let Some(total) = bytes_len.checked_mul(4) else { return };
        let at = if total <= 4 {
            value_at
        } else {
            let Some(offset) = read_u32(self.bytes, self.endian, value_at) else { return };
            let Ok(offset) = usize::try_from(offset) else { return };
            offset
        };
        let Some(end) = at.checked_add(total) else { return };
        if end > self.bytes.len() {
            return;
        }
        for index in 0..bytes_len {
            if out.len() >= MAX_IFDS {
                return;
            }
            if let Some(value) = read_u32(self.bytes, self.endian, at + index * 4) {
                out.push(value);
            }
        }
    }

    fn record_candidate(&mut self, offset: u64, length: u64) {
        let Some((start, len)) = candidate_bounds(self.bytes, offset, length) else { return };
        if self.best.map_or(true, |(_, best_len)| len > best_len) {
            self.best = Some((start, len));
        }
    }
}
