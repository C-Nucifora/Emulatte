//! Links OpenSSL's libcrypto. A machine without the development package has
//! only the versioned file. Name it in AVB_REVIEW_LIBCRYPTO.
fn main() {
    // review.rs builds against avb.rs with and without the fixes. Only the
    // fixed one has a floor under the rollback indexes.
    println!("cargo:rustc-check-cfg=cfg(avb_floor)");
    println!("cargo:rerun-if-changed=src/avb.rs");
    if std::fs::read_to_string("src/avb.rs").is_ok_and(|source| source.contains("fn at_least(")) {
        println!("cargo:rustc-cfg=avb_floor");
    }
    println!("cargo:rerun-if-env-changed=AVB_REVIEW_LIBCRYPTO");
    match std::env::var("AVB_REVIEW_LIBCRYPTO") {
        Ok(path) if !path.is_empty() => println!("cargo:rustc-link-arg={path}"),
        _ => println!("cargo:rustc-link-lib=dylib=crypto"),
    }
}
