//! Lightweight audio probe for analysis jobs: container facts
//! without decoding a single packet. Probe the header, read the
//! first audio track's codec params, estimate bitrate from file
//! size over declared duration. Errors are data, never throws.

use std::path::Path;

use symphonia::core::codecs::CODEC_TYPE_NULL;
use symphonia::core::formats::FormatOptions;
use symphonia::core::io::MediaSourceStream;
use symphonia::core::meta::MetadataOptions;
use symphonia::core::probe::Hint;

/// Probe `path`: `{ok:true, duration_secs, sample_rate,
/// channels, container, codec, file_bytes, bitrate_kbps}` or
/// `{ok:false, error}` as a JSON string. Never panics across.
pub fn probe_file(path: &str) -> String {
    match probe_inner(path) {
        Ok(v) => v,
        Err(e) => serde_json::json!({"ok": false, "error": e}).to_string(),
    }
}

fn probe_inner(path: &str) -> Result<String, String> {
    if path.is_empty() || path.len() > 1024 {
        return Err("bad path".to_owned());
    }
    let p = Path::new(path);
    let file_bytes = std::fs::metadata(p)
        .map(|m| m.len())
        .map_err(|_| "unreadable".to_owned())?;
    if file_bytes == 0 {
        return Err("empty".to_owned());
    }
    let file = std::fs::File::open(p).map_err(|_| "unreadable".to_owned())?;
    let mss = MediaSourceStream::new(Box::new(file), Default::default());
    let mut hint = Hint::new();
    let ext = p
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    if !ext.is_empty() {
        hint.with_extension(&ext);
    }
    let probed = symphonia::default::get_probe()
        .format(
            &hint,
            mss,
            &FormatOptions::default(),
            &MetadataOptions::default(),
        )
        .map_err(|_| "unprobed".to_owned())?;
    let format = probed.format;
    let track = format
        .tracks()
        .iter()
        .find(|t| t.codec_params.codec != CODEC_TYPE_NULL)
        .ok_or_else(|| "no audio track".to_owned())?;
    let params = &track.codec_params;
    let sample_rate = params.sample_rate.unwrap_or(0);
    let channels = params.channels.map(|c| c.count()).unwrap_or(0);
    let duration_secs = params
        .n_frames
        .map(|n| {
            if sample_rate > 0 {
                n / u64::from(sample_rate)
            } else {
                0
            }
        })
        .unwrap_or(0);
    let codec = format!("{:?}", params.codec).to_ascii_lowercase();
    let bitrate_kbps = if duration_secs > 0 {
        (file_bytes * 8 / 1000).checked_div(duration_secs).unwrap_or(0)
    } else {
        0
    };
    Ok(serde_json::json!({
        "ok": true,
        "duration_secs": duration_secs,
        "sample_rate": sample_rate,
        "channels": channels,
        "container": ext,
        "codec": codec,
        "file_bytes": file_bytes,
        "bitrate_kbps": bitrate_kbps,
    })
    .to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sine_wav(path: &std::path::Path, secs: u64, rate: u32) {
        let n = (rate as u64 * secs) as usize;
        let mut data = Vec::with_capacity(44 + n * 2);
        data.extend_from_slice(b"RIFF");
        data.extend_from_slice(&((36 + n * 2) as u32).to_le_bytes());
        data.extend_from_slice(b"WAVEfmt ");
        data.extend_from_slice(&16u32.to_le_bytes());
        data.extend_from_slice(&1u16.to_le_bytes());
        data.extend_from_slice(&1u16.to_le_bytes());
        data.extend_from_slice(&rate.to_le_bytes());
        data.extend_from_slice(&(rate * 2).to_le_bytes());
        data.extend_from_slice(&2u16.to_le_bytes());
        data.extend_from_slice(&16u16.to_le_bytes());
        data.extend_from_slice(b"data");
        data.extend_from_slice(&((n * 2) as u32).to_le_bytes());
        for i in 0..n {
            let t = i as f32 / rate as f32;
            let s = (2.0 * std::f32::consts::PI * 440.0 * t).sin();
            data.extend_from_slice(&((s * 12000.0) as i16).to_le_bytes());
        }
        std::fs::write(path, data).unwrap();
    }

    #[test]
    fn probe_reads_wav_header() {
        let dir = std::env::temp_dir().join(format!(
            "needle-probe-test-{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let f = dir.join("a.wav");
        sine_wav(&f, 4, 44100);
        let out = probe_file(f.to_str().unwrap());
        let v: serde_json::Value = serde_json::from_str(&out).unwrap();
        assert_eq!(v["ok"], true, "envelope: {out}");
        assert_eq!(v["sample_rate"], 44100);
        assert_eq!(v["channels"], 1);
        assert_eq!(v["container"], "wav");
    }

    #[test]
    fn probe_rejects_garbage() {
        let dir = std::env::temp_dir().join(format!(
            "needle-probe-test2-{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let f = dir.join("x.bin");
        std::fs::write(&f, b"not audio at all..........").unwrap();
        let out = probe_file(f.to_str().unwrap());
        let v: serde_json::Value = serde_json::from_str(&out).unwrap();
        assert_eq!(v["ok"], false);
    }
}
