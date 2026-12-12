//! Local camera edits. Schedule only the video windows needed by a cut list.
//! Retain the original audio clock and let FFmpeg align the two streams at joins.
use serde_json::{json, Value};
use std::{
    env, fs,
    path::{Path, PathBuf},
    process::Command,
    time::Instant,
};
type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

#[derive(Debug)]
struct Clip {
    src: usize,
    start: u64,
    end: u64,
    window: usize,
}
#[derive(Debug)]
struct Window {
    src: usize,
    start: u64,
    end: u64,
}
fn seconds(t: u64) -> String {
    format!("{}.{:03}", t / 1000, t % 1000)
}

// Seek once per nearby group. Integer seconds preserve the input frame grid.
// For very long edits cap simultaneous decoders by merging the smallest gaps.
fn group(clips: &mut [Clip], sources: usize) -> Vec<Window> {
    let mut windows: Vec<Window> = Vec::new();
    for src in 0..sources {
        let mut spans: Vec<_> = clips
            .iter()
            .filter(|c| c.src == src)
            .map(|c| (c.start, c.end))
            .collect();
        spans.sort_unstable();
        for (a, b) in spans {
            if let Some(prev) = windows.last_mut() {
                if prev.src == src && a <= prev.end + 2000 {
                    prev.end = prev.end.max(b);
                    continue;
                }
            }
            windows.push(Window {
                src,
                start: a / 1000 * 1000,
                end: b,
            });
        }
    }
    while windows.len() > 16 {
        let i = windows
            .windows(2)
            .enumerate()
            .filter(|(_, w)| w[0].src == w[1].src)
            .min_by_key(|(_, w)| w[1].start - w[0].end)
            .unwrap()
            .0;
        windows[i].end = windows.remove(i + 1).end;
    }
    for clip in clips {
        clip.window = windows
            .iter()
            .position(|w| w.src == clip.src && w.start <= clip.start && w.end >= clip.end)
            .unwrap();
    }
    windows
}

fn probe(p: &Path) -> Result<Value> {
    let result = Command::new("ffprobe")
        .args(["-v", "error", "-show_streams", "-of", "json"])
        .arg(p)
        .output()?;
    if !result.status.success() {
        return Err(format!("Cannot inspect {}", p.display()).into());
    }
    Ok(serde_json::from_slice(&result.stdout)?)
}
fn number(v: &Value) -> Result<f64> {
    Ok(v.as_str().ok_or("Missing stream metadata")?.parse()?)
}
struct Source {
    path: PathBuf,
    duration: f64,
    format: Value,
}
fn source(path: PathBuf, fps: u64) -> Result<Source> {
    let meta = probe(&path)?;
    let streams = meta["streams"].as_array().ok_or("Missing streams")?;
    let find = |kind: &str| streams.iter().find(|s| s["codec_type"] == kind);
    let v = find("video").ok_or("Missing camera video")?;
    let a = find("audio").ok_or("Missing camera audio")?;
    let rate = format!("{fps}/1");
    if v["avg_frame_rate"] != rate
        || v["r_frame_rate"] != rate
        || v["pix_fmt"] != "yuv420p"
        || v["color_space"] != "bt709"
        || v["color_range"] != "tv"
        || v["color_transfer"] != "bt709"
        || v["color_primaries"] != "bt709"
        || v["side_data_list"].as_array().is_some_and(|list| {
            list.iter()
                .any(|s| s["rotation"].as_i64().unwrap_or(0) != 0)
        })
        || number(&v["start_time"])? != 0.
        || number(&a["start_time"])? != 0.
    {
        return Err("Expected unrotated, zero-based, constant-rate limited-range BT.709 yuv420p footage and audio".into());
    }
    let format = json!([
        v["width"],
        v["height"],
        v["sample_aspect_ratio"],
        a["sample_rate"],
        a["channel_layout"]
    ]);
    Ok(Source {
        path,
        format,
        duration: number(&v["duration"])?.min(number(&a["duration"])?) * 1000.,
    })
}

fn graph(clips: &[Clip], windows: &[Window], inputs: usize, fade: u64) -> String {
    let mut graph = String::new();
    let mut pairs = String::new();
    for (k, c) in clips.iter().enumerate() {
        let base = windows[c.window].start;
        graph.push_str(&format!(
            "[{}:v:0]trim=start={}:end={},setpts=PTS-STARTPTS[v{k}];",
            inputs + c.window,
            seconds(c.start - base),
            seconds(c.end - base)
        ));
        graph.push_str(&format!(
            "[{}:a:0]atrim=start={}:end={},asetpts=PTS-STARTPTS",
            c.src,
            seconds(c.start),
            seconds(c.end)
        ));
        if fade > 0 {
            graph.push_str(&format!(
                ",afade=t=in:d={},afade=t=out:st={}:d={}",
                seconds(fade),
                seconds(c.end - c.start - fade),
                seconds(fade)
            ));
        }
        graph.push_str(&format!("[a{k}];"));
        pairs.push_str(&format!("[v{k}][a{k}]"));
    }
    format!("{graph}{pairs}concat=n={}:v=1:a=1[v][a]", clips.len())
}

// A single, frame-aligned, closed-start range without reordered frames can
// retain its video packets. Audio still gets sample-accurate trims and fades.
fn copyable(src: &Source, c: &Clip, fps: u64) -> Result<bool> {
    if !(c.start * fps).is_multiple_of(1000) || !(c.end * fps).is_multiple_of(1000) {
        return Ok(false);
    }
    let meta = probe(&src.path)?;
    let Some(v) = meta["streams"]
        .as_array()
        .unwrap()
        .iter()
        .find(|v| v["codec_type"] == "video")
    else {
        return Ok(false);
    };
    if v["codec_name"] != "h264" || v["has_b_frames"] != 0 {
        return Ok(false);
    }
    let packets = Command::new("ffprobe")
        .args([
            "-v",
            "error",
            "-select_streams",
            "v:0",
            "-show_packets",
            "-show_entries",
            "packet=pts_time,flags",
            "-of",
            "csv=p=0",
        ])
        .arg(&src.path)
        .output()?;
    if !packets.status.success() {
        return Ok(false);
    }
    Ok(String::from_utf8(packets.stdout)?.lines().any(|line| {
        line.split_once(',').is_some_and(|(pts, flags)| {
            flags.starts_with('K')
                && pts
                    .parse::<f64>()
                    .is_ok_and(|t| (t * 1000. - c.start as f64).abs() < 0.001)
        })
    }))
}
struct Temp(PathBuf);
impl Drop for Temp {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn run() -> Result<()> {
    let start = Instant::now();
    let args: Vec<_> = env::args().collect();
    if !(3..=4).contains(&args.len()) {
        return Err(
            "Usage: fastcut edit.json new.mp4 [balanced|fast|preview|hardware|original|smart]"
                .into(),
        );
    }
    let mode = args.get(3).map(String::as_str).unwrap_or("balanced");
    let (preset, crf, threads) = match mode {
        "balanced" | "smart" => ("medium", "16", "10"),
        "original" => ("medium", "16", "4"),
        "fast" => ("fast", "16", "12"),
        "preview" => ("veryfast", "7", "10"),
        "hardware" => ("", "", ""),
        _ => return Err("Unknown profile".into()),
    };
    let file = Path::new(&args[1]);
    let out = Path::new(&args[2]);
    if out.extension().is_none_or(|s| s != "mp4") || out.exists() {
        return Err("Choose an unused .mp4 output".into());
    }
    let plan: Value = serde_json::from_slice(&fs::read(file)?)?;
    if plan.as_object().is_none_or(|obj| {
        obj.keys()
            .any(|k| !matches!(k.as_str(), "fps" | "fade_ms" | "clips"))
    }) {
        return Err("Unsupported timeline field".into());
    }
    let fps = plan["fps"]
        .as_u64()
        .filter(|v| (1..=120).contains(v))
        .ok_or("Expected integer fps in 1..120")?;
    let fade = plan
        .get("fade_ms")
        .unwrap_or(&json!(10))
        .as_u64()
        .filter(|&f| f <= 1000)
        .ok_or("Invalid fade_ms")?;
    let list = plan["clips"]
        .as_array()
        .filter(|l| (1..=256).contains(&l.len()))
        .ok_or("Expected 1 to 256 clips")?;
    let mut sources: Vec<Source> = Vec::new();
    let mut clips = Vec::new();
    for item in list {
        if item.as_object().is_none_or(|o| {
            o.keys()
                .any(|k| !matches!(k.as_str(), "source" | "start_ms" | "end_ms"))
        }) {
            return Err("Unsupported clip field".into());
        }
        let path = file
            .parent()
            .unwrap()
            .join(item["source"].as_str().ok_or("Missing source")?)
            .canonicalize()?;
        if !path.is_file() {
            return Err("Expected local file".into());
        }
        let src = if let Some(i) = sources.iter().position(|s| s.path == path) {
            i
        } else {
            if sources.len() == 16 {
                return Err("At most 16 source recordings".into());
            }
            let s = source(path, fps)?;
            if sources.first().is_some_and(|a| a.format != s.format) {
                return Err("Incompatible video dimensions or audio format".into());
            }
            sources.push(s);
            sources.len() - 1
        };
        let start = item["start_ms"].as_u64().ok_or("Invalid start_ms")?;
        let end = item["end_ms"].as_u64().ok_or("Invalid end_ms")?;
        if end as f64 > sources[src].duration + 0.5
            || end <= start
            || end - start < (fade * 2).max(1000_u64.div_ceil(fps))
        {
            return Err(format!("Invalid time range for clip {}", clips.len() + 1).into());
        }
        clips.push(Clip {
            src,
            start,
            end,
            window: 0,
        });
    }
    let windows = group(&mut clips, sources.len());
    let copy = mode == "smart" && clips.len() == 1 && copyable(&sources[0], &clips[0], fps)?;
    let parent = out.parent().unwrap();
    if !parent.as_os_str().is_empty() {
        fs::create_dir_all(parent)?
    }
    let dir = parent.join(format!(".fastcut-{}", std::process::id()));
    fs::create_dir(&dir)?;
    let tmp = Temp(dir);
    let movie = tmp.0.join("render.mp4");
    let mut cmd = Command::new("ffmpeg");
    cmd.args([
        "-v",
        "error",
        "-nostdin",
        "-n",
        "-xerror",
        "-filter_complex_threads",
        "2",
    ]);
    for s in &sources {
        cmd.args(["-vn", "-i"]).arg(&s.path);
    }
    if copy {
        let c = &clips[0];
        let mut audio = format!(
            "atrim=start={}:end={},asetpts=PTS-STARTPTS",
            seconds(c.start),
            seconds(c.end)
        );
        if fade > 0 {
            audio.push_str(&format!(
                ",afade=t=in:d={},afade=t=out:st={}:d={}",
                seconds(fade),
                seconds(c.end - c.start - fade),
                seconds(fade)
            ))
        }
        cmd.args([
            "-an",
            "-ss",
            &seconds(c.start),
            "-t",
            &seconds(c.end - c.start),
            "-i",
        ])
        .arg(&sources[0].path)
        .args([
            "-map", "1:v:0", "-map", "0:a:0", "-af", &audio, "-c:v", "copy",
        ]);
    } else {
        for w in &windows {
            cmd.args([
                "-an",
                "-ss",
                &seconds(w.start),
                "-t",
                &seconds(w.end - w.start + 100),
                "-threads",
                "2",
            ]);
            if mode == "hardware" {
                cmd.args([
                    "-hwaccel",
                    "videotoolbox",
                    "-hwaccel_output_format",
                    "videotoolbox_vld",
                ]);
            }
            cmd.arg("-i").arg(&sources[w.src].path);
        }
        let filter = tmp.0.join("filter.txt");
        fs::write(&filter, graph(&clips, &windows, sources.len(), fade))?;
        cmd.arg("-/filter_complex")
            .arg(&filter)
            .args(["-map", "[v]", "-map", "[a]"]);
        if mode == "hardware" {
            cmd.args(["-c:v", "h264_videotoolbox", "-b:v", "30M", "-realtime", "1"]);
        } else {
            cmd.args([
                "-c:v", "libx264", "-preset", preset, "-crf", crf, "-threads", threads, "-pix_fmt",
                "yuv420p",
            ]);
        }
        cmd.args([
            "-colorspace",
            "bt709",
            "-color_primaries",
            "bt709",
            "-color_trc",
            "bt709",
            "-r",
            &fps.to_string(),
        ]);
    }
    if !cmd
        .args(["-c:a", "aac", "-b:a", "192k", "-movflags", "+faststart"])
        .arg(&movie)
        .status()?
        .success()
    {
        return Err("FFmpeg failed".into());
    }
    let data = probe(&movie)?;
    let streams = data["streams"].as_array().ok_or("Missing streams")?;
    if streams.len() != 2
        || streams[0]["codec_type"] != "video"
        || streams[1]["codec_type"] != "audio"
    {
        return Err("Incomplete movie".into());
    }
    let frames = number(&streams[0]["nb_frames"])? as u64;
    let duration: u64 = clips.iter().map(|c| c.end - c.start).sum();
    if (copy && frames != duration * fps / 1000)
        || frames.abs_diff(duration * fps / 1000) > clips.len() as u64 + 1
    {
        return Err("Unexpected output frame count".into());
    }
    fs::hard_link(&movie, out)?;
    println!(
        "{}",
        json!({"seconds":start.elapsed().as_secs_f64(),"profile":mode,"copied_video":copy,"frames":frames,"clips":clips.len(),"sources":sources.len(),"windows":windows.len(),"bytes":movie.metadata()?.len()})
    );
    Ok(())
}
fn main() {
    if let Err(e) = run() {
        eprintln!("fastcut: {e}");
        std::process::exit(1)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn decoder_limit_keeps_reversed_and_repeated_cuts_in_order() {
        let mut clips: Vec<_> = (0..100)
            .rev()
            .map(|i| Clip {
                src: i % 3,
                start: i as u64 * 6000 + 240,
                end: i as u64 * 6000 + 860,
                window: usize::MAX,
            })
            .collect();
        let windows = group(&mut clips, 3);
        assert_eq!(windows.len(), 16);
        for (i, c) in clips.iter().enumerate() {
            assert_eq!(c.start, (99 - i) as u64 * 6000 + 240);
            let w = &windows[c.window];
            assert_eq!(c.src, w.src);
            assert!(w.start <= c.start && w.end >= c.end);
        }
    }
    #[test]
    fn two_takes_share_decode_and_leave_audio_on_source_clock() {
        let mut clips = vec![
            Clip {
                src: 0,
                start: 4510,
                end: 5000,
                window: 0,
            },
            Clip {
                src: 0,
                start: 4120,
                end: 4850,
                window: 0,
            },
        ];
        let windows = group(&mut clips, 1);
        assert_eq!(windows.len(), 1);
        let g = graph(&clips, &windows, 1, 10);
        assert!(g.contains("trim=start=0.510:end=1.000"));
        assert!(g.contains("atrim=start=4.510:end=5.000"));
        assert!(g.contains("afade=t=out:st=0.480:d=0.010"));
        assert!(g.ends_with("[v0][a0][v1][a1]concat=n=2:v=1:a=1[v][a]"));
    }
}
