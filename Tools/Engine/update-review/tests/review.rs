//! Tests of the review. setup.sh copies this file to
//! `instance/tests/updates/review.rs`, where it sees the helpers of the
//! engine's own tests. Each says what should hold. REPORT.md names the ones
//! that fail on the series as it is, and the fix that each belongs to.

use super::*;

fn private(path: &Path) {
    fs::DirBuilder::new().mode(0o700).create(path).unwrap();
}

/// Finding 1. control.sock listens before `begin` counts the start, so a
/// confirm can come first.
#[test]
fn a_confirm_before_android_runs_changes_nothing() {
    let place = Place::installed("early");
    place.update_to(&SECOND).unwrap();
    let instance = place.hold();
    assert!(instance.confirm(2).is_err(), "nothing runs yet that could be confirmed");
    assert!(place.state().starts_with("state=pending attempts=0 started=no "), "{}", place.state());
    assert_eq!(place.folders(), [1, 2], "the release from before is still there");
    // Once it runs, the same confirm raises the indexes as it should.
    instance.begin(check(&instance.disks(), &Indexes::new()).unwrap().rollback).unwrap();
    instance.confirm(2).unwrap();
    assert_eq!(place.says("rollback"), "8");
    assert_eq!(place.folders(), [2]);
}

/// Finding 2. One engine at a time, also when somebody replaced vm.lock under
/// the first, as a restore of the folder does.
#[test]
fn a_replaced_lock_file_lets_no_second_engine_in() {
    let place = Place::new("relock");
    let first = prepare(&place.request()).unwrap();
    fs::remove_file(place.instance.join("vm.lock")).unwrap();
    assert_eq!(place.word(), "busy");
    drop(first);
    place.start();
}

/// Finding 3. A `disks-` folder is one whatever way its number is written.
#[test]
fn a_disks_folder_under_another_spelling_is_not_overlooked() {
    let place = Place::new("spelling");
    private(&place.instance);
    private(&place.instance.join("disks-4294967296"));
    fs::write(place.instance.join("vm.lock"), b"").unwrap();
    place.is_refused("state=damaged reason=no-manifest", "damaged");
    for name in ["disks-01", "disks-00000000000000000001", "disks-99999999999999999999"] {
        let place = Place::new("spelling-beside");
        place.start();
        private(&place.instance.join(name));
        place.is_refused("state=damaged reason=unknown-disks", "damaged");
    }
}

/// Finding 4. `state` prints what the manifest says, so the manifest may say
/// only what fits in a line of `key=value` pairs.
#[test]
fn a_manifest_holds_only_words_that_state_can_print() {
    let place = Place::new("words");
    place.start();
    let whole = place.manifest();
    let body = &whole[..whole.rfind("end ").unwrap()];
    assert!(body.contains(" - - - -\n"));
    let date = "2026-12-05";
    let odd = [
        format!("17=x {date} {date} {date}"),
        format!("17 {date} {date} state=none"),
        format!(" {date} {date} {date}"),
        format!("1\t7 {date} {date} {date}"),
        format!("17 {date} {date} 2026\u{2028}12"),
        format!("17 {date} {date} 2026\r12"),
    ];
    for facts in odd {
        place.set_manifest(with_sum(&body.replace("- - - -", &facts)));
        place.is_refused("state=damaged reason=manifest", "damaged");
    }
    for location in ["a=b", "", "\u{a0}"] {
        place.set_manifest(with_sum(&format!("{body}rollback {location} 5\n")));
        place.is_refused("state=damaged reason=manifest", "damaged");
    }
    // What the engine writes itself still reads.
    place.set_manifest(with_sum(&format!("{}rollback 0 5\nrollback system_other 5\n", body.replace("- - - -", &format!("17.1 {date} {date} {date}")))));
    assert!(place.state().contains(" android=17.1 patch-system=2026-12-05 patch-vendor=2026-12-05 patch-boot=2026-12-05 rollback=5 "), "{}", place.state());
}

/// Finding 5. A start that is refused changes nothing, and that includes the
/// lock file of a folder that never had one.
#[test]
fn a_refused_start_leaves_no_lock_file() {
    let place = Place::new("no-lock");
    private(&place.instance);
    private(&place.instance.join("disks-1"));
    place.is_refused("state=damaged reason=no-manifest", "damaged");
    fs::remove_dir(place.instance.join("disks-1")).unwrap();
    fs::write(place.instance.join("userdata.img"), b"from before").unwrap();
    place.is_refused("state=old-layout", "old-layout");
    fs::remove_file(place.instance.join("userdata.img")).unwrap();
    place.set_manifest("emulatte-instance 2\n");
    place.is_refused("state=new-layout", "new-layout");
    assert!(update(&Update { instance: &place.instance, images: &place.images, label: "x", boot: green(), check: &check }).is_err());
    assert!(!place.instance.join("vm.lock").exists());
}

/// Question 16. An app that wants to move a folder can ask whether an engine
/// still holds it.
#[test]
fn state_says_when_an_engine_holds_the_instance() {
    let place = Place::installed("held");
    assert!(!place.state().contains("held="), "{}", place.state());
    let engine = place.hold();
    assert!(place.state().ends_with(" held=yes"), "{}", place.state());
    // Asking takes nothing from the engine, and from no other start.
    drop(engine);
    assert!(!place.state().contains("held="), "{}", place.state());
    drop(place.hold());
}

/// What holds on the series as it is. The numbers of folders never wrap.
#[test]
fn the_last_number_is_the_last() {
    let place = Place::new("last");
    private(&place.instance);
    place.set_manifest(with_sum(&format!("emulatte-instance 1\nstate new\nlast {}\n", u32::MAX)));
    assert_eq!(place.state(), "state=none clone=yes");
    assert!(matches!(prepare(&place.request()), Err(Problem::Io(_))));
    assert_eq!(place.folders(), [0u32; 0]);
}

/// A link where a folder or a disk should be makes the instance damaged, and
/// nothing behind the link is touched.
#[test]
fn links_are_not_followed() {
    let place = Place::new("links");
    place.start();
    let (disks, aside) = (place.instance.join("disks-1"), place.root.join("aside"));
    fs::rename(&disks, &aside).unwrap();
    std::os::unix::fs::symlink(&aside, &disks).unwrap();
    place.is_refused("state=damaged reason=disks", "damaged");
    fs::remove_file(&disks).unwrap();
    fs::rename(&aside, &disks).unwrap();
    fs::rename(disks.join("userdata.img"), &aside).unwrap();
    std::os::unix::fs::symlink(&aside, disks.join("userdata.img")).unwrap();
    place.is_refused("state=damaged reason=disks", "damaged");
    // A cut-off first start whose folder is a link: the link's target stays.
    let place = Place::new("links-making");
    private(&place.instance);
    private(&place.root.join("elsewhere"));
    fs::write(place.root.join("elsewhere/precious"), b"data").unwrap();
    std::os::unix::fs::symlink(place.root.join("elsewhere"), place.instance.join("disks-1")).unwrap();
    place.set_manifest(with_sum("emulatte-instance 1\nstate new\nlast 1\nmaking 1\n"));
    fs::write(place.instance.join("vm.lock"), b"").unwrap();
    place.is_refused("state=damaged reason=unknown-disks", "damaged");
    assert_eq!(fs::read(place.root.join("elsewhere/precious")).unwrap(), b"data");
}
