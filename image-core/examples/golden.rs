//! Golden-hash check for image-core (docs/IMAGE-PIPELINE.md §5, "Verification").
//!
//! Every input is generated here, in code: JPEGs at a few sizes (odd ones
//! included, and two that hit the 1/8 and 1/2 DCT-scaling preview branches) with
//! each EXIF orientation, an Orientation stored as a LONG, an EXIF that restates
//! the image size, a Display P3 ICC source, an Adobe RGB (InteropIndex "R03")
//! source, and three synthetic RAW containers. They go through `probe`,
//! `preview`, `render`, `render_rgba`, `crop_rect`, `cover_scale` and the
//! portable EXIF summary, and every result is hashed with SHA-256. The hashes are
//! committed in
//! `image-core/golden.txt`, so any byte-level change becomes a visible, deliberate
//! event: bump `RENDER_VERSION`, regenerate the file, and say why in the commit.
//!
//! Usage (from the repository root):
//!   cargo run --release --locked --example golden -- --check image-core/golden.txt
//!   cargo run --release --locked --example golden -- --write image-core/golden.txt
//!
//! Nothing is read except the golden file, and nothing is written except in
//! `--write` mode, so the check runs unchanged on macOS and in a bare Linux
//! container: no fixture files, no `/System` profiles, no network.

use std::collections::BTreeMap;

use photocull_image::Edit;
use sha2::{Digest, Sha256};

// ---------------------------------------------------------------------------
// Deterministic synthetic pixels

/// A deterministic RGB8 pattern: two gradients, a little grain, and a
/// checkerboard of near-black and near-white blocks so that chroma upsampling
/// and the resamplers have hard edges to disagree about.
fn pattern(width: u32, height: u32, seed: u32) -> Vec<u8> {
    let mut pixels = vec![0u8; width as usize * height as usize * 3];
    for y in 0..height {
        for x in 0..width {
            let i = ((y * width + x) * 3) as usize;
            let gradient_x = (x * 255 + width / 2) / width.max(1);
            let gradient_y = (y * 255 + height / 2) / height.max(1);
            let grain = (x * 13 + y * 37 + seed * 101) % 97;
            let (mut r, mut g) = ((gradient_x + grain) / 2, (gradient_y + 97 - grain) / 2);
            let b = (x * 3 + y * 5 + seed * 29) % 256;
            match ((x / 9) + (y / 6) + seed) % 4 {
                0 => (r, g) = (4, 6),
                2 => (r, g) = (250, 246),
                _ => {}
            }
            pixels[i] = r as u8;
            pixels[i + 1] = g as u8;
            pixels[i + 2] = b as u8;
        }
    }
    pixels
}

/// The same idea in RGBA8, with a varying alpha, for `render_rgba` and the
/// band-count check.
fn pattern_rgba(width: u32, height: u32, seed: u32) -> Vec<u8> {
    let rgb = pattern(width, height, seed);
    let mut pixels = vec![0u8; width as usize * height as usize * 4];
    for (index, source) in rgb.chunks_exact(3).enumerate() {
        let (x, y) = (index as u32 % width, index as u32 / width);
        pixels[index * 4..index * 4 + 3].copy_from_slice(source);
        pixels[index * 4 + 3] = ((x * 5 + y * 3 + 40) % 256) as u8;
    }
    pixels
}

// ---------------------------------------------------------------------------
// A tiny little-endian TIFF/EXIF writer

/// One IFD entry. `value` is stored inline when it fits in four bytes;
/// otherwise `offset` points at it in the data area.
struct Entry {
    tag: u16,
    typ: u16,
    count: u32,
    value: Vec<u8>,
    offset: Option<u32>,
}

impl Entry {
    fn new(tag: u16, typ: u16, value: Vec<u8>, count: u32) -> Entry {
        Entry { tag, typ, count, value, offset: None }
    }
}

fn short_entry(tag: u16, value: u16) -> Entry {
    Entry::new(tag, 3, value.to_le_bytes().to_vec(), 1)
}

fn long_entry(tag: u16, value: u32) -> Entry {
    Entry::new(tag, 4, value.to_le_bytes().to_vec(), 1)
}

fn ascii_entry(tag: u16, text: &str) -> Entry {
    let mut value = text.as_bytes().to_vec();
    value.push(0);
    let count = value.len() as u32;
    Entry::new(tag, 2, value, count)
}

/// An unsigned RATIONAL count 1 (type 5), as ExposureTime/FNumber/FocalLength.
fn rational_entry(tag: u16, num: u32, denom: u32) -> Entry {
    let mut value = Vec::with_capacity(8);
    value.extend_from_slice(&num.to_le_bytes());
    value.extend_from_slice(&denom.to_le_bytes());
    Entry::new(tag, 5, value, 1)
}

fn ifd_size(entries: &[Entry]) -> u32 {
    2 + 12 * entries.len() as u32 + 4
}

fn write_ifd(out: &mut Vec<u8>, entries: &[Entry], next: u32) {
    out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
    for entry in entries {
        out.extend_from_slice(&entry.tag.to_le_bytes());
        out.extend_from_slice(&entry.typ.to_le_bytes());
        out.extend_from_slice(&entry.count.to_le_bytes());
        match entry.offset {
            Some(offset) => out.extend_from_slice(&offset.to_le_bytes()),
            None => {
                let mut field = [0u8; 4];
                field[..entry.value.len()].copy_from_slice(&entry.value);
                out.extend_from_slice(&field);
            }
        }
    }
    out.extend_from_slice(&next.to_le_bytes());
}

/// Camera tags for the portable EXIF summary inputs. Values are fixed, so the
/// summary JSON (and its hash) is reproducible.
#[derive(Clone, Copy)]
struct CameraTags {
    make: &'static str,
    model: &'static str,
    lens: &'static str,
    iso: u16,
    exposure: (u32, u32),
    f_number: (u32, u32),
    focal_length: (u32, u32),
    offset_time: Option<&'static str>,
}

fn camera_tags() -> CameraTags {
    CameraTags {
        make: "Fujifilm",
        model: "X-T5",
        lens: "XF23mmF2 R WR",
        iso: 400,
        exposure: (1, 250),
        f_number: (28, 10),
        focal_length: (23, 1),
        offset_time: Some("+02:00"),
    }
}

/// Which optional parts a synthetic EXIF block carries.
struct ExifSpec {
    /// EXIF Orientation, when the source has the tag at all.
    orientation: Option<u8>,
    /// Store Orientation as a LONG count 1 rather than a SHORT (some cameras do).
    orientation_long: bool,
    /// InteropIndex "R03" in the interoperability IFD (the Adobe RGB hint).
    adobe_rgb: bool,
    /// An IFD1 with a real thumbnail extent, so the export's "unlink and zero the
    /// thumbnail" rewrite is exercised.
    thumbnail: bool,
    /// IFD0 ImageWidth/ImageLength and the EXIF IFD's
    /// PixelXDimension/PixelYDimension, as the source's own size: an export must
    /// rewrite them to its own.
    dimensions: Option<(u32, u32)>,
    /// The full camera tag set for the portable EXIF summary. `None` keeps the
    /// other synthetic EXIF byte-identical, so no committed hash moves.
    camera: Option<CameraTags>,
}

impl Default for ExifSpec {
    fn default() -> ExifSpec {
        ExifSpec {
            orientation: None,
            orientation_long: false,
            adobe_rgb: false,
            thumbnail: false,
            dimensions: None,
            camera: None,
        }
    }
}

/// The APP1 payload (`Exif\0\0` + a little-endian TIFF block) for `spec`.
fn build_exif(spec: &ExifSpec) -> Vec<u8> {
    let mut ifd0 = match spec.camera {
        Some(camera) => vec![
            ascii_entry(0x010F, camera.make),
            ascii_entry(0x0110, camera.model),
        ],
        None => vec![ascii_entry(0x010F, "PhotoCull Golden")],
    };
    if let Some(orientation) = spec.orientation {
        ifd0.push(if spec.orientation_long {
            long_entry(0x0112, u32::from(orientation))
        } else {
            short_entry(0x0112, u16::from(orientation))
        });
    }
    if let Some((width, height)) = spec.dimensions {
        // SHORTs in IFD0, LONGs in the EXIF IFD: the two forms a rewrite must
        // handle.
        ifd0.push(short_entry(0x0100, width as u16));
        ifd0.push(short_entry(0x0101, height as u16));
    }
    // EXIF IFD pointer; the value is patched once the layout is known.
    ifd0.push(long_entry(0x8769, 0));
    let mut ifd1: Vec<Entry> = if spec.thumbnail {
        // Compression, then the thumbnail extent, patched once the data area is
        // laid out.
        vec![short_entry(0x0103, 6), long_entry(0x0201, 0), long_entry(0x0202, 0)]
    } else {
        Vec::new()
    };
    let mut exif_ifd = vec![ascii_entry(0x9003, "2026:12:06 10:00:00")];
    if let Some(camera) = spec.camera {
        exif_ifd.push(short_entry(0x8827, camera.iso));
        exif_ifd.push(rational_entry(0x829A, camera.exposure.0, camera.exposure.1));
        exif_ifd.push(rational_entry(0x829D, camera.f_number.0, camera.f_number.1));
        exif_ifd.push(rational_entry(0x920A, camera.focal_length.0, camera.focal_length.1));
        exif_ifd.push(ascii_entry(0xA434, camera.lens));
        if let Some(offset) = camera.offset_time {
            exif_ifd.push(ascii_entry(0x9011, offset));
        }
    }
    if let Some((width, height)) = spec.dimensions {
        exif_ifd.push(long_entry(0xA002, width));
        exif_ifd.push(long_entry(0xA003, height));
    }
    let mut interop: Vec<Entry> = Vec::new();
    if spec.adobe_rgb {
        exif_ifd.push(long_entry(0xA005, 0));
        interop.push(ascii_entry(0x0001, "R03"));
    }

    // File order: IFD0, IFD1 (if any), the EXIF IFD, the interoperability IFD,
    // then the data area for values longer than four bytes.
    let ifd0_offset = 8u32;
    let ifd1_offset = ifd0_offset + ifd_size(&ifd0);
    let ifd1_size = if spec.thumbnail { ifd_size(&ifd1) } else { 0 };
    let exif_offset = ifd1_offset + ifd1_size;
    let interop_offset = exif_offset + ifd_size(&exif_ifd);
    let interop_size = if spec.adobe_rgb { ifd_size(&interop) } else { 0 };
    let mut cursor = interop_offset + interop_size;

    // Patch the two IFD pointers.
    for entry in ifd0.iter_mut().filter(|entry| entry.tag == 0x8769) {
        entry.value = exif_offset.to_le_bytes().to_vec();
    }
    for entry in exif_ifd.iter_mut().filter(|entry| entry.tag == 0xA005) {
        entry.value = interop_offset.to_le_bytes().to_vec();
    }

    // Sort each IFD by tag (TIFF asks for it) and lay the long values out.
    let mut data = Vec::new();
    for block in [&mut ifd0, &mut ifd1, &mut exif_ifd, &mut interop] {
        block.sort_by_key(|entry| entry.tag);
        for entry in block.iter_mut() {
            if entry.value.len() > 4 {
                entry.offset = Some(cursor);
                cursor += entry.value.len() as u32;
                data.extend_from_slice(&entry.value);
                if entry.value.len() % 2 == 1 {
                    // Keep the data area word-aligned, as TIFF wants.
                    data.push(0);
                    cursor += 1;
                }
            }
        }
    }

    // The thumbnail those extent tags point at: a blob at the end of the data
    // area, so unlinking IFD1 has bytes to zero.
    if spec.thumbnail {
        let blob: Vec<u8> = (0..64u32).map(|i| (i * 37 + 11) as u8).collect();
        for entry in ifd1.iter_mut() {
            match entry.tag {
                0x0201 => entry.value = cursor.to_le_bytes().to_vec(),
                0x0202 => entry.value = (blob.len() as u32).to_le_bytes().to_vec(),
                _ => {}
            }
        }
        data.extend_from_slice(&blob);
        cursor += blob.len() as u32;
    }

    let mut tiff = Vec::with_capacity(cursor as usize);
    tiff.extend_from_slice(b"II");
    tiff.extend_from_slice(&42u16.to_le_bytes());
    tiff.extend_from_slice(&ifd0_offset.to_le_bytes());
    write_ifd(&mut tiff, &ifd0, if spec.thumbnail { ifd1_offset } else { 0 });
    if spec.thumbnail {
        write_ifd(&mut tiff, &ifd1, 0);
    }
    write_ifd(&mut tiff, &exif_ifd, 0);
    if spec.adobe_rgb {
        write_ifd(&mut tiff, &interop, 0);
    }
    tiff.extend_from_slice(&data);
    let mut payload = b"Exif\0\0".to_vec();
    payload.extend_from_slice(&tiff);
    payload
}

/// An EXIF whose Orientation is a LONG count 1, as some cameras write it.
fn exif_long_orientation(orientation: u8) -> Vec<u8> {
    build_exif(&ExifSpec {
        orientation: Some(orientation),
        orientation_long: true,
        ..ExifSpec::default()
    })
}

/// An EXIF that restates the source's own size and carries a thumbnail, so an
/// export has to rewrite the size tags and zero the thumbnail.
fn exif_with_dimensions(width: u32, height: u32, orientation: u8) -> Vec<u8> {
    build_exif(&ExifSpec {
        orientation: Some(orientation),
        thumbnail: true,
        dimensions: Some((width, height)),
        ..ExifSpec::default()
    })
}

/// An EXIF with the full camera tag set the portable summary reports.
fn exif_with_camera(orientation: Option<u8>) -> Vec<u8> {
    build_exif(&ExifSpec {
        orientation,
        camera: Some(camera_tags()),
        ..ExifSpec::default()
    })
}

// ---------------------------------------------------------------------------
// A synthetic Display P3 ICC profile

/// s15Fixed16Number of a decimal literal.
fn fixed(value: f64) -> i32 {
    (value * 65536.0).round() as i32
}

fn sf32(value: f64) -> [u8; 4] {
    fixed(value).to_be_bytes()
}

/// An `XYZ ` tag for three fractional values.
fn xyz_tag(values: [f64; 3]) -> Vec<u8> {
    let mut tag = b"XYZ \0\0\0\0".to_vec();
    for value in values {
        tag.extend_from_slice(&sf32(value));
    }
    tag
}

/// A `para` type-4 tag (the piecewise sRGB curve), the form Display P3's real
/// profile uses.
fn srgb_curve_tag() -> Vec<u8> {
    let mut tag = Vec::with_capacity(40);
    tag.extend_from_slice(b"para\0\0\0\0");
    tag.extend_from_slice(&4u16.to_be_bytes()); // function type 4
    tag.extend_from_slice(&[0, 0]);
    for value in [2.4, 1.0 / 1.055, 0.055 / 1.055, 1.0 / 12.92, 0.040_45, 0.0, 0.0] {
        tag.extend_from_slice(&sf32(value));
    }
    tag
}

/// A Display P3 ICC profile, built in code so the check needs no system file.
/// Padded past one APP2 chunk on purpose, so the chunked ICC copy is exercised
/// (65 519 bytes is the most one segment carries).
fn display_p3_icc() -> Vec<u8> {
    // Display P3's colourants, D50-adapted, as the real profile stores them.
    let mut tags: Vec<(&[u8; 4], Vec<u8>)> = vec![
        (b"bXYZ", xyz_tag([0.157_130, 0.066_570, 0.784_060])),
        (b"bTRC", srgb_curve_tag()),
        (b"gXYZ", xyz_tag([0.291_970, 0.692_240, 0.041_880])),
        (b"gTRC", srgb_curve_tag()),
        (b"rXYZ", xyz_tag([0.515_100, 0.241_200, -0.001_050])),
        (b"rTRC", srgb_curve_tag()),
        (b"wtpt", xyz_tag([0.964_200, 1.0, 0.824_900])),
    ];
    // A description, as a `text` tag, sized to force two APP2 segments. The core
    // never reads it; only its length matters here.
    let mut description = b"text\0\0\0\0".to_vec();
    description.extend_from_slice(b"PhotoCull golden synthetic Display P3\0");
    description.resize(70_000, b' ');
    tags.push((b"desc", description));
    tags.sort_by(|a, b| a.0.cmp(b.0));

    let table_start = 128 + 4;
    let data_start = table_start + 12 * tags.len();
    let mut profile = vec![0u8; 128];
    let mut table = Vec::with_capacity(4 + 12 * tags.len());
    table.extend_from_slice(&(tags.len() as u32).to_be_bytes());
    let mut data = Vec::new();
    for (signature, tag) in &tags {
        table.extend_from_slice(*signature);
        table.extend_from_slice(&((data_start + data.len()) as u32).to_be_bytes());
        table.extend_from_slice(&(tag.len() as u32).to_be_bytes());
        data.extend_from_slice(tag);
        while data.len() % 4 != 0 {
            data.push(0);
        }
    }
    let size = (data_start + data.len()) as u32;
    profile[..4].copy_from_slice(&size.to_be_bytes());
    profile[4..8].copy_from_slice(b"phtc"); // CMM: irrelevant, just present
    profile[8..12].copy_from_slice(&[4, 0x30, 0, 0]); // version 4.3
    profile[12..16].copy_from_slice(b"mntr"); // display profile
    profile[16..20].copy_from_slice(b"RGB ");
    profile[20..24].copy_from_slice(b"XYZ ");
    for (index, value) in [2026u16, 12, 6, 10, 0, 0].iter().enumerate() {
        profile[24 + index * 2..26 + index * 2].copy_from_slice(&value.to_be_bytes());
    }
    profile[36..40].copy_from_slice(b"acsp");
    for (index, value) in [0.964_200f64, 1.0, 0.824_900].iter().enumerate() {
        profile[68 + index * 4..72 + index * 4].copy_from_slice(&sf32(*value));
    }
    profile.extend_from_slice(&table);
    profile.extend_from_slice(&data);
    profile
}

/// A synthetic sRGB ICC profile (D50-adapted sRGB primaries + sRGB TRC) so the
/// golden check verifies the `AlreadySrgb` fast path: previews must match an
/// untagged JPEG of the same pixels byte for byte.
fn srgb_icc() -> Vec<u8> {
    let mut tags: Vec<(&[u8; 4], Vec<u8>)> = vec![
        (b"bXYZ", xyz_tag([0.143_080_4, 0.060_616_9, 0.714_173_3])),
        (b"bTRC", srgb_curve_tag()),
        (b"gXYZ", xyz_tag([0.385_064_9, 0.716_878_6, 0.097_104_5])),
        (b"gTRC", srgb_curve_tag()),
        (b"rXYZ", xyz_tag([0.436_074_7, 0.222_504_5, 0.013_932_2])),
        (b"rTRC", srgb_curve_tag()),
        (b"wtpt", xyz_tag([0.964_200, 1.0, 0.824_900])),
    ];
    tags.sort_by(|a, b| a.0.cmp(b.0));

    let table_start = 128 + 4;
    let data_start = table_start + 12 * tags.len();
    let mut profile = vec![0u8; 128];
    let mut table = Vec::with_capacity(4 + 12 * tags.len());
    table.extend_from_slice(&(tags.len() as u32).to_be_bytes());
    let mut data = Vec::new();
    for (signature, tag) in &tags {
        table.extend_from_slice(*signature);
        table.extend_from_slice(&((data_start + data.len()) as u32).to_be_bytes());
        table.extend_from_slice(&(tag.len() as u32).to_be_bytes());
        data.extend_from_slice(tag);
        while data.len() % 4 != 0 {
            data.push(0);
        }
    }
    let size = (data_start + data.len()) as u32;
    profile[..4].copy_from_slice(&size.to_be_bytes());
    profile[4..8].copy_from_slice(b"phtc");
    profile[8..12].copy_from_slice(&[4, 0x30, 0, 0]);
    profile[12..16].copy_from_slice(b"mntr");
    profile[16..20].copy_from_slice(b"RGB ");
    profile[20..24].copy_from_slice(b"XYZ ");
    for (index, value) in [2026u16, 12, 6, 10, 0, 0].iter().enumerate() {
        profile[24 + index * 2..26 + index * 2].copy_from_slice(&value.to_be_bytes());
    }
    profile[36..40].copy_from_slice(b"acsp");
    for (index, value) in [0.964_200f64, 1.0, 0.824_900].iter().enumerate() {
        profile[68 + index * 4..72 + index * 4].copy_from_slice(&sf32(*value));
    }
    profile.extend_from_slice(&table);
    profile.extend_from_slice(&data);
    profile
}

/// Move all DHT (0xC4) segments in a JPEG ahead of SOF0 (0xC0), matching
/// cameras that emit Huffman tables before the frame header in RAW previews.
fn move_dht_before_sof0(jpeg: &[u8]) -> Vec<u8> {
    assert_eq!(&jpeg[..2], &[0xFF, 0xD8]);
    let mut before_sof = Vec::new();
    let mut dht_segments = Vec::new();
    let mut from_sof = Vec::new();
    let mut seen_sof = false;
    let mut i = 2;
    while i + 1 < jpeg.len() && jpeg[i] == 0xFF {
        let marker = jpeg[i + 1];
        if marker == 0xDA {
            from_sof.extend_from_slice(&jpeg[i..]);
            break;
        }
        let len = ((jpeg[i + 2] as usize) << 8) | (jpeg[i + 3] as usize);
        let seg = &jpeg[i..i + 2 + len];
        if marker == 0xC4 {
            dht_segments.extend_from_slice(seg);
        } else if marker == 0xC0 {
            seen_sof = true;
            from_sof.extend_from_slice(seg);
        } else if seen_sof {
            from_sof.extend_from_slice(seg);
        } else {
            before_sof.extend_from_slice(seg);
        }
        i += 2 + len;
    }
    assert!(seen_sof && !dht_segments.is_empty(), "expected SOF0 and DHT segments");
    let mut out = Vec::with_capacity(jpeg.len());
    out.extend_from_slice(&[0xFF, 0xD8]);
    out.extend_from_slice(&before_sof);
    out.extend_from_slice(&dht_segments);
    out.extend_from_slice(&from_sof);
    out
}

// ---------------------------------------------------------------------------
// Synthetic RAW containers

/// A RAF-shaped file: the fixed header fields hold the embedded JPEG's offset
/// and length as big-endian u32 at 84 and 88 (docs §8).
fn raf_container(preview: &[u8]) -> Vec<u8> {
    let start = 128usize;
    let mut out = vec![0u8; start];
    out[..15].copy_from_slice(b"FUJIFILMCCD-RAW");
    out[16..20].copy_from_slice(b"0201");
    out[84..88].copy_from_slice(&(start as u32).to_be_bytes());
    out[88..92].copy_from_slice(&(preview.len() as u32).to_be_bytes());
    out.extend_from_slice(preview);
    out
}

/// A fake LOSSLESS JPEG (SOF3) used as a DNG-shaped file's raw strip: a real
/// raw-data stream is bigger than any preview, and the core must not mistake it
/// for one.
fn fake_lossless_jpeg(length: usize) -> Vec<u8> {
    let mut out = Vec::with_capacity(length);
    out.extend_from_slice(&[0xFF, 0xD8]); // SOI
    out.extend_from_slice(&[0xFF, 0xC3, 0x00, 0x0B]); // SOF3, 11-byte segment
    out.extend_from_slice(&[12, 0x00, 0x40, 0x00, 0x30, 3]); // 12-bit, 64 x 48, 3 comps
    out.extend_from_slice(&[0xFF, 0xD9]); // EOI
    out.resize(length, 0);
    out
}

/// A DNG-shaped TIFF whose IFD0 holds the lossless raw strip and whose SubIFD
/// holds a baseline JPEG preview, which must be the one chosen.
fn dng_container(preview: &[u8]) -> Vec<u8> {
    let raw = fake_lossless_jpeg(4_000);
    let ifd0_offset = 8u32;
    // IFD0: Compression, StripOffsets, StripByteCounts, SubIFDs.
    let ifd0_size = 2 + 4 * 12 + 4;
    let sub_ifd_offset = ifd0_offset + ifd0_size;
    let sub_ifd_size = 2 + 2 * 12 + 4;
    let raw_offset = sub_ifd_offset + sub_ifd_size;
    let preview_offset = raw_offset + raw.len() as u32;

    let ifd0 = vec![
        long_entry(0x0103, 7),              // Compression: new-style JPEG
        long_entry(0x0111, raw_offset),     // StripOffsets
        long_entry(0x0117, raw.len() as u32), // StripByteCounts
        long_entry(0x014A, sub_ifd_offset),  // SubIFDs: the preview IFD
    ];
    let sub_ifd = vec![
        long_entry(0x0201, preview_offset), // JPEGInterchangeFormat
        long_entry(0x0202, preview.len() as u32),
    ];

    let mut out = Vec::new();
    out.extend_from_slice(b"II");
    out.extend_from_slice(&42u16.to_le_bytes());
    out.extend_from_slice(&ifd0_offset.to_le_bytes());
    write_ifd(&mut out, &ifd0, 0);
    write_ifd(&mut out, &sub_ifd, 0);
    out.extend_from_slice(&raw);
    out.extend_from_slice(preview);
    out
}

/// A Panasonic-shaped file: little-endian TIFF with the "IIU\0" magic (85), an
/// IFD0 Orientation, and the JPEG behind `JpgFromRaw` (0x002E).
fn rw2_container(preview: &[u8], orientation: u16) -> Vec<u8> {
    let ifd0_offset = 8u32;
    let ifd0_size = 2 + 2 * 12 + 4;
    let preview_offset = ifd0_offset + ifd0_size;
    let ifd0 = vec![
        // UNDEFINED with a count over 4, so the value field is the offset.
        Entry::new(0x002E, 7, preview_offset.to_le_bytes().to_vec(), preview.len() as u32),
        short_entry(0x0112, orientation),
    ];
    let mut out = Vec::new();
    out.extend_from_slice(b"II");
    out.extend_from_slice(&85u16.to_le_bytes());
    out.extend_from_slice(&ifd0_offset.to_le_bytes());
    write_ifd(&mut out, &ifd0, 0);
    out.extend_from_slice(preview);
    out
}

/// A TIFF-based RAW (NEF/DNG-shaped) with the full camera tag set in IFD0 and
/// an EXIF IFD, plus a JPEG preview behind JPEGInterchangeFormat: exactly the
/// structure `raw.rs` walks and the portable EXIF reader parses.
fn tiff_raw_container(preview: &[u8], camera: &CameraTags, orientation: u16) -> Vec<u8> {
    let ifd0_offset = 8u32;
    let mut ifd0 = vec![
        ascii_entry(0x010F, camera.make),
        ascii_entry(0x0110, camera.model),
        short_entry(0x0112, orientation),
        long_entry(0x8769, 0),
        long_entry(0x0201, 0),                    // JPEGInterchangeFormat
        long_entry(0x0202, preview.len() as u32), // JPEGInterchangeFormatLength
    ];
    let mut exif_ifd = vec![
        short_entry(0x8827, camera.iso),
        rational_entry(0x829A, camera.exposure.0, camera.exposure.1),
        rational_entry(0x829D, camera.f_number.0, camera.f_number.1),
        rational_entry(0x920A, camera.focal_length.0, camera.focal_length.1),
        ascii_entry(0x9003, "2026:12:06 10:00:00"),
        ascii_entry(0xA434, camera.lens),
    ];
    if let Some(offset) = camera.offset_time {
        exif_ifd.push(ascii_entry(0x9011, offset));
    }
    ifd0.sort_by_key(|entry| entry.tag);
    exif_ifd.sort_by_key(|entry| entry.tag);

    let exif_offset = ifd0_offset + ifd_size(&ifd0);
    let mut cursor = exif_offset + ifd_size(&exif_ifd);
    let mut data = Vec::new();
    for block in [&mut ifd0, &mut exif_ifd] {
        for entry in block.iter_mut() {
            if entry.value.len() > 4 {
                entry.offset = Some(cursor);
                cursor += entry.value.len() as u32;
                data.extend_from_slice(&entry.value);
                if entry.value.len() % 2 == 1 {
                    data.push(0);
                    cursor += 1;
                }
            }
        }
    }
    for entry in ifd0.iter_mut() {
        match entry.tag {
            0x8769 => entry.value = exif_offset.to_le_bytes().to_vec(),
            0x0201 => entry.value = cursor.to_le_bytes().to_vec(),
            _ => {}
        }
    }

    let mut out = Vec::new();
    out.extend_from_slice(b"II");
    out.extend_from_slice(&42u16.to_le_bytes());
    out.extend_from_slice(&ifd0_offset.to_le_bytes());
    write_ifd(&mut out, &ifd0, 0);
    write_ifd(&mut out, &exif_ifd, 0);
    out.extend_from_slice(&data);
    out.extend_from_slice(preview);
    out
}

// ---------------------------------------------------------------------------
// Sources

/// Encode a synthetic pattern with the core's own encoder, at camera-like q92.
fn encode(
    width: u32,
    height: u32,
    seed: u32,
    quality: i32,
    exif: Option<&[u8]>,
    icc: Option<&[u8]>,
) -> Vec<u8> {
    let pixels = pattern(width, height, seed);
    photocull_image::encode_test_jpeg(&pixels, width, height, quality, exif, icc)
        .unwrap_or_else(|e| panic!("could not encode the {width}x{height} seed {seed} source: {e:?}"))
}

fn exif_for(orientation: Option<u8>, adobe_rgb: bool, thumbnail: bool) -> Vec<u8> {
    build_exif(&ExifSpec { orientation, adobe_rgb, thumbnail, ..ExifSpec::default() })
}

/// Every synthetic input, in a fixed order.
fn sources() -> Vec<(String, Vec<u8>)> {
    let mut out: Vec<(String, Vec<u8>)> = Vec::new();

    // Sizes: one even, one wide with an odd long edge (so the DCT-scaling rule
    // picks 1/4 for max_edge 256), one small odd, one tiny.
    out.push(("plain".into(), encode(301, 203, 1, 92, None, None)));
    out.push(("wide".into(), encode(1229, 821, 2, 92, None, None)));
    out.push(("odd".into(), encode(41, 27, 3, 92, None, None)));
    out.push(("tiny".into(), encode(17, 11, 4, 92, None, None)));
    // The other two DCT-scaling branches at max_edge 256: a long edge of exactly
    // 2048 decodes at 1/8 (2048 / 8 == 256, the `>=` boundary), 512 at 1/2.
    out.push(("big".into(), encode(2048, 341, 5, 92, None, None)));
    out.push(("half".into(), encode(512, 341, 6, 92, None, None)));
    for orientation in 1..=8u8 {
        out.push((
            format!("orient{orientation}"),
            encode(64, 48, 10 + u32::from(orientation), 92, Some(&exif_for(Some(orientation), false, true)), None),
        ));
    }
    // Orientation as a LONG count 1, and an EXIF that restates the source size:
    // both must come out of an export as Orientation 1 and the export's own size.
    out.push((
        "orient-long6".into(),
        encode(64, 48, 7, 92, Some(&exif_long_orientation(6)), None),
    ));
    out.push(("sized".into(), encode(64, 48, 8, 92, Some(&exif_with_dimensions(64, 48, 1)), None)));
    let p3 = display_p3_icc();
    out.push((
        "p3".into(),
        encode(64, 48, 20, 92, Some(&exif_for(Some(1), false, false)), Some(&p3)),
    ));
    let srgb = srgb_icc();
    out.push((
        "srgb-icc".into(),
        encode(64, 48, 22, 92, Some(&exif_for(Some(1), false, false)), Some(&srgb)),
    ));
    out.push((
        "adobergb".into(),
        encode(64, 48, 21, 92, Some(&exif_for(None, true, false)), None),
    ));

    // RAW containers. The RAF's embedded JPEG carries its own EXIF Orientation
    // (3), which must win; the RW2 preview has none, so the container's IFD0
    // orientation (6) applies; the DNG's preview must beat the larger raw strip;
    // `raf-dht-first` puts DHT (0xC4) ahead of SOF0 like many real cameras do.
    let raf_preview = encode(48, 32, 30, 92, Some(&exif_for(Some(3), false, false)), None);
    out.push(("raf".into(), raf_container(&raf_preview)));
    let raf_dht_preview = move_dht_before_sof0(&raf_preview);
    out.push(("raf-dht-first".into(), raf_container(&raf_dht_preview)));
    let dng_preview = encode(40, 30, 31, 92, None, None);
    out.push(("dng".into(), dng_container(&dng_preview)));
    let rw2_preview = encode(40, 30, 32, 92, None, None);
    out.push(("rw2".into(), rw2_container(&rw2_preview, 6)));

    // Portable EXIF summary inputs: the full camera tag set in a JPEG, in a
    // RAF's embedded preview, and in a TIFF-based RAW's IFD0 + EXIF IFD. They
    // are new sources, so no existing hash moves.
    out.push((
        "exif-full".into(),
        encode(96, 64, 40, 92, Some(&exif_with_camera(Some(6))), None),
    ));
    let raf_exif_preview = encode(48, 32, 41, 92, Some(&exif_with_camera(Some(3))), None);
    out.push(("raf-exif".into(), raf_container(&raf_exif_preview)));
    let tiff_raw_preview = encode(48, 32, 42, 92, None, None);
    out.push(("tiff-raw-exif".into(), tiff_raw_container(&tiff_raw_preview, &camera_tags(), 6)));

    out
}

// ---------------------------------------------------------------------------
// Recording cases

fn sha256(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    let mut hex = String::with_capacity(64);
    for byte in digest {
        hex.push_str(&format!("{byte:02x}"));
    }
    hex
}

/// The case list, in name order.
#[derive(Default)]
struct Recorder {
    cases: BTreeMap<String, String>,
}

impl Recorder {
    fn put(&mut self, name: &str, hash: String) {
        if let Some(previous) = self.cases.insert(name.to_string(), hash) {
            panic!("duplicate case {name} (hash {previous})");
        }
    }

    /// A result that is bytes (a JPEG, a pixel buffer).
    fn bytes(&mut self, name: &str, bytes: &[u8]) {
        self.put(name, sha256(bytes));
    }

    /// A result that is a number, a tuple or an error: hash its canonical text.
    fn text(&mut self, name: &str, text: &str) {
        self.put(name, sha256(text.as_bytes()));
    }

    /// A pixel result plus its dimensions, so a size change cannot hide.
    fn pixels(&mut self, name: &str, width: u32, height: u32, pixels: &[u8]) {
        let mut buffer = Vec::with_capacity(8 + pixels.len());
        buffer.extend_from_slice(&width.to_le_bytes());
        buffer.extend_from_slice(&height.to_le_bytes());
        buffer.extend_from_slice(pixels);
        self.put(name, sha256(&buffer));
    }
}

fn probe_case(recorder: &mut Recorder, name: &str, bytes: &[u8]) {
    let text = match photocull_image::probe(bytes) {
        Ok(probe) => format!(
            "{} {} {} {} {} {} {}",
            probe.width,
            probe.height,
            probe.oriented_width,
            probe.oriented_height,
            probe.orientation,
            probe.has_icc as u8,
            probe.is_raw as u8,
        ),
        Err(error) => format!("error {error:?}"),
    };
    recorder.text(&format!("{name}/probe"), &text);
}

/// The portable EXIF summary's JSON bytes, or the error as canonical text.
fn exif_json_case(recorder: &mut Recorder, name: &str, bytes: &[u8]) {
    match photocull_image::exif_json(bytes) {
        Ok(json) => recorder.bytes(name, &json),
        Err(error) => recorder.text(name, &format!("error {error:?}")),
    }
}

fn preview_case(recorder: &mut Recorder, name: &str, bytes: &[u8], max_edge: u32) {
    let text = match photocull_image::preview(bytes, max_edge) {
        Ok(jpeg) => {
            recorder.bytes(&format!("{name}/preview{max_edge}"), &jpeg);
            return;
        }
        Err(error) => format!("error {error:?}"),
    };
    recorder.text(&format!("{name}/preview{max_edge}"), &text);
}

fn render_case(recorder: &mut Recorder, name: &str, bytes: &[u8], edit: &Edit) {
    match photocull_image::render(bytes, edit) {
        Ok(jpeg) => recorder.bytes(name, &jpeg),
        Err(error) => recorder.text(name, &format!("error {error:?}")),
    }
}

fn rgba_case(
    recorder: &mut Recorder,
    name: &str,
    pixels: &[u8],
    width: u32,
    height: u32,
    edit: &Edit,
) {
    match photocull_image::render_rgba(pixels, width, height, width as usize * 4, edit) {
        Ok((out, out_width, out_height)) => recorder.pixels(name, out_width, out_height, &out),
        Err(error) => recorder.text(name, &format!("error {error:?}")),
    }
}

fn edit(quarter_turns: i32, tilt_degrees: f64, crop: Option<(f64, f64, f64, f64)>) -> Edit {
    Edit { quarter_turns, tilt_degrees, crop }
}

// ---------------------------------------------------------------------------
// The check

fn collect() -> Recorder {
    let mut recorder = Recorder::default();
    let sources = sources();
    let get = |name: &str| -> &[u8] {
        &sources
            .iter()
            .find(|(source, _)| source == name)
            .unwrap_or_else(|| panic!("no {name} source"))
            .1
    };

    // Every source through probe, the portable EXIF summary, and both preview
    // sizes.
    for (name, bytes) in &sources {
        probe_case(&mut recorder, name, bytes);
        exif_json_case(&mut recorder, &format!("{name}/exif"), bytes);
        preview_case(&mut recorder, name, bytes, 256);
        preview_case(&mut recorder, name, bytes, 2048);
    }

    // Not an image at all: a stable error, never a panic. A CR3 container gives
    // the documented empty summary (its vendor boxes are not parsed).
    exif_json_case(&mut recorder, "exif/garbage", &[0x42u8; 4096]);
    let mut cr3 = Vec::new();
    cr3.extend_from_slice(&24u32.to_be_bytes());
    cr3.extend_from_slice(b"ftypcrx ");
    cr3.extend_from_slice(&[0u8; 12]);
    exif_json_case(&mut recorder, "exif/cr3", &cr3);

    // Renders: each quarter turn, the tilts, a crop, and crop + tilt + turn on
    // the plain JPEG; then every EXIF orientation through all three stages at
    // once. A RAW is refused: exports are made from the JPG only.
    let plain = get("plain");
    for (name, case) in [
        ("plain/render-turn0", edit(0, 0.0, None)),
        ("plain/render-turn1", edit(1, 0.0, None)),
        ("plain/render-turn2", edit(2, 0.0, None)),
        ("plain/render-turn3", edit(3, 0.0, None)),
        ("plain/render-turn4", edit(4, 0.0, None)),
        ("plain/render-tilt+3.5", edit(0, 3.5, None)),
        ("plain/render-tilt-3.5", edit(0, -3.5, None)),
        ("plain/render-tilt+45", edit(0, 45.0, None)),
        ("plain/render-tilt-45", edit(0, -45.0, None)),
        ("plain/render-crop", edit(0, 0.0, Some((0.1, 0.2, 0.5, 0.5)))),
        ("plain/render-crop-tilt-turn", edit(3, 12.5, Some((0.2, 0.1, 0.6, 0.75)))),
    ] {
        render_case(&mut recorder, name, plain, &case);
    }
    for orientation in 1..=8u8 {
        let name = format!("orient{orientation}");
        render_case(
            &mut recorder,
            &format!("{name}/render-turn1-tilt2.5-crop"),
            get(&name),
            &edit(1, 2.5, Some((0.125, 0.25, 0.5, 0.5))),
        );
    }
    // A RAW is refused (`PC_UNSUPPORTED`): exports are made from the JPG only, so
    // the caller keeps its own path. All three containers give the same answer,
    // so one case is enough.
    render_case(&mut recorder, "raf/render", get("raf"), &edit(0, 0.0, None));

    // The export metadata policy: the ICC source and the Adobe-RGB hint source
    // through an identity and a crop + turn edit (the profile must survive byte
    // for byte, and the hint must change nothing), and the two EXIF forms the
    // rewrite has to handle.
    // Also assert directly that an embedded sRGB ICC profile takes the fast path
    // (byte-identical preview to an untagged JPEG of the same pixels), and that
    // a RAW with DHT before SOF0 is recognised as a RAW preview.
    let srgb_untagged = encode(64, 48, 22, 92, Some(&exif_for(Some(1), false, false)), None);
    let srgb_prev = photocull_image::preview(get("srgb-icc"), 2048).expect("srgb-icc preview");
    let untagged_prev = photocull_image::preview(&srgb_untagged, 2048).expect("untagged preview");
    assert_eq!(srgb_prev, untagged_prev, "sRGB ICC profile must take the AlreadySrgb fast path");
    let dht_probe = photocull_image::probe(get("raf-dht-first")).expect("raf-dht-first probe");
    assert!(dht_probe.is_raw, "raf-dht-first must probe as a RAW preview");
    for name in ["p3", "srgb-icc", "adobergb"] {
        render_case(&mut recorder, &format!("{name}/render"), get(name), &edit(0, 0.0, None));
    }
    render_case(
        &mut recorder,
        "p3/render-crop-turn",
        get("p3"),
        &edit(1, -6.75, Some((0.25, 0.125, 0.5, 0.5))),
    );
    render_case(&mut recorder, "sized/render-identity", get("sized"), &edit(0, 0.0, None));
    render_case(
        &mut recorder,
        "sized/render-crop-turn",
        get("sized"),
        &edit(3, 4.0, Some((0.125, 0.25, 0.5, 0.5))),
    );
    render_case(&mut recorder, "orient-long6/render", get("orient-long6"), &edit(0, 0.0, None));
    render_case(
        &mut recorder,
        "orient-long6/render-crop-turn",
        get("orient-long6"),
        &edit(1, 3.5, Some((0.25, 0.25, 0.5, 0.5))),
    );
    // The version the preview caches fold in: a bump has to come with a
    // regenerated golden file, and a regenerated file has to come with a reason.
    recorder.text("core/render-version", &photocull_image::RENDER_VERSION.to_string());

    // render_rgba on a synthetic RGBA buffer.
    let rgba = pattern_rgba(97, 61, 5);
    for (name, case) in [
        ("rgba/identity", edit(0, 0.0, None)),
        ("rgba-turn3", edit(3, 0.0, None)),
        ("rgba-tilt3.5", edit(0, 3.5, None)),
        ("rgba-tilt-45", edit(0, -45.0, None)),
        ("rgba-crop", edit(0, 0.0, Some((0.2, 0.15, 0.5, 0.6)))),
        ("rgba-crop-tilt-turn", edit(1, -6.75, Some((0.1, 0.1, 0.7, 0.7)))),
    ] {
        rgba_case(&mut recorder, name, &rgba, 97, 61, &case);
    }

    // The output must not depend on how many bands (threads) render it. Same
    // inputs, three band counts, one hash; a difference is a hard failure.
    for (name, degrees) in [
        ("rgba/bands-tilt3.5", 3.5),
        ("rgba/bands-tilt-45", -45.0),
        ("rgba/bands-tilt12.25", 12.25),
    ] {
        let case = edit(0, degrees, None);
        let results: Vec<(Vec<u8>, u32, u32)> = [0usize, 1, 3, 7]
            .into_iter()
            .map(|bands| {
                photocull_image::render_test_bands(&rgba, 97, 61, 4, 1, &case, bands)
                    .unwrap_or_else(|e| panic!("band render failed for {name}: {e:?}"))
            })
            .collect();
        for other in &results[1..] {
            if other.1 != results[0].1 || other.2 != results[0].2 || other.0 != results[0].0 {
                eprintln!("band count changed the output bytes for {name}");
                std::process::exit(1);
            }
        }
        recorder.pixels(name, results[0].1, results[0].2, &results[0].0);
    }

    // The shared integer geometry the Mac editor and the exporter both use.
    for (name, width, height, rect) in [
        ("crop/6000x4000-full", 6000, 4000, (0.0, 0.0, 1.0, 1.0)),
        ("crop/6000x4000-quarter", 6000, 4000, (0.1, 0.2, 0.5, 0.5)),
        ("crop/6000x4000-uneven", 6000, 4000, (0.333, 0.111, 0.25, 0.4)),
        ("crop/33x21-full-ish", 33, 21, (0.0, 0.0, 0.999, 0.999)),
        ("crop/33x21-sliver", 33, 21, (0.5, 0.5, 0.001, 0.001)),
    ] {
        let text = match photocull_image::crop_rect(width, height, rect.0, rect.1, rect.2, rect.3) {
            Ok([x, y, w, h]) => format!("{x} {y} {w} {h}"),
            Err(error) => format!("error {error:?}"),
        };
        recorder.text(name, &text);
    }
    for (name, width, height, degrees) in [
        ("cover/6000x4000-3.5", 6000.0, 4000.0, 3.5),
        ("cover/6000x4000-45", 6000.0, 4000.0, 45.0),
        ("cover/1000x1000--12.5", 1000.0, 1000.0, -12.5),
        ("cover/4096x2160-0", 4096.0, 2160.0, 0.0),
    ] {
        // The exact f64 bits, so the hash cannot depend on float formatting.
        let scale = photocull_image::cover_scale(width, height, degrees);
        recorder.text(name, &format!("{:016x}", scale.to_bits()));
    }

    recorder
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let (mode, path) = match args.as_slice() {
        [mode, path] if mode == "--check" || mode == "--write" => (mode.as_str(), path.as_str()),
        _ => {
            eprintln!("usage: golden (--check|--write) <path/to/golden.txt>");
            std::process::exit(2);
        }
    };

    let recorder = collect();
    let cases = recorder.cases;
    if mode == "--write" {
        let mut text = String::new();
        for (name, hash) in &cases {
            text.push_str(&format!("{name} {hash}\n"));
        }
        if let Err(error) = std::fs::write(path, text) {
            eprintln!("could not write {path}: {error}");
            std::process::exit(2);
        }
        println!("wrote {} cases to {path}", cases.len());
        return;
    }

    let golden = match std::fs::read_to_string(path) {
        Ok(golden) => golden,
        Err(error) => {
            eprintln!("could not read {path}: {error}");
            std::process::exit(2);
        }
    };
    let mut expected: BTreeMap<String, String> = BTreeMap::new();
    for line in golden.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let Some((name, hash)) = line.split_once(' ') else {
            eprintln!("malformed line in {path}: {line}");
            std::process::exit(2);
        };
        if expected.insert(name.to_string(), hash.trim().to_string()).is_some() {
            eprintln!("duplicate case {name} in {path}");
            std::process::exit(2);
        }
    }

    let mut mismatched: Vec<&String> = Vec::new();
    for name in expected.keys().chain(cases.keys()) {
        if expected.get(name) != cases.get(name) && !mismatched.contains(&name) {
            mismatched.push(name);
        }
    }
    if mismatched.is_empty() {
        println!("golden ok: {} cases match {path}", cases.len());
        return;
    }
    eprintln!("golden mismatch in {} of {} cases ({path}):", mismatched.len(), cases.len());
    for name in mismatched {
        let shown = |map: &BTreeMap<String, String>| {
            map.get(name).cloned().unwrap_or_else(|| "(absent)".to_string())
        };
        eprintln!("  {name}");
        eprintln!("    golden: {}", shown(&expected));
        eprintln!("    actual: {}", shown(&cases));
    }
    std::process::exit(1);
}
