//! Portable EXIF summary (docs/IMAGE-PIPELINE.md §4 and §7 slice (f)).
//!
//! Bytes in, JSON bytes out, with no file-system access and no policy: a
//! headless host can fill `photos.exif_json` without ImageIO. The Mac's ImageIO
//! reader (`Sources/PhotoCullCore/Exif.swift`) is untouched — its
//! `captureDate` names Ingest folders and must not move.
//!
//! **Containers.** JPEG (`APP1 Exif\0\0`) and the TIFF-based RAW containers
//! `raw.rs` already recognises (DNG, NEF, ARW, PEF, CR2; RW2's `0x55` and ORF's
//! `0x4F52`/`0x5352` TIFF magic are normalised to `42` on a capped copy so the
//! TIFF reader can walk their IFD0 and EXIF IFD). For RAF the EXIF of the
//! embedded preview JPEG is read. **CR3 (ISO BMFF) returns an empty summary**:
//! its EXIF sits in vendor boxes this core does not parse, and an empty answer
//! is better than a guessed one. Anything that is neither a JPEG, one of those
//! RAW containers, nor a CR3 container is `Error::Unsupported`.
//!
//! **Hardening.** Parsing is delegated to `kamadak-exif` (safe Rust, bounded,
//! loop-detected). This module never indexes untrusted offsets itself, copies
//! at most [`MAX_TIFF_BYTES`] of a TIFF container, and catches panics, so
//! hostile input cannot take the caller down.

use std::io::Cursor;
use std::panic::{catch_unwind, AssertUnwindSafe};

use exif::{In, Tag, Value};

use crate::{Error, Result};

/// Hard cap on the TIFF bytes copied and handed to the EXIF reader. Real
/// cameras put IFD0 and the EXIF IFD in the first block; beyond this the copy
/// is truncated and the parse simply yields nothing.
const MAX_TIFF_BYTES: usize = 16 * 1024 * 1024;

/// The portable EXIF fields (all optional except `is_raw`), in the same
/// vocabulary as the Mac's `PhotoInfo`. No Swift types: this stays pure Rust.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct ExifSummary {
    pub make: Option<String>,
    pub model: Option<String>,
    pub lens_model: Option<String>,
    pub iso: Option<u32>,
    /// ExposureTime as the camera wrote it, already reduced: `(1, 250)`.
    pub exposure_time: Option<(u32, u32)>,
    pub exposure_seconds: Option<f64>,
    pub f_number: Option<f64>,
    pub focal_length_mm: Option<f64>,
    /// `YYYY-MM-DDTHH:MM:SS`, plus OffsetTimeOriginal when it is valid.
    pub date_time_original: Option<String>,
    /// EXIF orientation 1...8, when present (or inherited from a RAW container).
    pub orientation: Option<u8>,
    /// Oriented pixel size, from `probe`; omitted when the bytes have no
    /// decodable image (a TIFF-based RAW without an embedded JPEG, for example).
    pub pixel_width: Option<u32>,
    pub pixel_height: Option<u32>,
    pub is_raw: bool,
}

impl ExifSummary {
    /// Compact JSON with a fixed key order and absent fields omitted. Hand
    /// written on purpose: no serde dependency, and the shape is an ABI for
    /// `photos.exif_json`.
    pub fn to_json(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(192);
        out.push(b'{');
        let mut first = true;
        if let Some(make) = &self.make {
            json_string(&mut out, &mut first, "make", make);
        }
        if let Some(model) = &self.model {
            json_string(&mut out, &mut first, "model", model);
        }
        if let Some(lens) = &self.lens_model {
            json_string(&mut out, &mut first, "lens_model", lens);
        }
        if let Some(iso) = self.iso {
            json_number(&mut out, &mut first, "iso", &iso.to_string());
        }
        if let Some((num, denom)) = self.exposure_time {
            if denom > 0 && num > 0 {
                json_string(
                    &mut out,
                    &mut first,
                    "exposure_time",
                    &rational_display(num, denom),
                );
                if let Some(seconds) = self.exposure_seconds {
                    json_number(&mut out, &mut first, "exposure_time_seconds", &seconds.to_string());
                }
            }
        }
        if let Some(f_number) = self.f_number {
            json_number(&mut out, &mut first, "f_number", &f_number.to_string());
        }
        if let Some(focal) = self.focal_length_mm {
            json_number(&mut out, &mut first, "focal_length_mm", &focal.to_string());
        }
        if let Some(date) = &self.date_time_original {
            json_string(&mut out, &mut first, "date_time_original", date);
        }
        if let Some(orientation) = self.orientation {
            json_number(&mut out, &mut first, "orientation", &orientation.to_string());
        }
        if let Some(width) = self.pixel_width {
            json_number(&mut out, &mut first, "pixel_width", &width.to_string());
        }
        if let Some(height) = self.pixel_height {
            json_number(&mut out, &mut first, "pixel_height", &height.to_string());
        }
        json_bool(&mut out, &mut first, "is_raw", self.is_raw);
        out.push(b'}');
        out
    }
}

/// Summarise the EXIF of a JPEG, a RAW's EXIF, or a CR3 (empty summary).
/// `Err` only when the bytes are none of those containers.
pub fn exif_summary(bytes: &[u8]) -> Result<ExifSummary> {
    catch_unwind(AssertUnwindSafe(|| summarize(bytes))).unwrap_or(Err(Error::Internal))
}

fn summarize(bytes: &[u8]) -> Result<ExifSummary> {
    let is_jpeg = bytes.starts_with(&[0xFF, 0xD8]);
    let is_raf = crate::raw::is_raf(bytes);
    let is_tiff_raw = !is_jpeg && !is_raf && crate::raw::looks_like_raw(bytes);
    let is_cr3 = !is_jpeg && looks_like_cr3(bytes);
    if !is_jpeg && !is_raf && !is_tiff_raw && !is_cr3 {
        return Err(Error::Unsupported);
    }

    let mut summary = ExifSummary { is_raw: is_raf || is_tiff_raw || is_cr3, ..ExifSummary::default() };
    if is_cr3 {
        // Documented in the module comment: the vendor boxes are not read.
        return Ok(summary);
    }

    // The oriented size is the probe's answer (docs §4: metadata single-sourced
    // with the preview path). A RAW whose embedded JPEG is missing has none.
    let probed = if let Ok(probe) = crate::probe(bytes) {
        summary.pixel_width = Some(probe.oriented_width);
        summary.pixel_height = Some(probe.oriented_height);
        if probe.orientation > 1 {
            summary.orientation = Some(probe.orientation);
        }
        true
    } else {
        false
    };

    let parsed = if is_jpeg {
        read_jpeg_exif(bytes)
    } else if is_raf {
        crate::raw::embedded_jpeg(bytes).and_then(|embedded| read_jpeg_exif(embedded.jpeg))
    } else {
        read_tiff_exif(bytes)
    };
    if let Some(exif) = parsed {
        fill(&mut summary, &exif, probed);
    }
    Ok(summary)
}

/// CR3 is ISO BMFF: a 4-byte box size, `ftyp`, then the major brand.
fn looks_like_cr3(bytes: &[u8]) -> bool {
    bytes.get(4..12) == Some(b"ftypcrx " as &[u8])
}

fn reader() -> exif::Reader {
    let mut reader = exif::Reader::new();
    // A partially-parsed EXIF still carries usable fields; a truncated or
    // hostile file must not turn into an error.
    reader.continue_on_error(true);
    reader
}

/// Parse a JPEG container's APP1. `None` means "no EXIF", not "broken".
fn read_jpeg_exif(jpeg: &[u8]) -> Option<exif::Exif> {
    let mut cursor = Cursor::new(jpeg);
    match reader().read_from_container(&mut cursor) {
        Ok(exif) => Some(exif),
        Err(error) => error.distill_partial_result(|_| {}).ok(),
    }
}

/// Parse a TIFF-based RAW. `raw.rs` has already recognised the container; the
/// copy is capped, and a TIFF magic this reader does not know (RW2's 85, ORF's
/// `RO`/`RS`) is normalised to 42 so the standard IFD walk still applies.
fn read_tiff_exif(bytes: &[u8]) -> Option<exif::Exif> {
    let len = bytes.len().min(MAX_TIFF_BYTES);
    let mut data = bytes.get(..len)?.to_vec();
    let little_endian = data.starts_with(b"II");
    if !little_endian && !data.starts_with(b"MM") {
        return None;
    }
    if data.len() < 4 {
        return None;
    }
    let standard = if little_endian {
        data[2] == 42 && data[3] == 0
    } else {
        data[2] == 0 && data[3] == 42
    };
    if !standard {
        if little_endian {
            data[2] = 42;
            data[3] = 0;
        } else {
            data[2] = 0;
            data[3] = 42;
        }
    }
    match reader().read_raw(data) {
        Ok(exif) => Some(exif),
        Err(error) => error.distill_partial_result(|_| {}).ok(),
    }
}

fn fill(summary: &mut ExifSummary, exif: &exif::Exif, probed: bool) {
    summary.make = text(exif, Tag::Make);
    summary.model = text(exif, Tag::Model);
    summary.lens_model = text(exif, Tag::LensModel);
    summary.iso = number(exif, Tag::PhotographicSensitivity)
        .filter(|value| *value >= 1.0 && *value <= f64::from(u32::MAX))
        .map(|value| value as u32);
    summary.f_number = number(exif, Tag::FNumber).filter(|value| *value > 0.0);
    summary.focal_length_mm = number(exif, Tag::FocalLength).filter(|value| *value > 0.0);

    if let Some(field) = exif.get_field(Tag::ExposureTime, In::PRIMARY) {
        if let Some((num, denom)) = rational(&field.value) {
            if num > 0 && denom > 0 {
                let (num, denom) = reduce(num, denom);
                summary.exposure_time = Some((num, denom));
                summary.exposure_seconds = Some(f64::from(num) / f64::from(denom));
            }
        }
    }

    // Orientation is the probe's when it answered, so it always agrees with
    // the oriented pixel size; the EXIF tag is only the fallback.
    if let Some(field) = exif.get_field(Tag::Orientation, In::PRIMARY) {
        if let Some(value) = uint(&field.value).filter(|value| (1..=8).contains(value)) {
            summary.orientation = Some(if probed {
                summary.orientation.unwrap_or(1)
            } else {
                value as u8
            });
        }
    }

    if let Some(raw) = text(exif, Tag::DateTimeOriginal) {
        if let Some(iso) = iso_datetime(&raw) {
            let offset = text(exif, Tag::OffsetTimeOriginal).filter(|value| valid_offset(value));
            summary.date_time_original = Some(match offset {
                Some(offset) => iso + &offset,
                None => iso,
            });
        }
    }

    // No embedded preview to probe (a TIFF-based RAW can lack one): the EXIF's
    // own dimensions are the only size there is.
    if summary.pixel_width.is_none() || summary.pixel_height.is_none() {
        let width = number(exif, Tag::PixelXDimension)
            .or_else(|| number(exif, Tag::ImageWidth))
            .filter(|value| *value >= 1.0 && *value <= f64::from(u32::MAX));
        let height = number(exif, Tag::PixelYDimension)
            .or_else(|| number(exif, Tag::ImageLength))
            .filter(|value| *value >= 1.0 && *value <= f64::from(u32::MAX));
        if let (Some(width), Some(height)) = (width, height) {
            let (width, height) = crate::orient::oriented_size(
                width as u32,
                height as u32,
                summary.orientation.unwrap_or(1),
            );
            summary.pixel_width = Some(width);
            summary.pixel_height = Some(height);
        }
    }
}

/// The first value of a field, as an integer.
fn uint(value: &Value) -> Option<u32> {
    match value {
        Value::Byte(values) => values.first().map(|v| u32::from(*v)),
        Value::Short(values) => values.first().map(|v| u32::from(*v)),
        Value::Long(values) => values.first().copied(),
        _ => None,
    }
}

/// The first value of a field, as a finite float.
fn number(exif: &exif::Exif, tag: Tag) -> Option<f64> {
    let field = exif.get_field(tag, In::PRIMARY)?;
    let value = match &field.value {
        Value::Byte(values) => values.first().map(|v| f64::from(*v)),
        Value::Short(values) => values.first().map(|v| f64::from(*v)),
        Value::Long(values) => values.first().map(|v| f64::from(*v)),
        Value::Rational(values) => values
            .first()
            .filter(|r| r.denom != 0)
            .map(|r| f64::from(r.num) / f64::from(r.denom)),
        Value::SRational(values) => values
            .first()
            .filter(|r| r.denom != 0)
            .map(|r| f64::from(r.num) / f64::from(r.denom)),
        _ => None,
    }?;
    value.is_finite().then_some(value)
}

fn rational(value: &Value) -> Option<(u32, u32)> {
    match value {
        Value::Rational(values) => values.first().map(|r| (r.num, r.denom)),
        _ => None,
    }
}

/// The first ASCII value, NUL/whitespace trimmed, non-UTF-8 bytes replaced.
fn text(exif: &exif::Exif, tag: Tag) -> Option<String> {
    let field = exif.get_field(tag, In::PRIMARY)?;
    let Value::Ascii(parts) = &field.value else { return None };
    let bytes = parts.first()?;
    let text = String::from_utf8_lossy(bytes);
    let trimmed = text.trim_matches(|c: char| c == '\0' || c.is_whitespace());
    (!trimmed.is_empty()).then(|| trimmed.to_string())
}

fn reduce(mut num: u32, mut denom: u32) -> (u32, u32) {
    let gcd = {
        let (mut a, mut b) = (num, denom);
        while b != 0 {
            (a, b) = (b, a % b);
        }
        a.max(1)
    };
    num /= gcd;
    denom /= gcd;
    (num, denom)
}

fn rational_display(num: u32, denom: u32) -> String {
    if denom == 1 {
        num.to_string()
    } else {
        format!("{num}/{denom}")
    }
}

/// "2026:12:06 10:00:00" -> "2026-12-06T10:00:00"; anything else is omitted.
fn iso_datetime(raw: &str) -> Option<String> {
    let bytes = raw.as_bytes();
    let separators = [(4, b':'), (7, b':'), (10, b' '), (13, b':'), (16, b':')];
    if bytes.len() < 19 || separators.iter().any(|(at, want)| bytes.get(*at) != Some(want)) {
        return None;
    }
    let digits = [(0, 4), (5, 7), (8, 10), (11, 13), (14, 16), (17, 19)];
    if digits
        .iter()
        .any(|(start, end)| !bytes.get(*start..*end).is_some_and(|v| v.iter().all(u8::is_ascii_digit)))
    {
        return None;
    }
    let part = |start: usize, end: usize| raw.get(start..end);
    Some(format!(
        "{}-{}-{}T{}:{}:{}",
        part(0, 4)?,
        part(5, 7)?,
        part(8, 10)?,
        part(11, 13)?,
        part(14, 16)?,
        part(17, 19)?,
    ))
}

/// "+02:00" / "-05:00"; a malformed offset is dropped, not guessed.
fn valid_offset(value: &str) -> bool {
    let bytes = value.as_bytes();
    bytes.len() == 6
        && matches!(bytes[0], b'+' | b'-')
        && bytes[3] == b':'
        && bytes[1..3].iter().all(u8::is_ascii_digit)
        && bytes[4..6].iter().all(u8::is_ascii_digit)
        && value[1..3].parse::<u8>().is_ok_and(|hours| hours <= 14)
        && value[4..6].parse::<u8>().is_ok_and(|minutes| minutes < 60)
}

// ---------------------------------------------------------------------------
// Hand-written JSON (stable key order, nulls omitted, compact)

fn json_key(out: &mut Vec<u8>, first: &mut bool, key: &str) {
    if !*first {
        out.push(b',');
    }
    *first = false;
    out.push(b'"');
    out.extend_from_slice(key.as_bytes());
    out.extend_from_slice(b"\":");
}

fn json_string(out: &mut Vec<u8>, first: &mut bool, key: &str, value: &str) {
    json_key(out, first, key);
    push_escaped(out, value);
}

fn json_number(out: &mut Vec<u8>, first: &mut bool, key: &str, value: &str) {
    json_key(out, first, key);
    out.extend_from_slice(value.as_bytes());
}

fn json_bool(out: &mut Vec<u8>, first: &mut bool, key: &str, value: bool) {
    json_key(out, first, key);
    out.extend_from_slice(if value { b"true" } else { b"false" });
}

fn push_escaped(out: &mut Vec<u8>, value: &str) {
    out.push(b'"');
    for c in value.chars() {
        match c {
            '"' => out.extend_from_slice(b"\\\""),
            '\\' => out.extend_from_slice(b"\\\\"),
            '\n' => out.extend_from_slice(b"\\n"),
            '\r' => out.extend_from_slice(b"\\r"),
            '\t' => out.extend_from_slice(b"\\t"),
            '\u{08}' => out.extend_from_slice(b"\\b"),
            '\u{0C}' => out.extend_from_slice(b"\\f"),
            c if (c as u32) < 0x20 => {
                out.extend_from_slice(format!("\\u{:04x}", c as u32).as_bytes());
            }
            c => {
                let mut buffer = [0u8; 4];
                out.extend_from_slice(c.encode_utf8(&mut buffer).as_bytes());
            }
        }
    }
    out.push(b'"');
}
