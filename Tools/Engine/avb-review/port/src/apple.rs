//! The few Apple calls that avb.rs and its tests make, answered by OpenSSL.
//!
//! Objects are boxes that `CFRelease` frees. Nothing counts references,
//! because avb.rs gives each object one owner and the tests leak theirs.

use std::ffi::{c_char, c_int, c_void};

type Ref = *const c_void;

unsafe extern "C" {
    fn SHA256(data: *const u8, len: usize, md: *mut u8) -> *mut u8;
    fn SHA512(data: *const u8, len: usize, md: *mut u8) -> *mut u8;
    fn EVP_sha256() -> Ref;
    fn EVP_sha512() -> Ref;
    fn EVP_MD_CTX_new() -> *mut c_void;
    fn EVP_MD_CTX_free(ctx: *mut c_void);
    fn EVP_DigestVerifyInit(ctx: *mut c_void, pctx: *mut c_void, md: Ref, engine: *mut c_void, key: *mut c_void) -> c_int;
    fn EVP_DigestVerify(ctx: *mut c_void, signature: *const u8, len: usize, data: *const u8, data_len: usize) -> c_int;
    fn EVP_DigestSignInit(ctx: *mut c_void, pctx: *mut c_void, md: Ref, engine: *mut c_void, key: *mut c_void) -> c_int;
    fn EVP_DigestSign(ctx: *mut c_void, signature: *mut u8, len: *mut usize, data: *const u8, data_len: usize) -> c_int;
    fn EVP_PKEY_Q_keygen(context: *mut c_void, properties: *const c_char, kind: *const c_char, ...) -> *mut c_void;
    fn EVP_PKEY_free(key: *mut c_void);
    fn d2i_PublicKey(kind: c_int, key: *mut *mut c_void, der: *mut *const u8, len: std::ffi::c_long) -> *mut c_void;
    fn i2d_PublicKey(key: *const c_void, der: *mut *mut u8) -> c_int;
    fn ERR_clear_error();
}

const EVP_PKEY_RSA: c_int = 6;

enum Object {
    Data(Vec<u8>),
    Number(i32),
    Dictionary(Vec<(Ref, Ref)>),
    Key(*mut c_void),
}

fn object(object: Object) -> Ref {
    Box::into_raw(Box::new(object)) as Ref
}

/// SAFETY: `object` came from `object()` and was not released.
unsafe fn borrowed<'a>(object: Ref) -> &'a Object {
    unsafe { &*(object as *const Object) }
}

/// A constant whose only meaning is its address.
#[repr(transparent)]
pub struct Constant(Ref);

// SAFETY: nobody reads through the pointer.
unsafe impl Sync for Constant {}

static NAMES: [u8; 8] = [0; 8];

macro_rules! constants {
    ($($name:ident = $index:expr),* $(,)?) => {
        $(
            #[unsafe(no_mangle)]
            #[allow(non_upper_case_globals)]
            pub static $name: Constant = Constant(&raw const NAMES[$index] as Ref);
        )*
    };
}

constants! {
    kSecAttrKeyType = 0,
    kSecAttrKeyTypeRSA = 1,
    kSecAttrKeyClass = 2,
    kSecAttrKeyClassPublic = 3,
    kSecAttrKeySizeInBits = 4,
    kSecKeyAlgorithmRSASignatureMessagePKCS1v15SHA256 = 5,
    kSecKeyAlgorithmRSASignatureMessagePKCS1v15SHA512 = 6,
}

#[unsafe(no_mangle)]
#[allow(non_upper_case_globals)]
pub static kCFTypeDictionaryKeyCallBacks: u8 = 0;
#[unsafe(no_mangle)]
#[allow(non_upper_case_globals)]
pub static kCFTypeDictionaryValueCallBacks: u8 = 0;

#[unsafe(no_mangle)]
pub unsafe extern "C" fn CC_SHA256(data: *const u8, len: u32, md: *mut u8) -> *mut u8 {
    unsafe { SHA256(data, len as usize, md) }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn CC_SHA512(data: *const u8, len: u32, md: *mut u8) -> *mut u8 {
    unsafe { SHA512(data, len as usize, md) }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn CFDataCreate(_allocator: Ref, bytes: *const u8, len: isize) -> Ref {
    let bytes = if len == 0 { &[][..] } else { unsafe { std::slice::from_raw_parts(bytes, len as usize) } };
    object(Object::Data(bytes.to_vec()))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn CFDataGetBytePtr(data: Ref) -> *const u8 {
    match unsafe { borrowed(data) } {
        Object::Data(bytes) => bytes.as_ptr(),
        _ => std::ptr::null(),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn CFDataGetLength(data: Ref) -> isize {
    match unsafe { borrowed(data) } {
        Object::Data(bytes) => bytes.len() as isize,
        _ => 0,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn CFNumberCreate(_allocator: Ref, _kind: isize, value: *const i32) -> *mut c_void {
    object(Object::Number(unsafe { *value })) as *mut c_void
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn CFDictionaryCreate(_allocator: Ref, keys: *const Ref, values: *const Ref, count: isize, _key_calls: *const u8, _value_calls: *const u8) -> Ref {
    let pair = |i| unsafe { (*keys.add(i), *values.add(i)) };
    object(Object::Dictionary((0..count as usize).map(pair).collect()))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn CFRelease(released: Ref) {
    let released = unsafe { Box::from_raw(released as *mut Object) };
    if let Object::Key(key) = *released {
        unsafe { EVP_PKEY_free(key) };
    }
}

/// An RSA public key from its RSAPublicKey encoding, which is what avb.rs
/// builds and what Security.framework takes for this key type and class.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn SecKeyCreateWithData(data: Ref, _attributes: Ref, _error: *mut Ref) -> Ref {
    let Object::Data(der) = (unsafe { borrowed(data) }) else { return std::ptr::null() };
    let mut at = der.as_ptr();
    let key = unsafe { d2i_PublicKey(EVP_PKEY_RSA, std::ptr::null_mut(), &mut at, der.len() as std::ffi::c_long) };
    // Like Apple's, it takes nothing after the key.
    if key.is_null() || at != unsafe { der.as_ptr().add(der.len()) } {
        unsafe { ERR_clear_error() };
        if !key.is_null() {
            unsafe { EVP_PKEY_free(key) };
        }
        return std::ptr::null();
    }
    object(Object::Key(key))
}

fn digest(algorithm: Ref) -> Ref {
    if algorithm == kSecKeyAlgorithmRSASignatureMessagePKCS1v15SHA512.0 { unsafe { EVP_sha512() } } else { unsafe { EVP_sha256() } }
}

/// PKCS #1 v1.5, which is OpenSSL's padding for RSA unless told otherwise.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn SecKeyVerifySignature(key: Ref, algorithm: Ref, message: Ref, signature: Ref, _error: *mut Ref) -> u8 {
    let (Object::Key(key), Object::Data(message), Object::Data(signature)) = (unsafe { (borrowed(key), borrowed(message), borrowed(signature)) }) else { return 0 };
    unsafe {
        let context = EVP_MD_CTX_new();
        let good = EVP_DigestVerifyInit(context, std::ptr::null_mut(), digest(algorithm), std::ptr::null_mut(), *key) == 1
            && EVP_DigestVerify(context, signature.as_ptr(), signature.len(), message.as_ptr(), message.len()) == 1;
        EVP_MD_CTX_free(context);
        ERR_clear_error();
        good as u8
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn SecKeyCreateRandomKey(attributes: Ref, _error: *mut Ref) -> Ref {
    let Object::Dictionary(pairs) = (unsafe { borrowed(attributes) }) else { return std::ptr::null() };
    let bits = pairs.iter().find(|(key, _)| *key == kSecAttrKeySizeInBits.0).map(|(_, value)| unsafe { borrowed(*value) });
    let Some(Object::Number(bits)) = bits else { return std::ptr::null() };
    let key = unsafe { EVP_PKEY_Q_keygen(std::ptr::null_mut(), std::ptr::null(), c"RSA".as_ptr(), *bits as usize) };
    if key.is_null() { std::ptr::null() } else { object(Object::Key(key)) }
}

/// The tests leak their keys, so the public half can be the same object.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn SecKeyCopyPublicKey(key: Ref) -> Ref {
    key
}

/// RSAPublicKey, as Security.framework writes an RSA public key.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn SecKeyCopyExternalRepresentation(key: Ref, _error: *mut Ref) -> Ref {
    let Object::Key(key) = (unsafe { borrowed(key) }) else { return std::ptr::null() };
    let len = unsafe { i2d_PublicKey(*key, std::ptr::null_mut()) };
    if len <= 0 {
        return std::ptr::null();
    }
    let mut der = vec![0u8; len as usize];
    let mut at = der.as_mut_ptr();
    unsafe { i2d_PublicKey(*key, &mut at) };
    object(Object::Data(der))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn SecKeyCreateSignature(key: Ref, algorithm: Ref, data: Ref, _error: *mut Ref) -> Ref {
    let (Object::Key(key), Object::Data(data)) = (unsafe { (borrowed(key), borrowed(data)) }) else { return std::ptr::null() };
    unsafe {
        let context = EVP_MD_CTX_new();
        let mut len = 0usize;
        let mut signature = Vec::new();
        let good = EVP_DigestSignInit(context, std::ptr::null_mut(), digest(algorithm), std::ptr::null_mut(), *key) == 1
            && EVP_DigestSign(context, std::ptr::null_mut(), &mut len, data.as_ptr(), data.len()) == 1
            && {
                signature.resize(len, 0);
                EVP_DigestSign(context, signature.as_mut_ptr(), &mut len, data.as_ptr(), data.len()) == 1
            };
        EVP_MD_CTX_free(context);
        signature.truncate(len);
        if good { object(Object::Data(signature)) } else { std::ptr::null() }
    }
}
