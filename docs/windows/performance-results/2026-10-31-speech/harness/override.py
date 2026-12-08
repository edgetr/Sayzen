from pathlib import Path
p=Path('D:/dev/Sayzen/windows/src/win/speech.rs')
s=p.read_text();s=s.replace('std::thread::available_parallelism().map_or(4, |n| n.get()).min(8) as i32','inference_threads() as i32').replace('std::thread::available_parallelism().map_or(4, |count| count.get()).min(8)','inference_threads()')
pos=s.index('impl Transcriber {')
s=s[:pos]+'''// Measurement override is absent from packaged builds.
fn inference_threads() -> usize {
    #[cfg(feature = "test-hooks")]
    if let Some(n) = std::env::var("SAYZEN_TEST_THREADS").ok().and_then(|s| s.parse::<usize>().ok()).filter(|n| (1..=8).contains(n)) { return n; }
    std::thread::available_parallelism().map_or(4, |n| n.get()).min(8)
}

'''+s[pos:];p.write_text(s)
