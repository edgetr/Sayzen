from pathlib import Path
p=Path('D:/dev/Sayzen/windows/src/win/speech.rs');s=p.read_text();pos=s.index('// Measurement override')
s=s[:pos]+'''/// Opt-in acceptance trace: timings/counts only, never audio, prompts or transcripts.
#[cfg(feature = "test-hooks")]
pub(super) fn test_trace(event: &str, value: u64) {
    use std::io::Write;
    if let Some(path) = std::env::var_os("SAYZEN_TEST_SPEECH_TRACE") {
        if let Ok(mut file) = std::fs::OpenOptions::new().create(true).append(true).open(path) {
            let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_millis();
            let _ = writeln!(file, "{now},{event},{value}");
        }
    }
}

'''+s[pos:];s=s.replace('        state.full(parameters, samples).map_err(failed)?;','''        #[cfg(feature = "test-hooks")]
        let began = { test_trace("inference-start", threads as u64); std::time::Instant::now() };
        let result = state.full(parameters, samples);
        #[cfg(feature = "test-hooks")]
        test_trace(if result.is_ok() { "inference-end" } else { "inference-failed" }, began.elapsed().as_millis() as u64);
        result.map_err(failed)?;''');p.write_text(s)
p=Path('D:/dev/Sayzen/windows/src/win/platform.rs');s=p.read_text().replace('        Ok(Self { samples, started: std::time::Instant::now() })','''        #[cfg(all(feature = "test-hooks", feature = "speech"))]
        super::speech::test_trace("wav-open", samples.len() as u64);
        Ok(Self { samples, started: std::time::Instant::now() })''');# type inferred after len needs annotation
s=s.replace('        let samples = body.chunks_exact(2)', '        let samples: Vec<f32> = body.chunks_exact(2)');p.write_text(s)
