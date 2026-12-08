//! `cargo run --release --bin bench -- [--rule-text] [--corpus F] [--passes N] <list.txt>...`
//!
//! Measures, for the given filter lists: validation and compile time,
//! serialized size, cold load (read + SHA-256 + deserialize) time, resident
//! memory of a loaded engine (in a fresh child process), per-request
//! decision latency p50/p95/p99 over the synthetic corpus, and decision
//! counts per policy.
//!
//! The corpus is synthetic (fixtures/corpus.tsv, from gen-corpus): its block
//! counts exercise the engine, they are NOT real-world blocking rates.

use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant};

use sydora_privacy::engine::{
    CompileOptions, ListSource, PrivacyEngine, RequestType, list_stats, sha256_hex,
};
use sydora_privacy::policy::{Policy, ProfilePolicy};

struct Args {
    lists: Vec<PathBuf>,
    corpus: PathBuf,
    passes: usize,
    rule_text: bool,
    child_load: Option<PathBuf>,
}

fn parse_args() -> Args {
    let mut args = Args {
        lists: Vec::new(),
        corpus: Path::new(env!("CARGO_MANIFEST_DIR")).join("fixtures/corpus.tsv"),
        passes: 20,
        rule_text: false,
        child_load: None,
    };
    let mut it = std::env::args().skip(1);
    while let Some(a) = it.next() {
        match a.as_str() {
            "--rule-text" => args.rule_text = true,
            "--corpus" => args.corpus = it.next().expect("--corpus FILE").into(),
            "--passes" => args.passes = it.next().expect("--passes N").parse().expect("number"),
            "--child-load" => args.child_load = Some(it.next().expect("cache file").into()),
            _ => args.lists.push(a.into()),
        }
    }
    args
}

/// Resident set size of this process in KiB, from `ps` (no unsafe code).
fn rss_kib() -> u64 {
    let out = Command::new("/bin/ps")
        .args(["-o", "rss=", "-p", &std::process::id().to_string()])
        .output()
        .expect("ps");
    String::from_utf8_lossy(&out.stdout)
        .trim()
        .parse()
        .unwrap_or(0)
}

fn ms(d: Duration) -> f64 {
    d.as_secs_f64() * 1000.0
}

fn median(mut v: Vec<Duration>) -> Duration {
    v.sort();
    v[v.len() / 2]
}

fn percentile(sorted: &[u64], p: f64) -> u64 {
    let i = ((sorted.len() as f64 - 1.0) * p).round() as usize;
    sorted[i]
}

/// Child mode: load one cache file in a fresh process and report memory.
fn child_load(path: &Path) {
    let before = rss_kib();
    let t = Instant::now();
    let bytes = std::fs::read(path).expect("read cache");
    let engine = PrivacyEngine::from_cache(&bytes).expect("cache loads");
    let load = t.elapsed();
    drop(bytes);
    let after = rss_kib();
    // Touch the engine so it isn't optimized away.
    let d = engine.check(
        "https://example.com/x.js",
        "https://example.com/",
        RequestType::Script,
        &ProfilePolicy::default(),
    );
    println!("{} {} {:.3} {}", before, after, ms(load), d.block as u8);
}

fn main() {
    let args = parse_args();
    if let Some(path) = &args.child_load {
        child_load(path);
        return;
    }
    if args.lists.is_empty() {
        eprintln!("usage: bench [--rule-text] [--corpus F] [--passes N] <list.txt>...");
        std::process::exit(2);
    }
    let options = CompileOptions {
        keep_rule_text: args.rule_text,
    };

    println!("# sydora-privacy bench");
    println!(
        "adblock-rust {} | keep_rule_text={}",
        sydora_privacy::engine::ADBLOCK_VERSION,
        args.rule_text
    );

    // Lists: read (not timed), then validated with adblock-rust's parser.
    let mut texts = Vec::new();
    for path in &args.lists {
        let text = std::fs::read_to_string(path).expect("list is UTF-8 text");
        let id = path.file_stem().unwrap().to_string_lossy().to_string();
        let t = Instant::now();
        let stats = list_stats(&text);
        let v = t.elapsed();
        println!(
            "list {id}: {} bytes, {} lines, {} network + {} cosmetic rules, {} ignored, {} parse errors ({:.3} %), validate {:.1} ms",
            text.len(),
            stats.lines,
            stats.network,
            stats.cosmetic,
            stats.ignored,
            stats.errors,
            100.0 * stats.errors as f64 / (stats.rules() + stats.errors).max(1) as f64,
            ms(v)
        );
        let sha = sha256_hex(text.as_bytes());
        texts.push((id, sha, text));
    }
    let sources: Vec<ListSource<'_>> = texts
        .iter()
        .map(|(id, sha, text)| ListSource {
            list_id: id,
            sequence: 1,
            sha256: sha,
            text,
        })
        .collect();

    // Compile (parse + optimize + build), 5 runs.
    let mut compile_times = Vec::new();
    let mut engine = None;
    for _ in 0..5 {
        let t = Instant::now();
        let e = PrivacyEngine::compile(&sources, options);
        compile_times.push(t.elapsed());
        engine = Some(e);
    }
    let engine = engine.unwrap();
    let compile_min = *compile_times.iter().min().unwrap();
    let compile_med = median(compile_times);

    // Serialize.
    let t = Instant::now();
    let cache = engine.to_cache();
    let serialize = t.elapsed();
    let dir = std::env::temp_dir().join(format!("sydora-privacy-bench-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let cache_path = dir.join("engine.dat");
    std::fs::write(&cache_path, &cache).unwrap();

    // Cold load: read + SHA-256 + deserialize, 20 runs in this process.
    let mut loads = Vec::new();
    let mut verify_only = Vec::new();
    for _ in 0..20 {
        let t = Instant::now();
        let bytes = std::fs::read(&cache_path).unwrap();
        let e = PrivacyEngine::from_cache(&bytes).expect("loads");
        loads.push(t.elapsed());
        drop(e);
        let t = Instant::now();
        let _ = sydora_privacy::manifest::sha256(&bytes);
        verify_only.push(t.elapsed());
    }

    // Memory: fresh child processes load the cache (3 runs).
    let exe = std::env::current_exe().unwrap();
    let mut mem = Vec::new();
    let mut child_loads = Vec::new();
    for _ in 0..3 {
        let out = Command::new(&exe)
            .arg("--child-load")
            .arg(&cache_path)
            .output()
            .expect("child");
        let line = String::from_utf8_lossy(&out.stdout);
        let f: Vec<&str> = line.split_whitespace().collect();
        let before: u64 = f[0].parse().unwrap();
        let after: u64 = f[1].parse().unwrap();
        mem.push(after.saturating_sub(before));
        child_loads.push(f[2].parse::<f64>().unwrap());
    }
    mem.sort();
    child_loads.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let _ = std::fs::remove_dir_all(&dir);

    println!(
        "compile (parse+build): min {:.1} ms, median {:.1} ms (5 runs)",
        ms(compile_min),
        ms(compile_med)
    );
    println!(
        "serialize: {:.1} ms; cache size {} bytes ({:.2} MiB)",
        ms(serialize),
        cache.len(),
        cache.len() as f64 / 1048576.0
    );
    println!(
        "cold load (read + sha256 + deserialize): median {:.2} ms (20 runs, warm page cache); sha256 alone {:.2} ms",
        ms(median(loads)),
        ms(median(verify_only))
    );
    println!(
        "cold load in a fresh process: median {:.2} ms; RSS delta after load: median {} KiB ({:.1} MiB), runs {:?} KiB",
        child_loads[1],
        mem[1],
        mem[1] as f64 / 1024.0,
        mem
    );

    // Corpus.
    let corpus_text = std::fs::read_to_string(&args.corpus).expect("corpus");
    let corpus: Vec<(RequestType, &str, &str)> = corpus_text
        .lines()
        .filter(|l| !l.starts_with('#') && !l.is_empty())
        .map(|l| {
            let mut f = l.split('\t');
            let ty = f.next().unwrap().parse().expect("type");
            (ty, f.next().unwrap(), f.next().unwrap())
        })
        .collect();
    println!(
        "corpus: {} requests (synthetic; counts are NOT real-world blocking rates)",
        corpus.len()
    );

    for policy in [Policy::Balanced, Policy::Strict] {
        let profile = ProfilePolicy::new("bench", policy.clone());
        // Warm-up pass, then timed passes.
        for (ty, url, src) in &corpus {
            std::hint::black_box(engine.check(url, src, *ty, &profile));
        }
        let mut samples: Vec<u64> = Vec::with_capacity(corpus.len() * args.passes);
        let total = Instant::now();
        for _ in 0..args.passes {
            for (ty, url, src) in &corpus {
                let t = Instant::now();
                let d = engine.check(url, src, *ty, &profile);
                samples.push(t.elapsed().as_nanos() as u64);
                std::hint::black_box(d);
            }
        }
        let total = total.elapsed();
        samples.sort_unstable();
        let mut counts = std::collections::BTreeMap::new();
        let mut third_party_blocked = 0;
        for (ty, url, src) in &corpus {
            let d = engine.check(url, src, *ty, &profile);
            *counts.entry(format!("{:?}", d.reason)).or_insert(0usize) += 1;
            if d.block && d.third_party {
                third_party_blocked += 1;
            }
        }
        println!(
            "policy {}: check latency p50 {:.1} us, p95 {:.1} us, p99 {:.1} us, max {:.1} us; mean {:.2} us ({} samples, {} passes)",
            policy.name(),
            percentile(&samples, 0.50) as f64 / 1000.0,
            percentile(&samples, 0.95) as f64 / 1000.0,
            percentile(&samples, 0.99) as f64 / 1000.0,
            *samples.last().unwrap() as f64 / 1000.0,
            ms(total) * 1000.0 / samples.len() as f64,
            samples.len(),
            args.passes
        );
        println!(
            "policy {}: decisions {:?}; blocked third-party {}",
            policy.name(),
            counts,
            third_party_blocked
        );
    }

    // Cosmetic: hostname-specific resources per distinct page.
    let profile = ProfilePolicy::new("bench", Policy::Balanced);
    let mut pages: Vec<&str> = corpus
        .iter()
        .filter(|c| c.0 == RequestType::Document)
        .map(|c| c.1)
        .collect();
    pages.dedup();
    let mut cos = Vec::new();
    let mut selectors = 0usize;
    for _ in 0..5 {
        for p in &pages {
            let t = Instant::now();
            let c = engine.cosmetic(p, &profile);
            cos.push(t.elapsed().as_nanos() as u64);
            selectors += c.hide_selectors.len();
        }
    }
    cos.sort_unstable();
    println!(
        "cosmetic (hostname resources): p50 {:.1} us, p99 {:.1} us over {} page lookups; {:.1} hide selectors per page on average",
        percentile(&cos, 0.5) as f64 / 1000.0,
        percentile(&cos, 0.99) as f64 / 1000.0,
        cos.len(),
        selectors as f64 / cos.len() as f64
    );
    println!(
        "peak RSS of this process: {} KiB (current, via ps)",
        rss_kib()
    );
}
