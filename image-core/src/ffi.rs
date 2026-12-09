//! The C ABI. Must match `include/photocull_image.h` exactly.
//! Every entry point catches panics and turns them into `PC_INTERNAL`.

use crate::{Edit, Error, Probe};
use std::panic::{catch_unwind, AssertUnwindSafe};

pub const PC_OK: i32 = 0;
pub const PC_INTERNAL: i32 = Error::Internal as i32;

#[repr(C)]
pub struct PcBuf {
    pub ptr: *mut u8,
    pub len: usize,
}

#[repr(C)]
pub struct PcProbe {
    pub width: u32,
    pub height: u32,
    pub oriented_width: u32,
    pub oriented_height: u32,
    pub orientation: u8,
    pub has_icc: u8,
    pub is_raw: u8,
    pub reserved: u8,
}

#[repr(C)]
pub struct PcEdit {
    pub quarter_turns: i32,
    pub tilt_degrees: f64,
    pub has_crop: u8,
    pub crop_x: f64,
    pub crop_y: f64,
    pub crop_w: f64,
    pub crop_h: f64,
}

const _: () = {
    assert!(std::mem::size_of::<PcProbe>() == 20);
    assert!(std::mem::size_of::<PcEdit>() == 56);
    assert!(std::mem::offset_of!(PcEdit, crop_x) == 24);
};

fn code(e: Error) -> i32 {
    e as i32
}

fn guarded(f: impl FnOnce() -> i32) -> i32 {
    catch_unwind(AssertUnwindSafe(f)).unwrap_or(PC_INTERNAL)
}

unsafe fn input<'a>(bytes: *const u8, len: usize) -> Option<&'a [u8]> {
    if bytes.is_null() || len == 0 || len > isize::MAX as usize {
        None
    } else {
        Some(std::slice::from_raw_parts(bytes, len))
    }
}

fn give(v: Vec<u8>, out: &mut PcBuf) {
    let b = v.into_boxed_slice();
    out.len = b.len();
    out.ptr = Box::into_raw(b) as *mut u8;
}

fn edit_from(e: &PcEdit) -> Edit {
    Edit {
        quarter_turns: e.quarter_turns,
        tilt_degrees: e.tilt_degrees,
        crop: (e.has_crop != 0).then_some((e.crop_x, e.crop_y, e.crop_w, e.crop_h)),
    }
}

#[no_mangle]
pub extern "C" fn pc_render_version() -> u32 {
    crate::RENDER_VERSION
}

#[no_mangle]
pub extern "C" fn pc_status_message(status: i32) -> *const std::ffi::c_char {
    const INVALID_ARGUMENT: i32 = Error::InvalidArgument as i32;
    const DECODE_FAILED: i32 = Error::DecodeFailed as i32;
    const UNSUPPORTED: i32 = Error::Unsupported as i32;
    const TOO_LARGE: i32 = Error::TooLarge as i32;
    const INTERNAL: i32 = Error::Internal as i32;
    let s: &'static [u8] = match status {
        PC_OK => b"ok\0",
        INVALID_ARGUMENT => b"invalid argument\0",
        DECODE_FAILED => b"could not decode the image\0",
        UNSUPPORTED => b"unsupported image\0",
        TOO_LARGE => b"image too large\0",
        INTERNAL => b"internal image-core error\0",
        _ => b"unknown image-core status\0",
    };
    s.as_ptr() as *const std::ffi::c_char
}

/// # Safety
/// `bytes` must point to `len` readable bytes; `out` must be valid for writes.
#[no_mangle]
pub unsafe extern "C" fn pc_probe(bytes: *const u8, len: usize, out: *mut PcProbe) -> i32 {
    guarded(|| {
        let (Some(data), Some(out)) = (input(bytes, len), out.as_mut()) else { return code(Error::InvalidArgument) };
        match crate::probe(data) {
            Ok(Probe { width, height, oriented_width, oriented_height, orientation, has_icc, is_raw }) => {
                *out = PcProbe { width, height, oriented_width, oriented_height, orientation,
                                 has_icc: has_icc as u8, is_raw: is_raw as u8, reserved: 0 };
                PC_OK
            }
            Err(e) => code(e),
        }
    })
}

/// # Safety
/// `bytes` must point to `len` readable bytes; `out` must be valid for writes.
#[no_mangle]
pub unsafe extern "C" fn pc_preview(bytes: *const u8, len: usize, max_edge: u32, out: *mut PcBuf) -> i32 {
    guarded(|| {
        let (Some(data), Some(out)) = (input(bytes, len), out.as_mut()) else { return code(Error::InvalidArgument) };
        match crate::preview(data, max_edge) {
            Ok(v) => { give(v, out); PC_OK }
            Err(e) => code(e),
        }
    })
}

/// # Safety
/// `bytes` must point to `len` readable bytes; `edit` and `out` must be valid.
#[no_mangle]
pub unsafe extern "C" fn pc_render(bytes: *const u8, len: usize, edit: *const PcEdit, out: *mut PcBuf) -> i32 {
    guarded(|| {
        let (Some(data), Some(edit), Some(out)) = (input(bytes, len), edit.as_ref(), out.as_mut()) else {
            return code(Error::InvalidArgument);
        };
        match crate::render(data, &edit_from(edit)) {
            Ok(v) => { give(v, out); PC_OK }
            Err(e) => code(e),
        }
    })
}

/// # Safety
/// `bytes` must point to `len` readable bytes; `out` must be valid for writes.
#[no_mangle]
pub unsafe extern "C" fn pc_exif_json(bytes: *const u8, len: usize, out: *mut PcBuf) -> i32 {
    guarded(|| {
        let (Some(data), Some(out)) = (input(bytes, len), out.as_mut()) else { return code(Error::InvalidArgument) };
        match crate::exif_json(data) {
            Ok(v) => { give(v, out); PC_OK }
            Err(e) => code(e),
        }
    })
}

/// # Safety
/// `pixels` must point to `stride * height` readable bytes; all out pointers valid.
#[no_mangle]
pub unsafe extern "C" fn pc_render_rgba(pixels: *const u8, width: u32, height: u32, stride: usize,
                                        edit: *const PcEdit, out: *mut PcBuf,
                                        out_width: *mut u32, out_height: *mut u32) -> i32 {
    guarded(|| {
        let (Some(edit), Some(out), Some(ow), Some(oh)) =
            (edit.as_ref(), out.as_mut(), out_width.as_mut(), out_height.as_mut()) else {
            return code(Error::InvalidArgument);
        };
        let Some(total) = stride.checked_mul(height as usize) else { return code(Error::InvalidArgument) };
        let Some(px) = input(pixels, total) else { return code(Error::InvalidArgument) };
        match crate::render_rgba(px, width, height, stride, &edit_from(edit)) {
            Ok((v, w, h)) => { give(v, out); *ow = w; *oh = h; PC_OK }
            Err(e) => code(e),
        }
    })
}

#[no_mangle]
pub extern "C" fn pc_cover_scale(width: f64, height: f64, degrees: f64) -> f64 {
    crate::cover_scale(width, height, degrees)
}

/// # Safety
/// `out_rect` must point to 4 writable `u32`s.
#[no_mangle]
pub unsafe extern "C" fn pc_crop_rect(width: u32, height: u32, x: f64, y: f64, w: f64, h: f64,
                                      out_rect: *mut u32) -> i32 {
    guarded(|| {
        if out_rect.is_null() { return code(Error::InvalidArgument) }
        match crate::crop_rect(width, height, x, y, w, h) {
            Ok(r) => { std::ptr::copy_nonoverlapping(r.as_ptr(), out_rect, 4); PC_OK }
            Err(e) => code(e),
        }
    })
}

/// # Safety
/// `buf` must come from this library and be freed once.
#[no_mangle]
pub unsafe extern "C" fn pc_free(buf: PcBuf) {
    if !buf.ptr.is_null() {
        drop(Box::from_raw(std::ptr::slice_from_raw_parts_mut(buf.ptr, buf.len)));
    }
}
