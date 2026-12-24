#![no_main]
// What the target does with its input is in review.rs, beside avb.rs.
libfuzzer_sys::fuzz_target!(|data: &[u8]| avb_port::avb::review::fuzz("unsigned", data));
