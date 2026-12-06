//! The eight EXIF orientations as pure index remaps on packed RGB8
//! (docs/IMAGE-PIPELINE.md §5, rule 3). A quarter turn or a flip is a pixel
//! shuffle, so it is lossless and needs no interpolation.
//!
//! `orientation` follows TIFF 6.0 "Orientation": the transformation that turns
//! the stored image into the display image. 5...8 swap the axes. Each case
//! below is written as the source pixel for every destination pixel, which
//! keeps the destination writes sequential.

/// Width and height after applying `orientation`.
pub(crate) fn oriented_size(width: u32, height: u32, orientation: u8) -> (u32, u32) {
    match orientation {
        5..=8 => (height, width),
        _ => (width, height),
    }
}

/// `pixels` (packed RGB8, `width` x `height`) remapped into display
/// orientation. Returns `None` when the buffer does not match the dimensions.
pub(crate) fn apply_rgb(pixels: &[u8], width: u32, height: u32, orientation: u8) -> Option<Vec<u8>> {
    let (w, h) = (width as usize, height as usize);
    if pixels.len() != w.checked_mul(h)?.checked_mul(3)? {
        return None;
    }
    if orientation <= 1 || orientation > 8 {
        return Some(pixels.to_vec());
    }
    let (ow, oh) = oriented_size(width, height, orientation);
    let (ow, oh) = (ow as usize, oh as usize);
    let mut out = vec![0u8; ow * oh * 3];
    // `src` is the source offset of destination pixel (x, y).
    let put = |x: usize, y: usize, src: usize, out: &mut [u8]| {
        let dst = (y * ow + x) * 3;
        out[dst..dst + 3].copy_from_slice(&pixels[src..src + 3]);
    };
    match orientation {
        2 => for y in 0..oh {
            for x in 0..ow {
                put(x, y, (y * w + (w - 1 - x)) * 3, &mut out);
            }
        },
        3 => for y in 0..oh {
            for x in 0..ow {
                put(x, y, ((h - 1 - y) * w + (w - 1 - x)) * 3, &mut out);
            }
        },
        4 => for y in 0..oh {
            for x in 0..ow {
                put(x, y, ((h - 1 - y) * w + x) * 3, &mut out);
            }
        },
        5 => for y in 0..oh {
            for x in 0..ow {
                put(x, y, (x * w + y) * 3, &mut out);
            }
        },
        6 => for y in 0..oh {
            for x in 0..ow {
                put(x, y, ((h - 1 - x) * w + y) * 3, &mut out);
            }
        },
        7 => for y in 0..oh {
            for x in 0..ow {
                put(x, y, ((h - 1 - x) * w + (w - 1 - y)) * 3, &mut out);
            }
        },
        _ => for y in 0..oh {
            for x in 0..ow {
                put(x, y, (x * w + (w - 1 - y)) * 3, &mut out);
            }
        },
    }
    Some(out)
}
