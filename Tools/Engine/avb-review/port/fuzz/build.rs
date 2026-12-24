//! Links OpenSSL's libcrypto. A machine without the development package has
//! only the versioned file. Name it in AVB_REVIEW_LIBCRYPTO.
fn main() {
    println!("cargo:rerun-if-env-changed=AVB_REVIEW_LIBCRYPTO");
    match std::env::var("AVB_REVIEW_LIBCRYPTO") {
        Ok(path) if !path.is_empty() => println!("cargo:rustc-link-arg={path}"),
        _ => println!("cargo:rustc-link-lib=dylib=crypto"),
    }
}
