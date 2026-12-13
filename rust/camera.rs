// One local, single-export camera stream. Start by passing a pipe as stdin,
// read the ephemeral port on stdout, and close stdin to stop the child.
use std::{
    collections::VecDeque,
    env, fs,
    io::{self, BufRead, BufReader, Read, Write},
    net::{TcpListener, TcpStream},
    path::PathBuf,
    process::{Command, Stdio},
    sync::{
        atomic::{AtomicUsize, Ordering},
        Arc, Condvar, Mutex,
    },
    thread,
    time::Duration,
};

const CAP: usize = 42;
const MAX_BYTES: usize = 256 * 1024 * 1024;
const AHEAD: usize = 3;
const CONNECTIONS: usize = 24;
const HTML: &[u8] = b"<!doctype html><html><head></head><body></body></html>";
type Frame = Arc<Vec<u8>>;

#[derive(Default)]
struct State {
    frames: VecDeque<Frame>,
    next: usize,
    high: usize,
    done: bool,
}

#[derive(Default)]
struct Shared {
    inner: Mutex<State>,
    changed: Condvar,
}

fn bmp_header(width: u32, height: u32) -> [u8; 54] {
    let mut h = [0u8; 54];
    let bytes = width * height * 3;
    h[..2].copy_from_slice(b"BM");
    for (offset, value) in [
        (2, bytes + 54),
        (10, 54),
        (14, 40),
        (18, width),
        (22, height),
        (34, bytes),
        (38, 2835),
        (42, 2835),
    ] {
        h[offset..offset + 4].copy_from_slice(&value.to_le_bytes());
    }
    h[26] = 1;
    h[28] = 24;
    h
}

impl Shared {
    // A composition may remove the camera while graphics cover the screen.
    // Its clock still advances. Only the controlling process can request a
    // large jump so an unexpected URL cannot flush the entire read window.
    fn follow(&self, mut control: impl Read, total: usize) -> io::Result<()> {
        let mut bytes = [0; 4];
        while control.read(&mut bytes[..1])? != 0 {
            control.read_exact(&mut bytes[1..])?;
            let sample = u32::from_le_bytes(bytes) as usize;
            if sample >= total {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "out-of-range camera hint",
                ));
            }
            let mut s = self.inner.lock().unwrap();
            if sample > s.high {
                s.high = sample;
                self.changed.notify_all();
            }
        }
        Ok(())
    }

    fn get(&self, sample: usize) -> Option<Frame> {
        let mut s = self.inner.lock().unwrap();
        if sample > s.next + 48 && sample > s.high {
            return None;
        }
        if sample > s.high {
            s.high = sample;
            self.changed.notify_all();
        }
        while s.next <= sample && !s.done {
            let (next, timed) = self
                .changed
                .wait_timeout(s, Duration::from_secs(12))
                .unwrap();
            s = next;
            if timed.timed_out() {
                return None;
            }
        }
        let i = sample.checked_sub(s.next - s.frames.len())?;
        s.frames.get(i).cloned()
    }

    fn pump(&self, mut input: impl Read, width: u32, height: u32, total: usize) {
        let header = bmp_header(width, height);
        let size = 54 + width as usize * height as usize * 3;
        let capacity = CAP.min(MAX_BYTES / size);
        let mut recycle = None;
        for _ in 0..total {
            {
                let mut s = self.inner.lock().unwrap();
                while s.next > s.high + AHEAD {
                    s = self.changed.wait(s).unwrap();
                }
            }
            let mut data = recycle.take().unwrap_or_else(|| vec![0; size]);
            data[..54].copy_from_slice(&header);
            if let Err(e) = input.read_exact(&mut data[54..]) {
                eprintln!("camera decode: {e}");
                break;
            }
            let mut s = self.inner.lock().unwrap();
            if s.frames.len() == capacity {
                recycle = s.frames.pop_front().and_then(|f| Arc::try_unwrap(f).ok());
            }
            s.frames.push_back(Arc::new(data));
            s.next += 1;
            self.changed.notify_all();
        }
        self.inner.lock().unwrap().done = true;
        self.changed.notify_all();
    }
}

fn reject(socket: &mut TcpStream, status: &str) -> io::Result<()> {
    write!(
        socket,
        "HTTP/1.1 {status}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    )
}

fn serve(socket: TcpStream, route: &str, total: usize, stream: &Shared) -> io::Result<()> {
    let timeout = Some(Duration::from_secs(15));
    socket.set_nodelay(true)?;
    socket.set_read_timeout(timeout)?;
    socket.set_write_timeout(timeout)?;
    let mut reader = BufReader::new(socket);
    let mut header = Vec::with_capacity(2048);
    loop {
        header.clear();
        while !header.ends_with(b"\r\n\r\n") {
            if header.len() == 8192 {
                return reject(reader.get_mut(), "431 Request Header Fields Too Large");
            }
            if (&mut reader)
                .take((8192 - header.len()) as u64)
                .read_until(b'\n', &mut header)?
                == 0
            {
                return Ok(());
            }
        }
        let socket = reader.get_mut();
        let Ok(request) = std::str::from_utf8(&header) else {
            return reject(socket, "400 Bad Request");
        };
        let mut lines = request.lines();
        let mut req = lines.next().unwrap_or_default().split_ascii_whitespace();
        if req.next() != Some("GET") {
            return reject(socket, "405 Method Not Allowed");
        }
        let Some(path) = req.next().and_then(|p| p.strip_prefix(route)) else {
            return reject(socket, "404 Not Found");
        };
        let mut close = match req.next() {
            Some("HTTP/1.1") => false,
            Some("HTTP/1.0") => true,
            _ => return reject(socket, "400 Bad Request"),
        };
        if req.next().is_some() {
            return reject(socket, "400 Bad Request");
        }
        for line in lines.take_while(|l| !l.is_empty()) {
            let Some((key, value)) = line.split_once(':') else {
                return reject(socket, "400 Bad Request");
            };
            if key.trim().eq_ignore_ascii_case("transfer-encoding")
                || (key.trim().eq_ignore_ascii_case("content-length") && value.trim() != "0")
            {
                return reject(socket, "400 Bad Request");
            }
            close |= key.eq_ignore_ascii_case("connection")
                && value.trim().eq_ignore_ascii_case("close");
        }
        let frame;
        let (mime, payload) = if path.is_empty() {
            ("text/html", HTML)
        } else {
            let Some(n) = path
                .parse::<usize>()
                .ok()
                .filter(|&n| n < total && path.bytes().all(|b| b.is_ascii_digit()))
            else {
                return reject(socket, "404 Not Found");
            };
            let Some(buffer) = stream.get(n) else {
                return reject(socket, "500 Internal Server Error");
            };
            frame = buffer;
            ("image/bmp", frame.as_slice())
        };
        let conn = if close { "close" } else { "keep-alive" };
        let headers=format!("HTTP/1.1 200 OK\r\nContent-Type: {mime}\r\nContent-Length: {}\r\nCache-Control: no-store\r\nContent-Security-Policy: default-src 'none'; img-src 'self'; style-src 'unsafe-inline'; font-src data:\r\nConnection: {conn}\r\n\r\n",payload.len());
        socket.write_all(headers.as_bytes())?;
        socket.write_all(payload)?;
        if close {
            return Ok(());
        }
    }
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<_> = env::args_os().collect();
    if args.len() != 8 {
        return Err(
            "usage: fm-camera FFMPEG SOURCE WIDTH HEIGHT COUNT SEEK_SECONDS DECODER".into(),
        );
    }
    let ffmpeg = fs::canonicalize(PathBuf::from(&args[1]))?;
    let file = fs::canonicalize(PathBuf::from(&args[2]))?;
    let width: u32 = args[3].to_string_lossy().parse()?;
    let height: u32 = args[4].to_string_lossy().parse()?;
    let total: usize = args[5].to_string_lossy().parse()?;
    let start: f64 = args[6].to_string_lossy().parse()?;
    let accelerated = match args[7].to_str() {
        Some("software") => false,
        Some("videotoolbox") => true,
        _ => return Err("invalid decoder".into()),
    };
    let mut token = [0u8; 36];
    let stdin = io::stdin();
    let mut control = stdin.lock();
    control.read_exact(&mut token)?;
    let token = std::str::from_utf8(&token)?;
    if width == 0
        || height == 0
        || !width.is_multiple_of(4)
        || u64::from(width) * u64::from(height) > 4096 * 2160
        || !(1..=100_000_000).contains(&total)
        || !start.is_finite()
        || start < 0.0
        || !token.bytes().all(|b| b.is_ascii_hexdigit())
        || !file.is_file()
    {
        return Err("require a local file, positive dimensions with unpadded BGR rows, positive sample count and 36 hex digits".into());
    }
    let route: Arc<str> = format!("/{token}/").into();
    let listener = TcpListener::bind(("127.0.0.1", 0))?;
    let port = listener.local_addr()?.port();
    let mut cmd = Command::new(&ffmpeg);
    if accelerated {
        cmd.args(["-hwaccel", "videotoolbox"]);
    }
    let mut child = cmd
        .env("DYLD_LIBRARY_PATH", ffmpeg.parent().unwrap())
        .args([
            "-v",
            "error",
            "-nostdin",
            "-xerror",
            "-protocol_whitelist",
            "file",
            "-threads",
            "3",
            "-filter_threads",
            "1",
            "-ss",
            &format!("{start:.9}"),
            "-noautorotate",
            "-i",
        ])
        .arg(file)
        .args([
            "-map",
            "0:v:0",
            "-fps_mode",
            "passthrough",
            "-vf",
            // VideoToolbox emits NV12. Convert planes before applying the
            // matrix so that FFmpeg selects the same RGB conversion routine.
            if accelerated {
                "format=yuv420p,scale=in_color_matrix=bt709,vflip"
            } else {
                "scale=in_color_matrix=bt709,vflip"
            },
            "-pix_fmt",
            "bgr24",
            "-threads",
            "1",
            "-c:v",
            "rawvideo",
            "-frames:v",
            &total.to_string(),
            "-f",
            "image2pipe",
            "pipe:1",
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .spawn()?;
    let input = child.stdout.take().unwrap();
    let state = Arc::new(Shared::default());
    let writer = state.clone();
    let monitor = state.clone();
    thread::spawn(move || writer.pump(input, width, height, total));
    thread::spawn(move || {
        let active = Arc::new(AtomicUsize::new(0));
        for socket in listener.incoming().flatten() {
            if active.load(Ordering::Relaxed) >= CONNECTIONS {
                continue;
            }
            let (state, route, active) = (state.clone(), route.clone(), active.clone());
            active.fetch_add(1, Ordering::Relaxed);
            thread::spawn(move || {
                let _ = serve(socket, &route, total, &state);
                active.fetch_sub(1, Ordering::Relaxed);
            });
        }
    });
    let result =
        writeln!(io::stdout().lock(), "{port}").and_then(|_| monitor.follow(&mut control, total));
    // A completed read must finish cleanly. On early cancellation the
    // writer can still be waiting for a sample request that will never come.
    let complete = monitor.inner.lock().unwrap().next == total;
    if !complete {
        let _ = child.kill();
    }
    let status = child.wait()?;
    result?;
    if complete && !status.success() {
        return Err(format!("camera decoder failed: {status}").into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn wait_for(stream: &Shared, next: usize) {
        let state = stream.inner.lock().unwrap();
        let (state, _) = stream
            .changed
            .wait_timeout_while(state, Duration::from_secs(2), |s| s.next < next)
            .unwrap();
        assert_eq!(state.next, next);
        assert!(state.frames.len() <= CAP);
        assert!(state.next <= state.high + AHEAD + 1);
    }

    #[test]
    fn cache_holds_late_readers_and_stops_at_lookahead() {
        let stream = Arc::new(Shared::default());
        let copy = stream.clone();
        // Tiny 12-byte markers allow a long rollover test with no media.
        let worker = thread::spawn(move || {
            let markers = (0..128u8).flat_map(|n| [n; 12]).collect::<Vec<_>>();
            copy.pump(&markers[..], 4, 1, 128);
        });
        wait_for(&stream, AHEAD + 1);
        assert!(stream.get(1000).is_none());
        let in_flight = stream.get(0).unwrap();
        for high in (15..=127).step_by(16) {
            let last = stream.get(high).unwrap();
            assert_eq!(&last[54..], &[high as u8; 12]);
            wait_for(&stream, (high + AHEAD + 1).min(128));
            for back in 0..=15 {
                let n = high - back;
                let frame = stream.get(n).unwrap();
                assert_eq!(&frame[54..], &[n as u8; 12]);
            }
        }
        worker.join().unwrap();
        assert!(stream.get(0).is_none());
        assert_eq!(&in_flight[54..], &[0; 12]);
        let s = stream.inner.lock().unwrap();
        assert!(s.done);
        assert_eq!(s.frames.len(), CAP);
        assert_eq!(s.next, 128);
    }

    #[test]
    fn only_the_controller_can_advance_past_a_hidden_camera_section() {
        let stream = Arc::new(Shared::default());
        let copy = stream.clone();
        let worker = thread::spawn(move || copy.pump(&[17; 1200][..], 4, 1, 100));
        wait_for(&stream, AHEAD + 1);
        assert!(stream.get(99).is_none());
        stream.follow(&99u32.to_le_bytes()[..], 100).unwrap();
        assert_eq!(&stream.get(99).unwrap()[54..], &[17; 12]);
        assert!(stream.follow(&100u32.to_le_bytes()[..], 100).is_err());
        assert!(stream.follow(&[0, 1][..], 100).is_err());
        worker.join().unwrap();
    }

    #[test]
    fn short_read_never_returns_partial_data() {
        let stream = Shared::default();
        stream.pump(&[13; 23][..], 4, 1, 2);
        assert_eq!(&stream.get(0).unwrap()[54..], &[13; 12]);
        assert!(stream.get(1).is_none());
    }

    fn response(request: &[u8]) -> String {
        let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let mut client = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
        let (socket, _) = listener.accept().unwrap();
        let worker =
            thread::spawn(move || serve(socket, "/route/", 1, &Shared::default()).unwrap());
        client.write_all(request).unwrap();
        client.shutdown(std::net::Shutdown::Write).unwrap();
        let mut buf = String::new();
        client.read_to_string(&mut buf).unwrap();
        worker.join().unwrap();
        buf
    }

    #[test]
    fn rejects_oversized_headers_and_request_bodies() {
        assert!(response(&[b'a'; 8192]).starts_with("HTTP/1.1 431"));
        assert!(
            response(b"GET /route/ HTTP/1.1\r\nContent-Length: 42\r\n\r\n")
                .starts_with("HTTP/1.1 400")
        );
        assert!(
            response(b"GET /route/ HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n")
                .starts_with("HTTP/1.1 400")
        );
        assert!(response(b"GET /route/ HTTP/1.1\r\nX: \xff\r\n\r\n").starts_with("HTTP/1.1 400"));
    }

    #[test]
    fn handles_more_than_one_get_per_connection() {
        let res = response(
            b"GET /route/ HTTP/1.1\r\n\r\nGET /route/ HTTP/1.1\r\nConnection: close\r\n\r\n",
        );
        assert_eq!(res.matches("HTTP/1.1 200 OK").count(), 2);
        assert_eq!(res.matches(std::str::from_utf8(HTML).unwrap()).count(), 2);
    }
}
