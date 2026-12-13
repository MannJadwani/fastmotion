//! One ordered H.264 submission path for CoreVideo buffers and Python YUV runs.
//! C owns the FFmpeg types. Rust retains the last frame until its final use.
use std::ffi::{c_char, c_int, c_void};
use std::ptr::{self, NonNull};
type Ptr = *mut c_void;
unsafe extern "C" {
    fn raw_open(
        path: *const c_char,
        w: i32,
        h: i32,
        fps: i32,
        bps: i32,
        threads: i32,
        crf: i32,
        preset: *const c_char,
    ) -> Ptr;
    fn raw_free(m: Ptr);
    fn raw_finish(m: Ptr) -> i32;
    fn raw_pixels(m: Ptr, buffer: Ptr) -> Ptr;
    fn raw_yuv(m: Ptr, data: *const u8) -> Ptr;
    fn raw_write(m: Ptr, f: Ptr, pts: i64) -> i32;
    fn raw_release(f: Ptr);
    fn raw_scaler(w: i32, h: i32) -> Ptr;
    fn raw_convert(s: Ptr, w: i32, h: i32, rgb: *const u8, dst: *mut u8) -> i32;
    fn sws_freeContext(s: Ptr);
}

fn pixels(w: i32, h: i32) -> Option<usize> {
    if w < 2 || h < 2 || w % 2 != 0 || h % 2 != 0 || w > 16384 || h > 16384 {
        return None;
    }
    Some(w as usize * h as usize)
}

struct Frame(NonNull<c_void>);
impl Drop for Frame {
    fn drop(&mut self) {
        unsafe { raw_release(self.0.as_ptr()) }
    }
}

struct Encoder {
    inner: NonNull<c_void>,
    current: Option<Frame>,
    source: Ptr,
    size: usize,
    next: i64,
    closed: bool,
    planar: bool,
}

impl Drop for Encoder {
    fn drop(&mut self) {
        self.current = None;
        unsafe { raw_free(self.inner.as_ptr()) }
    }
}

impl Encoder {
    fn wrap(raw: Ptr, size: usize, planar: bool) -> *mut Self {
        let Some(inner) = NonNull::new(raw) else {
            return ptr::null_mut();
        };
        Box::into_raw(Box::new(Self {
            inner,
            current: None,
            source: ptr::null_mut(),
            size,
            next: 0,
            closed: false,
            planar,
        }))
    }
    fn submit(&mut self, frame: Ptr, source: Ptr, count: u32) -> i32 {
        let Some(frame) = NonNull::new(frame) else {
            return -1;
        };
        self.current = Some(Frame(frame));
        self.source = source;
        self.repeat(count)
    }
    fn repeat(&mut self, count: u32) -> i32 {
        let Some(frame) = &self.current else {
            return -1;
        };
        for _ in 0..count {
            let status = unsafe { raw_write(self.inner.as_ptr(), frame.0.as_ptr(), self.next) };
            if status < 0 {
                self.closed = true;
                return status;
            }
            self.next += 1;
        }
        0
    }
}

// All handles below are exclusive to one consumer. The input movie path must
// be a valid C string. The caller must free each non-null handle exactly once.
#[no_mangle]
unsafe extern "C" fn movie_open(
    path: *const c_char,
    w: i32,
    h: i32,
    fps: i32,
    bps: i32,
    threads: i32,
) -> *mut Encoder {
    let Some(size) = pixels(w, h) else {
        return ptr::null_mut();
    };
    Encoder::wrap(
        raw_open(path, w, h, fps, bps, threads, 0, ptr::null()),
        size,
        false,
    )
}

#[no_mangle]
unsafe extern "C" fn movie_push(m: *mut Encoder, buffer: Ptr, index: i64) -> i32 {
    let Some(enc) = m.as_mut() else { return -1 };
    if enc.closed || enc.planar || buffer.is_null() || index != enc.next {
        return -1;
    }
    // raw_pixels retains the underlying CVPixelBuffer. A pool cannot recycle
    // its address while current holds a reference. Repeats are immutable.
    if enc.source == buffer {
        return enc.repeat(1);
    }
    let f = raw_pixels(enc.inner.as_ptr(), buffer);
    enc.submit(f, buffer, 1)
}

#[no_mangle]
unsafe extern "C" fn fm_open(
    path: *const c_char,
    w: i32,
    h: i32,
    fps: i32,
    crf: i32,
    threads: i32,
    preset: i32,
) -> *mut Encoder {
    let Some(size) = pixels(w, h) else {
        return ptr::null_mut();
    };
    if path.is_null()
        || !(0..=51).contains(&crf)
        || !(1..=240).contains(&fps)
        || !(1..=64).contains(&threads)
    {
        return ptr::null_mut();
    }
    let preset = match preset {
        0 => c"medium",
        1 => c"fast",
        2 => c"veryfast",
        3 => c"superfast",
        4 => c"ultrafast",
        _ => return ptr::null_mut(),
    };
    Encoder::wrap(
        raw_open(path, w, h, fps, 0, threads, crf, preset.as_ptr()),
        size,
        true,
    )
}

#[no_mangle]
unsafe extern "C" fn fm_push(
    m: *mut Encoder,
    data: *const u8,
    len: usize,
    index: i64,
    count: u32,
) -> i32 {
    let Some(enc) = m.as_mut() else { return -1 };
    if enc.closed
        || !enc.planar
        || data.is_null()
        || len != enc.size * 3 / 2
        || count == 0
        || index != enc.next
    {
        return -1;
    }
    let f = raw_yuv(enc.inner.as_ptr(), data);
    enc.submit(f, ptr::null_mut(), count)
}

#[no_mangle]
unsafe extern "C" fn movie_finish(m: *mut Encoder) -> i32 {
    let Some(enc) = m.as_mut() else { return -1 };
    if enc.closed || enc.next == 0 {
        return -1;
    }
    enc.closed = true;
    raw_finish(enc.inner.as_ptr())
}

#[no_mangle]
unsafe extern "C" fn movie_free(m: *mut Encoder) {
    if !m.is_null() {
        drop(Box::from_raw(m));
    }
}

struct Scaler {
    inner: NonNull<c_void>,
    w: i32,
    h: i32,
    size: usize,
}
#[no_mangle]
unsafe extern "C" fn fm_scaler(w: i32, h: i32) -> *mut Scaler {
    let Some(size) = pixels(w, h) else {
        return ptr::null_mut();
    };
    let Some(inner) = NonNull::new(raw_scaler(w, h)) else {
        return ptr::null_mut();
    };
    Box::into_raw(Box::new(Scaler { inner, w, h, size }))
}
#[no_mangle]
unsafe extern "C" fn fm_scaler_free(s: *mut Scaler) {
    if !s.is_null() {
        let scaler = Box::from_raw(s);
        sws_freeContext(scaler.inner.as_ptr());
    }
}

// Read packed RGB24 and write planar YUV420. Both allocations have 64 bytes
// of trailing padding for libswscale's vector reads and writes.
#[no_mangle]
unsafe extern "C" fn fm_convert(
    s: *mut Scaler,
    rgb: *const u8,
    bytes: usize,
    dst: *mut u8,
    capacity: usize,
) -> c_int {
    let Some(s) = s.as_mut() else { return -1 };
    if rgb.is_null() || dst.is_null() || bytes < s.size * 3 + 64 || capacity < s.size * 3 / 2 + 64 {
        return -1;
    }
    if raw_convert(s.inner.as_ptr(), s.w, s.h, rgb, dst) == s.h {
        0
    } else {
        -1
    }
}
