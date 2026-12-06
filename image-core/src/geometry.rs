//! Crop math and the fused edit sampler (docs/IMAGE-PIPELINE.md §5, rule 3).
//!
//! The edit order is EXIF orientation -> quarter turns -> tilt -> crop (§4/§5,
//! `Edit`). Everything here evaluates in integers: orientation and quarter
//! turns are exact index remaps, and the tilt's inverse rotation/scale uses a
//! matrix quantized to 2⁻²⁰ that is applied in 16.16 fixed point. With no
//! per-pixel floating point, no CPU family or vectoriser can change a byte.

use crate::{cover_scale, Edit, Error, Result, MAX_PIXELS};

/// 16.16 fixed point for pixel coordinates.
const ONE: i64 = 1 << 16;
/// Fractional bits of the quantized tilt matrix (docs §5: multiples of 2⁻²⁰).
const COEF_BITS: u32 = 20;
const COEF_SCALE: f64 = (1u32 << COEF_BITS) as f64;

/// `CropRect.isFullFrame`: every edge within 0.5% of the frame.
fn is_full_frame(x: f64, y: f64, w: f64, h: f64) -> bool {
    const TOL: f64 = 0.005;
    x.abs() <= TOL && y.abs() <= TOL && (w - 1.0).abs() <= TOL && (h - 1.0).abs() <= TOL
}

/// Normalised crop -> integer pixel rect, exactly `ImagePipeline.crop`'s
/// arithmetic: clamp into the frame, floor the origin, round the size
/// (Swift's `.rounded()` rounds halves away from zero), clamp, at least 1 px.
/// A full-frame rect (see `is_full_frame`) is the whole image.
pub(crate) fn crop_rect(width: u32, height: u32, x: f64, y: f64, w: f64, h: f64) -> Result<[u32; 4]> {
    let finite = x.is_finite() && y.is_finite() && w.is_finite() && h.is_finite();
    if width == 0 || height == 0 || !finite {
        return Err(Error::InvalidArgument);
    }
    if is_full_frame(x, y, w, h) {
        return Ok([0, 0, width, height]);
    }
    let x = x.clamp(0.0, 1.0);
    let y = y.clamp(0.0, 1.0);
    let w = w.clamp(0.0, 1.0 - x);
    let h = h.clamp(0.0, 1.0 - y);
    if w <= 0.0 || h <= 0.0 {
        return Err(Error::InvalidArgument);
    }
    let (fw, fh) = (width as f64, height as f64);
    let mut px = libm::floor(x * fw) as i64;
    let mut py = libm::floor(y * fh) as i64;
    let mut pw = libm::round(w * fw) as i64;
    let mut ph = libm::round(h * fh) as i64;
    let (max_x, max_y) = (width as i64 - 1, height as i64 - 1);
    px = px.clamp(0, max_x);
    py = py.clamp(0, max_y);
    pw = pw.clamp(1, width as i64 - px);
    ph = ph.clamp(1, height as i64 - py);
    Ok([px as u32, py as u32, pw as u32, ph as u32])
}

/// Reject edit values the sampler cannot render (`PcEdit` contract).
pub(crate) fn validate(edit: &Edit) -> Result<()> {
    if !edit.tilt_degrees.is_finite() || edit.tilt_degrees.abs() > 45.0 {
        return Err(Error::InvalidArgument);
    }
    if let Some((x, y, w, h)) = edit.crop {
        if !(x.is_finite() && y.is_finite() && w.is_finite() && h.is_finite()) {
            return Err(Error::InvalidArgument);
        }
    }
    Ok(())
}

// --- Orientation as a dihedral index map -------------------------------------
//
// Every EXIF orientation and every quarter turn is a signed permutation of the
// pixel grid plus a constant offset, so two of them compose into one step
// exactly, in integers: no intermediate image, no accumulated rounding.

type Mat = [[i32; 2]; 2];

const IDENTITY: Mat = [[1, 0], [0, 1]];

/// Source -> display index map for one EXIF orientation (Swift's
/// `applyOrientation`, same matrix): `display = m * source + off` on pixel
/// indices, plus whether the frame's sides swap. Orientation 6 is 90° CW on
/// screen. Anything outside 2...8 is the identity, as in Swift.
fn exif_forward(o: u8, w: i64, h: i64) -> (Mat, [i64; 2], bool) {
    match o {
        2 => ([[-1, 0], [0, 1]], [w - 1, 0], false),      // flip horizontal
        3 => ([[-1, 0], [0, -1]], [w - 1, h - 1], false), // rotate 180
        4 => ([[1, 0], [0, -1]], [0, h - 1], false),      // flip vertical
        5 => ([[0, 1], [1, 0]], [0, 0], true),            // transpose
        6 => ([[0, -1], [1, 0]], [h - 1, 0], true),       // rotate 90 CW
        7 => ([[0, -1], [-1, 0]], [h - 1, w - 1], true),  // transverse
        8 => ([[0, 1], [-1, 0]], [0, w - 1], true),       // rotate 90 CCW
        _ => (IDENTITY, [0, 0], false),
    }
}

fn mat_mul(a: Mat, b: Mat) -> Mat {
    let mut m = [[0; 2]; 2];
    for (r, row) in m.iter_mut().enumerate() {
        for (c, v) in row.iter_mut().enumerate() {
            *v = a[r][0] * b[0][c] + a[r][1] * b[1][c];
        }
    }
    m
}

fn mat_apply(m: Mat, v: [i64; 2]) -> [i64; 2] {
    [
        m[0][0] as i64 * v[0] + m[0][1] as i64 * v[1],
        m[1][0] as i64 * v[0] + m[1][1] as i64 * v[1],
    ]
}

/// Inverse of a signed permutation is its transpose.
fn mat_transpose(m: Mat) -> Mat {
    [[m[0][0], m[1][0]], [m[0][1], m[1][1]]]
}

// --- The fused sampler -------------------------------------------------------

/// The inverse tilt: turned = centre + `R`ᵀ · (tilted − centre) / scale.
/// `qc`/`qs` are `cos/scale` and `sin/scale` in multiples of 2⁻²⁰.
struct Tilt {
    qc: i64,
    qs: i64,
}

/// Everything a band of output rows needs, computed once per call.
struct Plan {
    /// Sampling map: `source = inv * turned + b` (one dihedral step).
    inv: Mat,
    b: [i64; 2],
    /// Crop origin inside the turned+tilted frame.
    crop_x: i64,
    crop_y: i64,
    /// Turned canvas, which is also the tilted canvas (rotate-to-fill keeps it).
    tw: i64,
    th: i64,
    src_w: i64,
    src_h: i64,
    out_w: u32,
    out_h: u32,
    /// True when `inv`/`b` are the identity: rows are contiguous copies.
    straight: bool,
    tilt: Option<Tilt>,
}

/// Apply EXIF orientation then quarter turns then tilt then crop, in one pass.
/// `orientation` is the source's EXIF orientation (1..8; anything else is
/// treated as already upright, as Swift's `applyOrientation` does).
///
/// Output `(pixels, width, height)`, tightly packed with the same channel count.
pub(crate) fn render_pixels(
    src: &[u8],
    w: u32,
    h: u32,
    stride: usize,
    channels: usize,
    orientation: u8,
    edit: &Edit,
) -> Result<(Vec<u8>, u32, u32)> {
    render_pixels_bands(src, w, h, stride, channels, orientation, edit, 0)
}

/// `bands == 0` picks `min(available_parallelism, 4)`; any other value is
/// honoured (clamped to the row count). The output bytes never depend on it.
pub(crate) fn render_pixels_bands(
    src: &[u8],
    w: u32,
    h: u32,
    stride: usize,
    channels: usize,
    orientation: u8,
    edit: &Edit,
    bands: usize,
) -> Result<(Vec<u8>, u32, u32)> {
    validate(edit)?;
    if w == 0 || h == 0 || (channels != 3 && channels != 4) {
        return Err(Error::InvalidArgument);
    }
    // Ceiling first: an oversized frame is TooLarge whatever the buffer holds.
    if (w as u64) * (h as u64) > MAX_PIXELS {
        return Err(Error::TooLarge);
    }
    let row_in = (w as usize).checked_mul(channels).ok_or(Error::InvalidArgument)?;
    if stride < row_in {
        return Err(Error::InvalidArgument);
    }
    let need = stride.checked_mul(h as usize).ok_or(Error::InvalidArgument)?;
    if src.len() < need {
        return Err(Error::InvalidArgument);
    }

    // Orientation and quarter turns fuse into one dihedral map: turned -> source.
    let exif = if (2..=8).contains(&orientation) { orientation } else { 1 };
    let (m1, o1, swap1) = exif_forward(exif, w as i64, h as i64);
    let (ow, oh) = if swap1 { (h, w) } else { (w, h) };
    // Quarter turns reuse the orientation machinery: 1 = 90° CW, etc.
    let turn = match edit.quarter_turns.rem_euclid(4) {
        1 => 6,
        2 => 3,
        3 => 8,
        _ => 1,
    };
    let (m2, o2, swap2) = exif_forward(turn, ow as i64, oh as i64);
    let (tw, th): (i64, i64) = if swap2 { (oh as i64, ow as i64) } else { (ow as i64, oh as i64) };
    let m = mat_mul(m2, m1);
    let off = mat_apply(m2, o1);
    let off = [off[0] + o2[0], off[1] + o2[1]];
    let inv = mat_transpose(m);
    let back = mat_apply(inv, off);
    let b = [-back[0], -back[1]];

    // Crop in the turned+tilted frame.
    let [cx, cy, cw, ch] = match edit.crop {
        Some((x, y, cw, ch)) => crop_rect(tw as u32, th as u32, x, y, cw, ch)?,
        None => [0, 0, tw as u32, th as u32],
    };

    // rotateToFill ignores a tilt this small; then the edit is a pure copy.
    let theta = edit.tilt_degrees * core::f64::consts::PI / 180.0;
    let tilt = if libm::fabs(theta) > 0.0005 {
        let scale = cover_scale(tw as f64, th as f64, edit.tilt_degrees);
        let (c, s) = (libm::cos(theta), libm::sin(theta));
        Some(Tilt {
            qc: libm::round(c / scale * COEF_SCALE) as i64,
            qs: libm::round(s / scale * COEF_SCALE) as i64,
        })
    } else {
        None
    };

    let plan = Plan {
        inv,
        b,
        crop_x: cx as i64,
        crop_y: cy as i64,
        tw,
        th,
        src_w: w as i64,
        src_h: h as i64,
        out_w: cw,
        out_h: ch,
        straight: inv == IDENTITY && b == [0, 0],
        tilt,
    };

    let row_out = (cw as usize).checked_mul(channels).ok_or(Error::InvalidArgument)?;
    let out_len = row_out.checked_mul(ch as usize).ok_or(Error::TooLarge)?;
    let mut out = vec![0u8; out_len];

    let bands = if bands == 0 { default_bands(plan.out_h) } else { bands };
    let bands = bands.clamp(1, plan.out_h.max(1) as usize);
    if bands == 1 {
        render_band(src, stride, channels, &plan, &mut out, 0);
    } else {
        // Rows are independent, and every band writes whole rows of its own
        // slice, so the bytes are the same for any band count.
        let rows_per_band = (plan.out_h as usize).div_ceil(bands).max(1);
        std::thread::scope(|scope| {
            for (i, chunk) in out.chunks_mut(rows_per_band * row_out).enumerate() {
                let plan = &plan;
                let start = (i * rows_per_band) as u32;
                scope.spawn(move || render_band(src, stride, channels, plan, chunk, start));
            }
        });
    }
    Ok((out, plan.out_w, plan.out_h))
}

fn default_bands(rows: u32) -> usize {
    let hw = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(1);
    hw.clamp(1, 4).min(rows.max(1) as usize)
}

/// Render `band` (whole output rows only), starting at output row `y0`.
fn render_band(src: &[u8], stride: usize, channels: usize, plan: &Plan, band: &mut [u8], y0: u32) {
    let row_out = plan.out_w as usize * channels;
    match &plan.tilt {
        Some(tilt) => {
            for (r, row) in band.chunks_mut(row_out).enumerate() {
                sample_row(src, stride, channels, plan, tilt, row, y0 as i64 + r as i64);
            }
        }
        None => {
            for (r, row) in band.chunks_mut(row_out).enumerate() {
                copy_row(src, stride, channels, plan, row, y0 as i64 + r as i64);
            }
        }
    }
}

/// No tilt: an exact byte shuffle, never a resample.
fn copy_row(src: &[u8], stride: usize, channels: usize, plan: &Plan, row: &mut [u8], oy: i64) {
    if plan.straight {
        // Identity map: the output row is one contiguous source row.
        let start = (oy + plan.crop_y) as usize * stride + plan.crop_x as usize * channels;
        row.copy_from_slice(&src[start..start + row.len()]);
        return;
    }
    let ty = oy + plan.crop_y;
    let [a00, a01, a10, a11] = [plan.inv[0][0] as i64, plan.inv[0][1] as i64, plan.inv[1][0] as i64, plan.inv[1][1] as i64];
    for (ox, px) in row.chunks_mut(channels).enumerate() {
        let tx = plan.crop_x + ox as i64;
        let sx = a00 * tx + a01 * ty + plan.b[0];
        let sy = a10 * tx + a11 * ty + plan.b[1];
        // The dihedral map is a bijection, so sx/sy are in range by construction.
        debug_assert!((0..plan.src_w).contains(&sx) && (0..plan.src_h).contains(&sy));
        let si = sy as usize * stride + sx as usize * channels;
        px.copy_from_slice(&src[si..si + channels]);
    }
}

/// Tilt: inverse rotate/scale in fixed point, then orientation/quarter-turn
/// remap in integers, then bilinear with 8-bit weights.
fn sample_row(
    src: &[u8],
    stride: usize,
    channels: usize,
    plan: &Plan,
    tilt: &Tilt,
    row: &mut [u8],
    oy: i64,
) {
    let max_x = plan.src_w - 1;
    let max_y = plan.src_h - 1;
    let [a00, a01, a10, a11] = [
        plan.inv[0][0] as i64,
        plan.inv[0][1] as i64,
        plan.inv[1][0] as i64,
        plan.inv[1][1] as i64,
    ];
    // turned = centre + Rᵀ · (tilted − centre) / scale, in index space (pixel
    // k's centre is the coordinate k), so the canvas centre is (tw − 1)/2. That is
    // the same point as CoreGraphics' w/2 (whose pixel centres sit at k + 0.5),
    // not a deviation from Swift's rotateToFill, and the same convention the copy path's remap uses. The coefficients stay in
    // 2^-20 units and are accumulated exactly (one add per pixel) then rounded
    // once per pixel, so the inner loop has no multiply for the rotation and
    // no drift. Rounding is a single fixed rule — add half, arithmetic-shift —
    // so the same input gives the same bytes on every host.
    let half = 1i64 << (COEF_BITS - 1);
    let xstep = tilt.qc * 65536; // xf grows by 1.0 (= 2^16) per pixel
    let sstep = tilt.qs * 65536;
    let yf = (2 * (oy + plan.crop_y) + 1 - plan.th) * 32768;
    let ys = (tilt.qs * yf + half) >> COEF_BITS;
    let yc = (tilt.qc * yf + half) >> COEF_BITS;
    let mut xc = tilt.qc * ((2 * plan.crop_x + 1 - plan.tw) * 32768);
    let mut xs = tilt.qs * ((2 * plan.crop_x + 1 - plan.tw) * 32768);
    for px in row.chunks_mut(channels) {
        let cx = (plan.tw - 1) * 32768 + ((xc + half) >> COEF_BITS) + ys;
        let cy = (plan.th - 1) * 32768 - ((xs + half) >> COEF_BITS) + yc;
        xc += xstep;
        xs += sstep;
        let sx = a00 * cx + a01 * cy + plan.b[0] * ONE;
        let sy = a10 * cx + a11 * cy + plan.b[1] * ONE;

        // 8-bit bilinear weights; sample coordinates clamp to the edge.
        let x0 = sx >> 16;
        let y0 = sy >> 16;
        let ax = (((sx - (x0 << 16)) + 128) >> 8) as u32;
        let ay = (((sy - (y0 << 16)) + 128) >> 8) as u32;
        let ix0 = x0.clamp(0, max_x) as usize * channels;
        let ix1 = (x0 + 1).clamp(0, max_x) as usize * channels;
        let iy0 = y0.clamp(0, max_y) as usize * stride;
        let iy1 = (y0 + 1).clamp(0, max_y) as usize * stride;
        let (ia, ib) = (256 - ax, 256 - ay);
        for (c, out) in px.iter_mut().enumerate() {
            let top = src[iy0 + ix0 + c] as u32 * ia + src[iy0 + ix1 + c] as u32 * ax;
            let bot = src[iy1 + ix0 + c] as u32 * ia + src[iy1 + ix1 + c] as u32 * ax;
            *out = ((top * ib + bot * ay + 32768) >> 16) as u8;
        }
    }
}
