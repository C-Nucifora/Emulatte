//! What instance.rs asks of macOS, on Linux. Everything else is the real libc.
//!
//! A clone here is a copy that keeps the holes, or a reflink where the file
//! system has one. So these runs say nothing about what APFS does with a
//! clone. They do show which files the engine makes, removes and renames, and
//! in which order.

#![allow(non_camel_case_types, non_upper_case_globals)]

pub use ::libc::*;
use std::ffi::{CStr, c_void};
use std::fs::File;
use std::io;
use std::os::fd::AsRawFd;
use std::os::unix::fs::{FileExt, OpenOptionsExt, PermissionsExt};

pub type attrgroup_t = u32;
pub const ATTR_BIT_MAP_COUNT: u16 = 5;
pub const ATTR_VOL_INFO: attrgroup_t = 0x8000_0000;
pub const ATTR_VOL_CAPABILITIES: attrgroup_t = 0x0002_0000;
pub const VOL_CAPABILITIES_INTERFACES: usize = 1;
pub const VOL_CAP_INT_CLONE: attrgroup_t = 0x0001_0000;
pub const COPYFILE_DATA: u32 = 1 << 3;
pub const COPYFILE_EXCL: u32 = 1 << 17;
pub const COPYFILE_DATA_SPARSE: u32 = 1 << 27;

#[repr(C)]
#[derive(Clone, Copy)]
pub struct attrlist {
    pub bitmapcount: u16,
    pub reserved: u16,
    pub commonattr: attrgroup_t,
    pub volattr: attrgroup_t,
    pub dirattr: attrgroup_t,
    pub fileattr: attrgroup_t,
    pub forkattr: attrgroup_t,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct vol_capabilities_attr_t {
    pub capabilities: [u32; 4],
    pub valid: [u32; 4],
}

/// A volume clones files unless REVIEW_NO_CLONE is set when the test starts.
///
/// # Safety
/// `answer` has room for a length and a `vol_capabilities_attr_t`.
pub unsafe fn getattrlist(_path: *const c_char, _list: *mut c_void, answer: *mut c_void, _size: usize, _options: u32) -> c_int {
    let clone = if std::env::var_os("REVIEW_NO_CLONE").is_some() { 0 } else { VOL_CAP_INT_CLONE };
    let mut capabilities = vol_capabilities_attr_t { capabilities: [0; 4], valid: [0; 4] };
    capabilities.capabilities[VOL_CAPABILITIES_INTERFACES] = clone;
    capabilities.valid[VOL_CAPABILITIES_INTERFACES] = VOL_CAP_INT_CLONE;
    unsafe { answer.cast::<u8>().add(4).cast::<vol_capabilities_attr_t>().write_unaligned(capabilities) };
    0
}

fn fail(e: io::Error) -> c_int {
    // SAFETY: errno is this thread's own.
    unsafe { *__errno_location() = e.raw_os_error().unwrap_or(EIO) };
    -1
}

/// A new file with the data of `from`, holes left out.
fn copy(from: &CStr, to: &CStr) -> io::Result<()> {
    let path = |text: &CStr| std::path::PathBuf::from(std::ffi::OsStr::from_encoded_bytes_unchecked_safe(text.to_bytes()));
    let source = File::open(path(from))?;
    let found = source.metadata()?;
    let target = File::options().write(true).create_new(true).mode(found.permissions().mode()).open(path(to))?;
    const FICLONE: c_ulong = 0x4004_9409;
    // SAFETY: two open files.
    if unsafe { ioctl(target.as_raw_fd(), FICLONE, source.as_raw_fd()) } == 0 {
        return Ok(());
    }
    let (mut at, len) = (0i64, found.len() as i64);
    let mut buffer = vec![0u8; 1 << 16];
    while at < len {
        // SAFETY: an open file and offsets inside it.
        let data = unsafe { lseek(source.as_raw_fd(), at, SEEK_DATA) };
        if data < 0 {
            break;
        }
        let hole = unsafe { lseek(source.as_raw_fd(), data, SEEK_HOLE) }.max(data);
        at = data;
        while at < hole {
            let now = buffer.len().min((hole - at) as usize);
            source.read_exact_at(&mut buffer[..now], at as u64)?;
            target.write_all_at(&buffer[..now], at as u64)?;
            at += now as i64;
        }
    }
    target.set_len(found.len())
}

trait Unchecked {
    fn from_encoded_bytes_unchecked_safe(bytes: &[u8]) -> &std::ffi::OsStr;
}

impl Unchecked for std::ffi::OsStr {
    fn from_encoded_bytes_unchecked_safe(bytes: &[u8]) -> &std::ffi::OsStr {
        std::os::unix::ffi::OsStrExt::from_bytes(bytes)
    }
}

/// # Safety
/// Two C strings.
pub unsafe fn clonefile(from: *const c_char, to: *const c_char, _flags: u32) -> c_int {
    if std::env::var_os("REVIEW_NO_CLONE").is_some() {
        return fail(io::Error::from_raw_os_error(ENOTSUP));
    }
    match copy(unsafe { CStr::from_ptr(from) }, unsafe { CStr::from_ptr(to) }) {
        Ok(()) => 0,
        Err(e) => fail(e),
    }
}

/// # Safety
/// Two C strings.
pub unsafe fn copyfile(from: *const c_char, to: *const c_char, _state: *mut c_void, _flags: u32) -> c_int {
    match copy(unsafe { CStr::from_ptr(from) }, unsafe { CStr::from_ptr(to) }) {
        Ok(()) => 0,
        Err(e) => fail(e),
    }
}

/// CommonCrypto's one-shot SHA-256 (FIPS 180-4).
///
/// # Safety
/// `data` has `len` bytes and `md` room for 32.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn CC_SHA256(data: *const u8, len: u32, md: *mut u8) -> *mut u8 {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74,
        0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d,
        0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e,
        0x92722c85, 0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5,
        0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ];
    let mut state: [u32; 8] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19];
    let data = if len == 0 { &[][..] } else { unsafe { std::slice::from_raw_parts(data, len as usize) } };
    let mut padded = data.to_vec();
    padded.push(0x80);
    padded.resize(padded.len().next_multiple_of(64) + if padded.len() % 64 > 56 { 64 } else { 0 }, 0);
    let bits = (data.len() as u64 * 8).to_be_bytes();
    let end = padded.len();
    padded[end - 8..].copy_from_slice(&bits);
    for block in padded.chunks(64) {
        let mut w = [0u32; 64];
        for (i, word) in block.chunks(4).enumerate() {
            w[i] = u32::from_be_bytes(word.try_into().unwrap());
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16].wrapping_add(s0).wrapping_add(w[i - 7]).wrapping_add(s1);
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut h] = state;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let t1 = h.wrapping_add(s1).wrapping_add((e & f) ^ (!e & g)).wrapping_add(K[i]).wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let t2 = s0.wrapping_add((a & b) ^ (a & c) ^ (b & c));
            (h, g, f, e, d, c, b, a) = (g, f, e, d.wrapping_add(t1), c, b, a, t1.wrapping_add(t2));
        }
        for (sum, add) in state.iter_mut().zip([a, b, c, d, e, f, g, h]) {
            *sum = sum.wrapping_add(add);
        }
    }
    let out: Vec<u8> = state.iter().flat_map(|word| word.to_be_bytes()).collect();
    unsafe { std::ptr::copy_nonoverlapping(out.as_ptr(), md, 32) };
    md
}
