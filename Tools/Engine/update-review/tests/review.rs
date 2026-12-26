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

/// The same numbers for every run.
fn random(state: &mut u64, below: usize) -> usize {
    *state ^= *state << 13;
    *state ^= *state >> 7;
    *state ^= *state << 17;
    (*state >> 11) as usize % below.max(1)
}

/// A manifest with one or two things wrong, as bytes.
fn spoiled(good: &str, state: &mut u64) -> Vec<u8> {
    let mut text = good.as_bytes().to_vec();
    for _ in 0..1 + random(state, 2) {
        if text.is_empty() {
            break;
        }
        let at = random(state, text.len());
        match random(state, 7) {
            0 => text[at] ^= 1 << random(state, 8),
            1 => text[at] = [0, b'\n', b' ', b'9', 0xff, b'-'][random(state, 6)],
            2 => text.truncate(at),
            3 => text.extend_from_slice(&good.as_bytes()[at.min(good.len())..]),
            4 => {
                // A whole line again, or gone.
                let lines: Vec<&str> = good.split_inclusive('\n').collect();
                let line = random(state, lines.len());
                let mut all = lines.clone();
                if random(state, 2) == 0 {
                    all.insert(line, lines[line]);
                } else {
                    all.remove(line);
                }
                text = all.concat().into_bytes();
            }
            5 => {
                // A number at the edge of its range.
                let edge = ["0", "4294967295", "4294967296", "18446744073709551615", "18446744073709551616", "-1", "+1", "01"][random(state, 8)];
                let digits = text[at..].iter().take_while(|b| b.is_ascii_digit()).count();
                text.splice(at..at + digits, edge.bytes());
            }
            _ => text.insert(at, [b' ', b'\n', b'\r', b'\t', b'='][random(state, 5)]),
        }
    }
    text
}

/// Attack 3. A manifest that got damaged makes the instance `damaged`, or
/// `new-layout` if its first line counts up. It ends in no panic and no wait,
/// and no start, update or revert after it removes or changes a thing.
#[test]
fn a_damaged_manifest_costs_nothing() {
    let place = Place::installed("spoiled");
    place.update_to(&SECOND).unwrap();
    drop(place.run("written by 2"));
    let good = place.manifest();
    assert!(good.contains("state pending 1\n") && good.contains("previous 1\n"), "{good}");
    let mut state = 0x9e37_79b9_7f4a_7c15u64;
    let (mut damaged, mut newer) = (0, 0);
    for round in 0..4000 {
        let text = spoiled(&good, &mut state);
        if text == good.as_bytes() {
            continue;
        }
        place.set_manifest(&text);
        let before = place.everything();
        let said = place.state();
        match said.as_str() {
            "state=damaged reason=manifest" => damaged += 1,
            "state=new-layout" => newer += 1,
            other => panic!("round {round}: {other}\n{}", String::from_utf8_lossy(&text)),
        }
        let start = prepare(&Request { boot: green(), check: &check, ..place.request() });
        assert!(matches!(start, Err(Problem::Refused("damaged" | "new-layout", _))), "round {round}");
        assert!(matches!(place.update_to(&SECOND), Err(Problem::Refused("damaged" | "new-layout", _))), "round {round}");
        assert!(matches!(place.revert(), Err(Problem::Refused("damaged" | "new-layout", _))), "round {round}");
        assert!(matches!(place.revert_unused(2), Err(Problem::Update("not-unused", _) | Problem::Refused("new-layout", _))), "round {round}");
        // `update_to` writes its images into the image folder, outside the instance.
        assert_eq!(place.everything(), before, "round {round}: {said}");
    }
    assert!(damaged > 3000 && newer > 0, "{damaged} {newer}");
    // And with the right manifest back, everything is as it was.
    place.set_manifest(&good);
    assert!(place.state().starts_with("state=pending attempts=1 started=yes current=2 "), "{}", place.state());
    assert_eq!((place.data(1), place.data(2)), ("written by 1".into(), "written by 2".into()));
}

/// Attack 3. The parser alone, on many more manifests, also ones whose sum
/// is right: it takes exactly what the engine would write, and numbers that
/// make sense together.
#[test]
fn the_parser_takes_its_own_text_and_nothing_else() {
    let place = Place::installed("parser");
    place.update_to(&SECOND).unwrap();
    let good = place.manifest();
    let body = &good[..good.rfind("end ").unwrap()];
    let mut state = 0x2545_f491_4f6c_dd1du64;
    let mut taken = 0;
    for _ in 0..300_000 {
        let text = spoiled(body, &mut state);
        let Ok(text) = String::from_utf8(text) else { continue };
        let text = with_sum(&text);
        let Ok(Some(manifest)) = Manifest::parse(&text) else { continue };
        taken += 1;
        assert_eq!(manifest.text(), text);
        let named: Vec<u32> = manifest.making.into_iter().chain(manifest.dropping).chain(manifest.ready.iter().flat_map(Ready::releases).map(|release| release.number)).collect();
        assert!(named.iter().all(|number| (1..=manifest.last).contains(number)), "{text}");
        assert!((1..named.len()).all(|at| !named[..at].contains(&named[at])), "{text}");
    }
    assert!(taken > 100, "{taken}");
}

/// For REPORT.md: what a confirm before the start does on the series as it is.
#[test]
#[ignore = "prints, and holds only before fix 01"]
fn what_an_early_confirm_does_today() {
    let place = Place::installed("early-today");
    place.update_to(&SECOND).unwrap();
    let instance = place.hold();
    println!("confirm before begin: {:?}", instance.confirm(2));
    println!("state: {}", place.state());
    println!("folders: {:?}", place.folders());
}

/// An engine with an update that waits, and then the app's mistake: it moves
/// the folder aside while the engine lives and puts another instance there.
fn moved_under_an_engine(name: &str) -> (Place, Instance, Place) {
    let place = Place::installed(name);
    place.update_to(&SECOND).unwrap();
    let engine = place.begin();
    let other = Place::installed(&format!("{name}-other"));
    fs::rename(&place.instance, place.root.join("aside")).unwrap();
    fs::rename(&other.instance, &place.instance).unwrap();
    (place, engine, other)
}

/// Finding 2, and question 16. The engine's lock is on a file, and its writes
/// go by the folder's path for as long as it lives. After the folder moved,
/// they may not land in whatever is at that path now.
#[test]
fn an_engine_writes_only_into_the_folder_it_holds() {
    let (place, engine, _other) = moved_under_an_engine("moved");
    let before = place.everything();
    assert_eq!(place.state(), format!("state=confirmed current=1 label=first vbmeta={} android=17 patch-system=2026-12-05 patch-vendor=2026-12-05 patch-boot=2026-12-05 rollback=7 boot=green key={} data-size=4096 clone=yes", place.says("vbmeta"), "a".repeat(64)));
    // The parent is gone: the engine takes its start out of `attempts`.
    engine.asked_to_stop();
    assert_eq!(place.everything(), before, "the instance that is there now is not this engine's");
    assert!(engine.confirm(2).is_err());
    assert!(engine.begin(Indexes::new()).is_err());
    assert_eq!(place.everything(), before);
}

/// For REPORT.md: what the same costs on the series as it is.
#[test]
#[ignore = "prints, and holds only before fix 09"]
fn what_a_moved_folder_costs_today() {
    let (place, engine, _other) = moved_under_an_engine("moved-today");
    println!("the other instance: {}", place.state().split(" vbmeta").next().unwrap());
    engine.asked_to_stop();
    println!("after the engine's stop: {}", place.state());
    println!("a confirm for the engine's update: {:?}", engine.confirm(2));
    println!("then: {} folders {:?}", place.state().split(" vbmeta").next().unwrap(), place.folders());
}
