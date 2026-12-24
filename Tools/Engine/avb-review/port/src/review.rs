//! Doors into avb.rs for the review rig. setup.sh copies this file to
//! `avb/review.rs`, so it sees the module's private items as the tests do.
//! Nothing here is part of the engine.

use super::*;
use std::sync::OnceLock;

pub fn key(data: &[u8]) -> Option<Key> {
    Key::parse(data)
}

/// What a start answers for the images in `folder`, as `verify_start` in
/// cuttlefish.rs asks: the images, then slot B's system in `super.img`.
pub fn start(key: &Key, folder: &Path, instance: Option<&Path>) -> Checked<Verified> {
    let stored = match instance {
        Some(instance) => Rollback::read(instance)?,
        None => Rollback::default(),
    };
    // What the app would pass as --avb-min-rollback, once avb.rs has it.
    #[cfg(avb_floor)]
    let stored = stored.at_least(std::env::var("AVB_REVIEW_MIN_ROLLBACK").ok().and_then(|floor| floor.parse().ok()).unwrap_or(0));
    let image = |name: &str| Some(folder.join(format!("{name}.img"))).filter(|path| path.exists());
    let mut verified = verify(key, &folder.join("vbmeta.img"), image, &stored)?;
    verify_system_other(key, &folder.join("super.img"), &stored, &mut verified.rollback)?;
    Ok(verified)
}

pub fn raise(instance: &Path, verified: &Verified) -> io::Result<()> {
    Rollback::raise(instance, &verified.rollback)
}

pub fn rollback(verified: &Verified) -> String {
    let pairs: Vec<String> = verified.rollback.0.iter().map(|(location, index)| format!("{location}:{index}")).collect();
    pairs.join(",")
}

/// Where the engine reads slot B's system from, as offset and length pairs.
pub fn system_b(super_image: &Path) -> Option<Vec<(u64, u64)>> {
    logical_partition(&std::fs::File::open(super_image).ok()?, "system_b")
}

pub fn sha256_hex(data: &[u8]) -> String {
    hex(&sha256(data))
}

unsafe extern "C" {
    static kSecAttrKeyType: *const c_void;
    static kSecAttrKeyTypeRSA: *const c_void;
    static kSecAttrKeySizeInBits: *const c_void;
    static kSecKeyAlgorithmRSASignatureMessagePKCS1v15SHA256: *const c_void;
    static kCFTypeDictionaryKeyCallBacks: u8;
    static kCFTypeDictionaryValueCallBacks: u8;
    fn CFNumberCreate(allocator: *const c_void, kind: isize, value: *const i32) -> *mut c_void;
    fn CFDataCreate(allocator: *const c_void, bytes: *const u8, len: isize) -> *const c_void;
    fn CFDataGetBytePtr(data: *const c_void) -> *const u8;
    fn CFDataGetLength(data: *const c_void) -> isize;
    fn CFDictionaryCreate(allocator: *const c_void, keys: *const *const c_void, values: *const *const c_void, count: isize, key_calls: *const u8, value_calls: *const u8) -> *const c_void;
    fn SecKeyCreateRandomKey(attributes: *const c_void, error: *mut *const c_void) -> *const c_void;
    fn SecKeyCopyPublicKey(key: *const c_void) -> *const c_void;
    fn SecKeyCopyExternalRepresentation(key: *const c_void, error: *mut *const c_void) -> *const c_void;
    fn SecKeyCreateSignature(key: *const c_void, algorithm: *const c_void, data: *const c_void, error: *mut *const c_void) -> *const c_void;
}

/// A 2048-bit key pair of this process, for the fuzz targets that sign what
/// they make. The same calls as the `Signer` in tests.rs.
struct Forge {
    private: *const c_void,
    public: Key,
}

// SAFETY: the key is made once and only read.
unsafe impl Send for Forge {}
unsafe impl Sync for Forge {}

fn copied(data: *const c_void) -> Vec<u8> {
    assert!(!data.is_null());
    // SAFETY: a live CFData.
    unsafe { std::slice::from_raw_parts(CFDataGetBytePtr(data), CFDataGetLength(data) as usize) }.to_vec()
}

fn forge() -> &'static Forge {
    static FORGE: OnceLock<Forge> = OnceLock::new();
    FORGE.get_or_init(|| {
        let bits = 2048i32;
        // SAFETY: objects of the types these calls take.
        unsafe {
            let none = std::ptr::null();
            let (keys, values) = ([kSecAttrKeyType, kSecAttrKeySizeInBits], [kSecAttrKeyTypeRSA, CFNumberCreate(none, 3, &bits).cast_const()]);
            let attributes = CFDictionaryCreate(none, keys.as_ptr(), values.as_ptr(), 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
            let private = SecKeyCreateRandomKey(attributes, std::ptr::null_mut());
            let der = copied(SecKeyCopyExternalRepresentation(SecKeyCopyPublicKey(private), std::ptr::null_mut()));
            let modulus = &der[der.len() - 5 - 256..der.len() - 5];
            let blob = [&2048u32.to_be_bytes()[..], &[0; 4], modulus, &[0; 256]].concat();
            Forge { private, public: Key::parse(&blob).unwrap() }
        }
    })
}

impl Forge {
    fn sign(&self, data: &[u8]) -> Vec<u8> {
        // SAFETY: as above.
        unsafe {
            let data = CFDataCreate(std::ptr::null(), data.as_ptr(), data.len() as isize);
            copied(SecKeyCreateSignature(self.private, kSecKeyAlgorithmRSASignatureMessagePKCS1v15SHA256, data, std::ptr::null_mut()))
        }
    }

    /// A vbmeta struct with `descriptors`, signed. `patch` changes header
    /// bytes before the signature is made: pairs of offset and value.
    fn vbmeta(&self, descriptors: &[u8], patch: &[(u8, u8)]) -> Vec<u8> {
        let mut auxiliary = [descriptors, &self.public.0].concat();
        auxiliary.resize(auxiliary.len().next_multiple_of(64), 0);
        let mut header = b"AVB0".to_vec();
        header.extend([1u32, 0].iter().flat_map(|v| v.to_be_bytes()));
        header.extend([320u64, auxiliary.len() as u64].iter().flat_map(|v| v.to_be_bytes()));
        header.extend(1u32.to_be_bytes());
        let lens = [0, 32, 32, 256, descriptors.len(), self.public.0.len(), 0, 0, 0, descriptors.len()];
        header.extend(lens.iter().flat_map(|v| (*v as u64).to_be_bytes()));
        header.resize(HEADER, 0);
        for (at, value) in patch {
            header[*at as usize] = *value;
        }
        let signed = [&header[..], &auxiliary].concat();
        let mut block = [&sha256(&signed)[..], &self.sign(&signed)].concat();
        block.resize(320, 0);
        [header, block, auxiliary].concat()
    }
}

/// Every parser that reads bytes an attacker can write without the key.
/// `data[0]` picks one.
pub fn fuzz_unsigned(data: &[u8]) {
    let Some((pick, data)) = data.split_first() else { return };
    match pick % 4 {
        0 => {
            let _ = Vbmeta::verify("vbmeta", data, &forge().public.0);
        }
        1 => {
            let _ = behind_footer(data).map(|found| Vbmeta::verify("boot", found, &forge().public.0));
        }
        2 => {
            let _ = Descriptor::all(data);
        }
        _ => {
            let folder = scratch();
            std::fs::write(folder.join(Rollback::FILE), data).unwrap();
            if let Ok(stored) = Rollback::read(folder) {
                // What it reads, it writes back the same.
                let mut accepted = Rollback::default();
                accepted.0.insert("9".into(), 1);
                Rollback::raise(folder, &accepted).unwrap();
                let again = Rollback::read(folder).unwrap();
                for (location, index) in &stored.0 {
                    assert!(again.0[location] >= *index, "{location} went down");
                }
            }
        }
    }
}

/// A folder of this process under AVB_REVIEW_SCRATCH, or under the temporary
/// folder. The files in it are a few KiB.
fn scratch() -> &'static Path {
    static FOLDER: OnceLock<PathBuf> = OnceLock::new();
    FOLDER.get_or_init(|| {
        let root = std::env::var_os("AVB_REVIEW_SCRATCH").map(PathBuf::from).unwrap_or_else(std::env::temp_dir);
        let folder = root.join(format!("avb-review-{}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();
        folder
    })
}

/// Descriptors and header bytes that carry a good signature, through the
/// whole of `verify`. The first byte says how many header bytes to change.
pub fn fuzz_signed(data: &[u8]) {
    let Some((count, data)) = data.split_first() else { return };
    let count = (*count as usize % 5).min(data.len() / 2);
    let (patch, descriptors) = data.split_at(count * 2);
    let patch: Vec<(u8, u8)> = patch.chunks(2).map(|pair| (pair[0], pair[1])).collect();
    let forge = forge();
    let folder = scratch();
    static MADE: OnceLock<()> = OnceLock::new();
    MADE.get_or_init(|| {
        for name in ["boot", "init_boot", "vendor_boot", "vbmeta_system"] {
            let chained = forge.vbmeta(&[], &[]);
            let mut image = vec![name.len() as u8; BLOCK];
            image.extend(&chained);
            image.resize(3 * BLOCK - FOOTER, 0);
            image.extend(b"AVBf\0\0\0\x01\0\0\0\0");
            image.extend([BLOCK as u64, BLOCK as u64, chained.len() as u64].iter().flat_map(|v| v.to_be_bytes()));
            image.resize(3 * BLOCK, 0);
            std::fs::write(folder.join(format!("{name}.img")), if name.starts_with("vbmeta") { &chained } else { &image }).unwrap();
        }
    });
    std::fs::write(folder.join("vbmeta.img"), forge.vbmeta(descriptors, &patch)).unwrap();
    let image = |name: &str| Some(folder.join(format!("{name}.img"))).filter(|path| path.exists());
    if let Ok(verified) = verify(&forge.public, &folder.join("vbmeta.img"), image, &Rollback::default()) {
        // Whatever it runs is the start of the image, never more.
        for (name, run) in [("boot", &verified.boot), ("init_boot", &verified.init_boot), ("vendor_boot", &verified.vendor_boot)] {
            let whole = std::fs::read(folder.join(format!("{name}.img"))).unwrap();
            assert!(whole.starts_with(run), "{name}");
        }
    }
}

/// A table of partitions with right checksums and any numbers, through the
/// whole of `verify_system_other`. The input is the header's bytes from the
/// table descriptors on, then the tables.
pub fn fuzz_super(data: &[u8]) {
    let (described, tables) = data.split_at(data.len().min(48));
    let tables = &tables[..tables.len().min(4096 - 256)];
    let mut image = vec![0u8; 1 << 16];
    let mut geometry = [&0x616c_4467u32.to_le_bytes()[..], &52u32.to_le_bytes(), &[0; 32], &4096u32.to_le_bytes(), &2u32.to_le_bytes(), &4096u32.to_le_bytes()].concat();
    let sealed = sha256(&geometry);
    geometry[8..40].copy_from_slice(&sealed);
    image[4096..4096 + 52].copy_from_slice(&geometry);
    image[8192..8192 + 52].copy_from_slice(&geometry);
    let mut header = [&0x414c_5030u32.to_le_bytes()[..], &[10, 0, 2, 0], &256u32.to_le_bytes(), &[0; 32], &(tables.len() as u32).to_le_bytes(), &sha256(tables)].concat();
    header.extend(described);
    header.resize(256, 0);
    let sealed = sha256(&header);
    header[12..44].copy_from_slice(&sealed);
    // Both copies, as lpmake writes them: the second after the two slots.
    for at in [12288, 12288 + 2 * 4096] {
        image[at..at + 256].copy_from_slice(&header);
        image[at + 256..at + 256 + tables.len()].copy_from_slice(tables);
    }
    let path = scratch().join("super.img");
    std::fs::write(&path, &image).unwrap();
    let _ = verify_system_other(&forge().public, &path, &Rollback::default(), &mut Rollback::default());
}

/// Seeds for the fuzz targets: inputs that get past the first checks.
pub fn seeds(target: &str) -> Vec<Vec<u8>> {
    let forge = forge();
    let be = |values: &[u32]| -> Vec<u8> { values.iter().flat_map(|v| v.to_be_bytes()).collect() };
    let le = |values: &[u32]| -> Vec<u8> { values.iter().flat_map(|v| v.to_le_bytes()).collect() };
    let described = |tag: u64, fixed: Vec<u8>, variable: &[&[u8]]| {
        let mut body = [fixed, variable.concat()].concat();
        body.resize(body.len().next_multiple_of(8), 0);
        [&tag.to_be_bytes()[..], &(body.len() as u64).to_be_bytes(), &body].concat()
    };
    let mut name = [0u8; 32];
    name[..6].copy_from_slice(b"sha256");
    let digest = sha256(&[&b"salt"[..], &[4u8; BLOCK]].concat());
    let hash = described(2, [&(BLOCK as u64).to_be_bytes()[..], &name, &be(&[4, 4, 32, 0]), &[0; 60]].concat(), &[b"boot", b"salt", &digest]);
    let chain = described(4, [be(&[2, 13, forge.public.0.len() as u32, 0]), vec![0; 60]].concat(), &[b"vbmeta_system", &forge.public.0]);
    let tree = described(
        1,
        [&be(&[1])[..], &(BLOCK as u64).to_be_bytes(), &[0; 16], &be(&[4096, 4096, 0]), &[0; 16], &name, &be(&[6, 4, 32, 0]), &[0; 60]].concat(),
        // One block: its salted hash is the root.
        &[b"system", b"salt", &sha256(&[&b"salt"[..], &[7; BLOCK]].concat())],
    );
    let property = described(0, [8u64.to_be_bytes(), 2u64.to_be_bytes()].concat(), &[b"property", &[0], b"17", &[0]]);
    let all = [hash.clone(), chain.clone(), tree.clone(), property].concat();
    match target {
        "unsigned" => {
            let vbmeta = forge.vbmeta(&all, &[]);
            let mut footed = vbmeta.clone();
            footed.resize(BLOCK - FOOTER, 0);
            footed.extend(b"AVBf\0\0\0\x01\0\0\0\0");
            footed.extend([0u64, 0, vbmeta.len() as u64].iter().flat_map(|v| v.to_be_bytes()));
            footed.resize(BLOCK, 0);
            vec![[&[0][..], &vbmeta].concat(), [&[1][..], &footed].concat(), [&[2][..], &all].concat(), b"\x030 5\n1 7\nsystem_other 7\n".to_vec()]
        }
        "signed" => vec![[&[0][..], &all].concat(), [&[1, 123, 1][..], &hash, &chain].concat(), [&[0][..], &tree].concat()],
        _ => {
            let mut entry = b"system_b".to_vec();
            entry.resize(36, 0);
            entry.extend(le(&[1, 0, 1, 0]));
            let extent = [&8u64.to_le_bytes()[..], &le(&[0]), &64u64.to_le_bytes(), &le(&[0])].concat();
            vec![[le(&[0, 1, 52, 52, 1, 24, 76, 0, 48, 76, 0, 64]), entry, extent].concat()]
        }
    }
}

pub fn fuzz(target: &str, data: &[u8]) {
    match target {
        "unsigned" => fuzz_unsigned(data),
        "signed" => fuzz_signed(data),
        _ => fuzz_super(data),
    }
}
