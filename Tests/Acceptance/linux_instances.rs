//! Linux stand-ins for the Mac services used by the instance tests.
#![allow(dead_code)]

mod instance;
mod pause;
mod sparse;

use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom};
use std::os::fd::{AsRawFd, BorrowedFd, FromRawFd};

mod android {
    #[link(name = "libcrypto.so.3", kind = "dylib", modifiers = "+verbatim")]
    unsafe extern "C" {
        fn SHA256(data: *const u8, size: usize, digest: *mut u8) -> *mut u8;
    }

    pub fn sha256(data: &[u8]) -> [u8; 32] {
        let mut digest = [0; 32];
        // SAFETY: the input slice and the 32-byte output live for this call.
        unsafe { SHA256(data.as_ptr(), data.len(), digest.as_mut_ptr()) };
        digest
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn mach_absolute_time() -> u64 {
    static START: std::sync::OnceLock<std::time::Instant> = std::sync::OnceLock::new();
    START.get_or_init(std::time::Instant::now).elapsed().as_nanos() as u64
}

/// Like fclonefileat, fail if the destination exists. Only the bytes matter here.
unsafe fn copy_file(source: i32, folder: i32, name: *const libc::c_char, _: u32) -> i32 {
    // SAFETY: the engine passes two open descriptors and one C string. Only
    // the newly created descriptor belongs to this function.
    let fd = unsafe { libc::openat(folder, name, libc::O_CREAT | libc::O_EXCL | libc::O_WRONLY, 0o600) };
    if fd < 0 {
        return -1;
    }
    let output = unsafe { File::from_raw_fd(fd) };
    let input = File::from(unsafe { BorrowedFd::borrow_raw(source) }.try_clone_to_owned().unwrap());
    copy_data(&input, &output).unwrap();
    0
}

/// The fixtures include large blank disks. Leave their holes empty.
fn copy_data(mut source: &File, mut target: &File) -> io::Result<()> {
    let size = source.metadata()?.len();
    target.set_len(size)?;
    let mut offset = 0;
    while offset < size as i64 {
        // SAFETY: both seeks use an open file.
        let start = unsafe { libc::lseek(source.as_raw_fd(), offset, libc::SEEK_DATA) };
        if start < 0 {
            let error = io::Error::last_os_error();
            return if error.raw_os_error() == Some(libc::ENXIO) { Ok(()) } else { Err(error) };
        }
        offset = unsafe { libc::lseek(source.as_raw_fd(), start, libc::SEEK_HOLE) };
        if offset <= start {
            return Err(io::Error::last_os_error());
        }
        source.seek(SeekFrom::Start(start as u64))?;
        target.seek(SeekFrom::Start(start as u64))?;
        io::copy(&mut source.take((offset - start) as u64), &mut target)?;
    }
    Ok(())
}
