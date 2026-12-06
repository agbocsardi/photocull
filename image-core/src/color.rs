//! Deterministic conversion of decoded RGB8 pixels to sRGB for previews
//! (docs/IMAGE-PIPELINE.md §5, rule 5). Integer/fixed-point only.
//!
//! Matrix/TRC display profiles are read here directly: the header, the tag
//! table, `rXYZ`/`gXYZ`/`bXYZ` colourants, `wtpt`, `chad` and the `rTRC`/`gTRC`/
//! `bTRC` curves (`curv` gamma or table, `para` types 0...4). The transform is
//! built once per image as an 8-bit -> linear-16 LUT, a Q14 3x3 matrix and a
//! linear-16 -> sRGB-8 LUT, so no per-pixel floating point runs. The tables are
//! pure functions of the profile's integers, evaluated with `libm::pow` and
//! `+ - * /` only, so they are identical on every host.
//!
//! LUT-based (`A2B0`/`mAB`) and non-RGB profiles are reported `Unsupported`:
//! they need a colour-management engine whose float pipeline cannot promise
//! cross-host identity.

use std::sync::OnceLock;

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
pub fn to_srgb_in_place(pixels: &mut [u8], icc: Option<&[u8]>, adobe_rgb_hint: bool) -> SrgbOutcome {
    match icc {
        Some(bytes) => match Transform::from_icc(bytes) {
            Ok(None) => SrgbOutcome::AlreadySrgb,
            Ok(Some(transform)) => {
                transform.apply(pixels);
                SrgbOutcome::Converted
            }
            Err(()) => SrgbOutcome::Unsupported,
        },
        None if adobe_rgb_hint => {
            // Some Fuji/Nikon "Adobe RGB" settings write no profile at all
            // (docs §5, rule 5).
            let gamma = || Curve::Gamma(563.0 / 256.0);
            Transform::from_colorants(ADOBE_RGB_D50, [gamma(), gamma(), gamma()]).apply(pixels);
            SrgbOutcome::Converted
        }
        None => SrgbOutcome::AlreadySrgb,
    }
}

// ---------------------------------------------------------------------------
// The transform

struct Transform {
    /// Per-channel tone curve, source encoded value -> linear light.
    trc: [Curve; 3],
    /// Source linear RGB -> linear sRGB, row = output channel. Built from the
    /// profile's D50 colourants and the D50-adapted sRGB matrix.
    matrix: [[f64; 3]; 3],
}

impl Transform {
    /// `Ok(None)` when the profile is sRGB (nothing to do), `Err` when it is
    /// not a matrix/TRC RGB profile.
    fn from_icc(bytes: &[u8]) -> Result<Option<Transform>, ()> {
        let profile = Profile::parse(bytes).ok_or(())?;
        let colorants = [
            xyz_triple(profile.tag(b"rXYZ")).ok_or(())?,
            xyz_triple(profile.tag(b"gXYZ")).ok_or(())?,
            xyz_triple(profile.tag(b"bXYZ")).ok_or(())?,
        ];
        let trc = [
            curve(profile.tag(b"rTRC")).ok_or(())?,
            curve(profile.tag(b"gTRC")).ok_or(())?,
            curve(profile.tag(b"bTRC")).ok_or(())?,
        ];
        // `wtpt` and `chad` are parsed (and bounds-checked) but deliberately not
        // applied: ICC colourant tags are already PCS-D50-relative — Display
        // P3's colourant columns sum to D50 — so `chad` records the adaptation
        // that is baked into them. Applying it twice would shift every colour.
        let _checked = (xyz_triple(profile.tag(b"wtpt")), chad_matrix(profile.tag(b"chad")));
        if is_srgb(&profile, &colorants, &trc) {
            return Ok(None);
        }
        Ok(Some(Transform::from_colorants(colorants, trc)))
    }

    fn from_colorants(colorants: [[f64; 3]; 3], trc: [Curve; 3]) -> Transform {
        // The colourant triplets are columns of source-linear-RGB -> XYZ(D50).
        let source = [
            [colorants[0][0], colorants[1][0], colorants[2][0]],
            [colorants[0][1], colorants[1][1], colorants[2][1]],
            [colorants[0][2], colorants[1][2], colorants[2][2]],
        ];
        let to_srgb = mat3_mul(&mat3_inverse(&SRGB_TO_XYZ_D50), &source);
        Transform { trc, matrix: to_srgb }
    }

    fn apply(&self, pixels: &mut [u8]) {
        // Source encoded 8-bit -> linear 16-bit, one table per channel.
        let mut linear = [[0u16; 256]; 3];
        for (channel, table) in linear.iter_mut().enumerate() {
            for (value, slot) in table.iter_mut().enumerate() {
                *slot = quantise16(self.trc[channel].eval(value as f64 / 255.0));
            }
        }
        // Q14 is the finest fixed-point scale that keeps 3 * 16384 * 65535
        // well inside i64 and every quantisation step below 1/64 of an 8-bit
        // level.
        let mut m = [[0i32; 3]; 3];
        for (row, quantised) in m.iter_mut().enumerate() {
            for (col, slot) in quantised.iter_mut().enumerate() {
                *slot = round_q14(self.matrix[row][col]);
            }
        }
        let srgb = srgb_encode_lut();
        for pixel in pixels.as_chunks_mut::<3>().0 {
            let r = linear[0][pixel[0] as usize];
            let g = linear[1][pixel[1] as usize];
            let b = linear[2][pixel[2] as usize];
            for out in 0..3 {
                let acc = i64::from(m[out][0]) * i64::from(r)
                    + i64::from(m[out][1]) * i64::from(g)
                    + i64::from(m[out][2]) * i64::from(b);
                let lin = round_shift(acc, 14).clamp(0, 65535) as usize;
                pixel[out] = srgb[lin];
            }
        }
    }
}

/// `v` clamped to 0...1, then scaled to 16 bits with round-half-up.
fn quantise16(v: f64) -> u16 {
    let v = v.clamp(0.0, 1.0);
    libm::floor(v * 65535.0 + 0.5) as u16
}

/// `v * 16384` rounded half away from zero.
fn round_q14(v: f64) -> i32 {
    let scaled = v * 16384.0;
    let rounded = if scaled < 0.0 {
        -libm::floor(-scaled + 0.5)
    } else {
        libm::floor(scaled + 0.5)
    };
    rounded as i32
}

/// Arithmetic shift with round-half-up; correct for negative accumulators too.
fn round_shift(v: i64, bits: u32) -> i64 {
    (v + (1i64 << (bits - 1))) >> bits
}

// ---------------------------------------------------------------------------
// sRGB

/// Linear sRGB -> CIE XYZ, D50-adapted (Bradford). The matrix ICC v4 profiles
/// and the sRGB specification agree on, so the inverse is the reference
/// XYZ(D50) -> linear sRGB transform.
const SRGB_TO_XYZ_D50: [[f64; 3]; 3] = [
    [0.436_074_7, 0.385_064_9, 0.143_080_4],
    [0.222_504_5, 0.716_878_6, 0.060_616_9],
    [0.013_932_2, 0.097_104_5, 0.714_173_3],
];

/// Adobe RGB (1998) colourants, D50-adapted (as `AdobeRGB1998.icc` stores them).
const ADOBE_RGB_D50: [[f64; 3]; 3] = [
    [0.609_741, 0.311_111, 0.019_470],
    [0.205_276, 0.625_671, 0.060_867],
    [0.149_185, 0.063_217, 0.744_568],
];

/// Linear light -> sRGB encoded 8-bit, for every 16-bit linear value.
fn srgb_encode_lut() -> &'static [u8; 65536] {
    static LUT: OnceLock<Box<[u8; 65536]>> = OnceLock::new();
    LUT.get_or_init(|| {
        let mut table = Box::new([0u8; 65536]);
        for (i, slot) in table.iter_mut().enumerate() {
            let linear = i as f64 / 65535.0;
            let encoded = srgb_encode(linear);
            *slot = libm::floor(encoded * 255.0 + 0.5).clamp(0.0, 255.0) as u8;
        }
        table
    })
}

fn srgb_encode(linear: f64) -> f64 {
    if linear <= 0.003_130_8 {
        12.92 * linear
    } else {
        1.055 * libm::pow(linear, 1.0 / 2.4) - 0.055
    }
}

fn srgb_decode(encoded: f64) -> f64 {
    if encoded <= 0.040_45 {
        encoded / 12.92
    } else {
        libm::pow((encoded + 0.055) / 1.055, 2.4)
    }
}

/// True when the profile describes sRGB closely enough that converting would
/// only add quantisation noise: the description says so, or both the
/// colourants and the tone curves match.
fn is_srgb(profile: &Profile, colorants: &[[f64; 3]; 3], trc: &[Curve; 3]) -> bool {
    if let Some(desc) = profile.tag(b"desc") {
        if mentions_srgb(desc) {
            return true;
        }
    }
    for (have, want) in colorants.iter().zip(SRGB_TO_XYZ_D50.iter()) {
        for i in 0..3 {
            if libm::fabs(have[i] - want[i]) > 0.003 {
                return false;
            }
        }
    }
    for curve in trc {
        for i in 0..=32 {
            let x = i as f64 / 32.0;
            if libm::fabs(curve.eval(x) - srgb_decode(x)) > 0.01 {
                return false;
            }
        }
    }
    true
}

/// The `desc` tag as ASCII (`textDescriptionType`) or UTF-16BE (`mluc`).
fn mentions_srgb(tag: &[u8]) -> bool {
    const ASCII: &[u8] = b"sRGB";
    const UTF16BE: &[u8] = b"s\x00R\x00G\x00B\x00";
    tag.windows(ASCII.len()).any(|w| w == ASCII) || tag.windows(UTF16BE.len()).any(|w| w == UTF16BE)
}

// ---------------------------------------------------------------------------
// 3x3 f64 helpers (basic arithmetic only: deterministic by construction)

fn mat3_mul(a: &[[f64; 3]; 3], b: &[[f64; 3]; 3]) -> [[f64; 3]; 3] {
    let mut out = [[0.0; 3]; 3];
    for row in 0..3 {
        for col in 0..3 {
            out[row][col] = a[row][0] * b[0][col] + a[row][1] * b[1][col] + a[row][2] * b[2][col];
        }
    }
    out
}

fn mat3_inverse(m: &[[f64; 3]; 3]) -> [[f64; 3]; 3] {
    let c00 = m[1][1] * m[2][2] - m[1][2] * m[2][1];
    let c01 = m[1][2] * m[2][0] - m[1][0] * m[2][2];
    let c02 = m[1][0] * m[2][1] - m[1][1] * m[2][0];
    let det = m[0][0] * c00 + m[0][1] * c01 + m[0][2] * c02;
    // Only our own non-singular constant is inverted here.
    let inv = 1.0 / det;
    [
        [c00 * inv, (m[0][2] * m[2][1] - m[0][1] * m[2][2]) * inv, (m[0][1] * m[1][2] - m[0][2] * m[1][1]) * inv],
        [c01 * inv, (m[0][0] * m[2][2] - m[0][2] * m[2][0]) * inv, (m[0][2] * m[1][0] - m[0][0] * m[1][2]) * inv],
        [c02 * inv, (m[0][1] * m[2][0] - m[0][0] * m[2][1]) * inv, (m[0][0] * m[1][1] - m[0][1] * m[1][0]) * inv],
    ]
}

// ---------------------------------------------------------------------------
// ICC parsing (bounds-checked, no allocation beyond the TRC tables)

struct Profile<'a> {
    data: &'a [u8],
}

impl<'a> Profile<'a> {
    /// An RGB matrix/TRC profile in the XYZ PCS, sized consistently.
    fn parse(bytes: &'a [u8]) -> Option<Profile<'a>> {
        if bytes.len() < 132 {
            return None;
        }
        let size = be32(bytes, 0)? as usize;
        if size < 132 || size > bytes.len() {
            return None;
        }
        let data = &bytes[..size];
        if data.get(16..20)? != &b"RGB "[..] || data.get(20..24)? != &b"XYZ "[..] {
            return None;
        }
        Some(Profile { data })
    }

    fn tag(&self, signature: &[u8; 4]) -> Option<&'a [u8]> {
        let count = be32(self.data, 128)? as usize;
        if count > 4096 {
            return None;
        }
        for i in 0..count {
            let entry = self.data.get(132 + i * 12..132 + i * 12 + 12)?;
            if entry[..4] != *signature {
                continue;
            }
            let offset = be32(entry, 4)? as usize;
            let length = be32(entry, 8)? as usize;
            return self.data.get(offset..offset.checked_add(length)?);
        }
        None
    }
}

fn be16(bytes: &[u8], offset: usize) -> Option<u16> {
    let b = bytes.get(offset..offset + 2)?;
    Some(u16::from_be_bytes([b[0], b[1]]))
}

fn be32(bytes: &[u8], offset: usize) -> Option<u32> {
    let b = bytes.get(offset..offset + 4)?;
    Some(u32::from_be_bytes([b[0], b[1], b[2], b[3]]))
}

/// s15Fixed16Number at `offset`.
fn sf32(bytes: &[u8], offset: usize) -> Option<f64> {
    let b = bytes.get(offset..offset + 4)?;
    Some(f64::from(i32::from_be_bytes([b[0], b[1], b[2], b[3]])) / 65536.0)
}

/// An `XYZ ` tag's first three values.
fn xyz_triple(tag: Option<&[u8]>) -> Option<[f64; 3]> {
    let tag = tag?;
    if tag.get(..4)? != &b"XYZ "[..] {
        return None;
    }
    Some([sf32(tag, 8)?, sf32(tag, 12)?, sf32(tag, 16)?])
}

/// A `chad` tag (`sf32`, nine s15Fixed16 values). Read for validation only.
fn chad_matrix(tag: Option<&[u8]>) -> Option<[[f64; 3]; 3]> {
    let tag = tag?;
    if tag.get(..4)? != &b"sf32"[..] {
        return None;
    }
    let mut m = [[0.0; 3]; 3];
    for row in 0..3 {
        for col in 0..3 {
            m[row][col] = sf32(tag, 8 + (row * 3 + col) * 4)?;
        }
    }
    Some(m)
}

enum Curve {
    Linear,
    Gamma(f64),
    Table(Vec<u16>),
    /// `para` function type 0...4 and its parameters, gamma first.
    Para { kind: u16, params: [f64; 7] },
}

impl Curve {
    fn eval(&self, x: f64) -> f64 {
        let x = x.clamp(0.0, 1.0);
        match self {
            Curve::Linear => x,
            Curve::Gamma(gamma) => pure_pow(x, *gamma),
            Curve::Table(table) => {
                if table.len() < 2 {
                    return table.first().map_or(x, |&v| f64::from(v) / 65535.0);
                }
                let last = table.len() - 1;
                let position = x * last as f64;
                let index = (libm::floor(position) as usize).min(last - 1);
                let frac = position - index as f64;
                let low = f64::from(table[index]) / 65535.0;
                let high = f64::from(table[index + 1]) / 65535.0;
                low + (high - low) * frac
            }
            Curve::Para { kind, params } => para_eval(*kind, params, x),
        }
    }
}

/// `x^gamma` for x >= 0 (0 for x <= 0, instead of a NaN).
fn pure_pow(x: f64, gamma: f64) -> f64 {
    if x <= 0.0 {
        0.0
    } else {
        libm::pow(x, gamma)
    }
}

fn para_eval(kind: u16, p: &[f64; 7], x: f64) -> f64 {
    let (gamma, a, b, c, d, e, f) = (p[0], p[1], p[2], p[3], p[4], p[5], p[6]);
    match kind {
        0 => pure_pow(x, gamma),
        1 => pure_pow(a * x + b, gamma),
        2 => {
            let base = a * x + b;
            if base <= 0.0 {
                c
            } else {
                pure_pow(base, gamma) + c
            }
        }
        3 => {
            if x >= d {
                pure_pow(a * x + b, gamma)
            } else {
                c * x
            }
        }
        4 => {
            if x >= d {
                pure_pow(a * x + b, gamma) + e
            } else {
                c * x + f
            }
        }
        _ => x,
    }
}

fn curve(tag: Option<&[u8]>) -> Option<Curve> {
    let tag = tag?;
    let signature = tag.get(..4)?;
    if signature == &b"curv"[..] {
        let count = be32(tag, 8)? as usize;
        return match count {
            0 => Some(Curve::Linear),
            1 => Some(Curve::Gamma(f64::from(be16(tag, 12)?) / 256.0)),
            _ => {
                // Real TRC tables are 256 or 1024 entries; refuse one that
                // would allocate absurdly.
                if count > 65536 {
                    return None;
                }
                let body = tag.get(12..12 + count * 2)?;
                let mut table = Vec::with_capacity(count);
                for i in 0..count {
                    table.push(be16(body, i * 2)?);
                }
                Some(Curve::Table(table))
            }
        };
    }
    if signature == &b"para"[..] {
        let kind = be16(tag, 8)?;
        let params_count = match kind {
            0 => 1,
            1 => 3,
            2 => 4,
            3 => 5,
            4 => 7,
            _ => return None,
        };
        let mut params = [0.0; 7];
        for (i, slot) in params.iter_mut().take(params_count).enumerate() {
            *slot = sf32(tag, 12 + i * 4)?;
        }
        return Some(Curve::Para { kind, params });
    }
    None
}
