//! The engine's instance layout on a machine without APFS.
//!
//! `android.rs`, `sparse.rs`, `instance.rs` and its tests are the engine's own
//! files after the patch series. setup.sh adds one line at the end of
//! `instance.rs`, `use crate::shim as libc;`, and one at the end of
//! `instance/tests/updates.rs`, `mod review;`. `shim.rs` answers the calls that only
//! macOS has: clonefile, copyfile, getattrlist and CommonCrypto's SHA-256.

#![allow(dead_code)]

pub mod android;
pub mod instance;
mod shim;
pub mod sparse;
