//! The engine's verified boot module on a machine without Apple's frameworks.
//!
//! `android.rs`, `sparse.rs`, `avb.rs` and `avb/tests.rs` are the engine's own
//! files after the patch series. setup.sh changes two things in `avb.rs`. It
//! drops the two `#[link(... kind = "framework")]` lines, and it adds
//! `pub mod review;` at the end. `apple.rs` answers the CommonCrypto, Core
//! Foundation and Security calls with OpenSSL.

#![allow(dead_code)]

// The fixes use it. The unchanged avb.rs does not.
use libc as _;

pub mod android;
mod apple;
pub mod avb;
pub mod sparse;
