//! avb-check: asks the engine's avb.rs about a folder of images.
//!
//!   avb-check verify KEY FOLDER [INSTANCE]
//!   avb-check accept KEY FOLDER INSTANCE     also raises avb.rollback
//!   avb-check serve KEY                      one "FOLDER[<tab>INSTANCE]" per line
//!   avb-check system-b SUPER                 the extents the engine reads
//!   avb-check fuzz TARGET SECONDS SEED       unsigned, signed or super
//!   avb-check seeds TARGET FOLDER            writes a starting corpus
//!
//! FOLDER holds vbmeta.img, the images it names and super.img. One line of
//! answer per question: `ok ...`, `refused PARTITION WORD REASON` or
//! `panic MESSAGE`. Exit status 0, 78 or 101, as the engine's.

use avb_port::avb::{self, review};
use std::io::{BufRead, Write};
use std::path::Path;

fn answer(key: &avb::Key, folder: &Path, instance: Option<&Path>, raise: bool) -> (String, i32) {
    // A record that cannot be saved does not stop the engine: cuttlefish.rs
    // logs it and runs on. So the answer stays `ok`, with the error beside it.
    let asked = std::panic::catch_unwind(|| {
        let verified = review::start(key, folder, instance)?;
        let saved = match instance {
            Some(instance) if raise => review::raise(instance, &verified).map_or_else(|e| format!(" not-saved={}", e.to_string().replace(' ', "_")), |_| " saved".into()),
            _ => String::new(),
        };
        Ok::<_, avb::Refusal>((verified, saved))
    });
    match asked {
        Ok(Ok((verified, saved))) => (
            format!(
                "ok size={} digest={} boot={} init_boot={} vendor_boot={} rollback={}{saved}",
                verified.vbmeta_size,
                verified.vbmeta_digest,
                review::sha256_hex(&verified.boot),
                review::sha256_hex(&verified.init_boot),
                review::sha256_hex(&verified.vendor_boot),
                review::rollback(&verified)
            ),
            0,
        ),
        Ok(Err(refusal)) => (format!("refused {} {} {}", refusal.partition, refusal.word, refusal.why.replace('\n', " ")), 78),
        Err(panic) => {
            let message = panic.downcast_ref::<String>().cloned().or(panic.downcast_ref::<&str>().map(|s| s.to_string())).unwrap_or_default();
            (format!("panic {}", message.replace('\n', " ")), 101)
        }
    }
}

fn read_key(path: &str) -> avb::Key {
    avb::Key::read(Some(Path::new(path))).unwrap_or_else(|refusal| {
        println!("refused {} {} {}", refusal.partition, refusal.word, refusal.why);
        std::process::exit(78)
    })
}

/// A small mutating fuzzer of our own, for machines without cargo fuzz. The
/// same seed gives the same inputs.
fn fuzz(target: &str, seconds: u64, seed: u64) -> ! {
    let mut corpus = review::seeds(target);
    let mut state = seed | 1;
    let mut next = |below: usize| {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        (state >> 11) as usize % below.max(1)
    };
    const VALUES: [u8; 10] = [0, 1, 2, 4, 8, 0x7f, 0x80, 0xfe, 0xff, 0x40];
    let started = std::time::Instant::now();
    let (mut runs, mut panics) = (0u64, 0u64);
    std::panic::set_hook(Box::new(|_| {}));
    while started.elapsed().as_secs() < seconds {
        for _ in 0..256 {
            let mut input = corpus[next(corpus.len())].clone();
            for _ in 0..1 + next(4) {
                if input.is_empty() {
                    break;
                }
                let at = next(input.len());
                match next(6) {
                    0 => input[at] = VALUES[next(VALUES.len())],
                    1 => input[at] ^= 1 << next(8),
                    2 => {
                        // A whole number, big or little endian, at its limits.
                        let width = [2, 4, 8][next(3)].min(input.len() - at);
                        let fill = [0, 0xff, 0x80, 0x7f][next(4)];
                        input[at..at + width].fill(fill);
                        if next(2) == 0 {
                            input[at + next(width)] = VALUES[next(VALUES.len())];
                        }
                    }
                    3 => input.truncate(at),
                    4 => {
                        let from = next(input.len());
                        let len = next(64).min(input.len() - from);
                        let piece = input[from..from + len].to_vec();
                        input.splice(at..at, piece);
                    }
                    _ => {
                        let len = next(16).min(input.len() - at);
                        input.drain(at..at + len);
                    }
                }
            }
            runs += 1;
            let ran = std::panic::catch_unwind(|| review::fuzz(target, &input));
            if let Err(panic) = ran {
                panics += 1;
                let message = panic.downcast_ref::<String>().cloned().or(panic.downcast_ref::<&str>().map(|s| s.to_string())).unwrap_or_default();
                if panics <= 5 {
                    let hex: String = input.iter().map(|b| format!("{b:02x}")).collect();
                    println!("panic {message}\ninput {hex}");
                }
            } else if next(64) == 0 && corpus.len() < 4096 {
                corpus.push(input);
            }
        }
    }
    println!("fuzz {target}: {runs} runs in {} s, seed {seed}, {panics} panics", started.elapsed().as_secs());
    std::process::exit(if panics == 0 { 0 } else { 101 })
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    match args[..] {
        ["verify", key, folder] | ["verify", key, folder, _] | ["accept", key, folder, _] => {
            let (line, status) = answer(&read_key(key), Path::new(folder), args.get(3).map(Path::new), args[0] == "accept");
            println!("{line}");
            std::process::exit(status)
        }
        ["serve", key] => {
            let key = read_key(key);
            std::panic::set_hook(Box::new(|_| {}));
            let mut out = std::io::stdout().lock();
            for line in std::io::stdin().lock().lines() {
                let line = line.unwrap();
                let (folder, instance) = match line.split_once('\t') {
                    Some((folder, instance)) => (folder, Some(Path::new(instance))),
                    None => (&line[..], None),
                };
                writeln!(out, "{}", answer(&key, Path::new(folder), instance, false).0).unwrap();
                out.flush().unwrap();
            }
        }
        ["system-b", image] => match review::system_b(Path::new(image)) {
            Some(extents) => println!("extents {}", extents.iter().map(|(at, len)| format!("{at}:{len}")).collect::<Vec<_>>().join(",")),
            None => println!("malformed"),
        },
        ["fuzz", target, seconds, seed] => fuzz(target, seconds.parse().unwrap(), seed.parse().unwrap()),
        ["seeds", target, folder] => {
            std::fs::create_dir_all(folder).unwrap();
            for (n, seed) in review::seeds(target).iter().enumerate() {
                std::fs::write(Path::new(folder).join(format!("seed-{n}")), seed).unwrap();
            }
        }
        _ => {
            eprintln!("usage: avb-check verify|accept|serve|system-b|fuzz|seeds ... (see main.rs)");
            std::process::exit(2)
        }
    }
}
