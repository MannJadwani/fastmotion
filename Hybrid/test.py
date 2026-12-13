"""Small macOS native compositor regression. Build with bash Hybrid/build.sh."""
from pathlib import Path
import json
import os
import struct
import subprocess
import tempfile
import zlib

BIN = Path(__file__).resolve().parents[1] / '.build' / 'hybrid'
W, H = 328, 192


def chunk(tag, data):
    return struct.pack('>I', len(data)) + tag + data + struct.pack('>I', zlib.crc32(tag + data))


def layer(color):
    header = struct.pack('>IIBBBBB', W, H, 8, 6, 0, 0, 0)
    row = b'\0' + bytes(color) * W
    return (b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', header)
            + chunk(b'IDAT', zlib.compress(row * H)) + chunk(b'IEND', b''))


def cropped_graphic(up):
    # Odd widths exercise the SIMD tail. Split the stream across IDAT chunks.
    width, height = 107, 121
    header = struct.pack('>IIBBBBB', width, height, 8, 6, 0, 0, 0)
    previous = bytes(width * 4)
    scanlines = bytearray()
    for y in range(height):
        row = bytes((i * 31 + y * 13) % 256 for i in range(width * 4))
        if up:
            scanlines.append(2)
            scanlines.extend((a - b) % 256 for a, b in zip(row, previous))
        else:
            scanlines.append(0)
            scanlines.extend(row)
        previous = row
    compressed = zlib.compress(scanlines)
    return (b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', header)
            + chunk(b'oFFs', struct.pack('>IIB', 21, 11, 0))
            + chunk(b'IDAT', compressed[:37]) + chunk(b'IDAT', compressed[37:])
            + chunk(b'IEND', b''))


def packet(png=b'', rect=(0, 0, W, H), effects=(0, 1, 1)):
    return struct.pack('<I7f', len(png), *rect, *effects) + png


def check():
    os.environ['FM_PNG_UP'] = '1'
    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp) / 'camera.mp4'
        subprocess.run(['ffmpeg', '-v', 'error', '-nostdin', '-f', 'lavfi', '-i',
                        f'color=blue:size={W}x{H}:r=25:d=1', '-c:v', 'libx264',
                        '-bsf:v', 'h264_metadata=colour_primaries=1:transfer_characteristics=1:'
                        'matrix_coefficients=1:video_full_range_flag=0', src], check=True)
        clear = layer((255, 0, 0, 0))
        red = layer((255, 0, 0, 128))
        green = layer((0, 255, 0, 255))
        frames = [packet(clear), packet(red), packet(), packet(green), packet(clear, (0, 0, 0, 0)),
                  packet(rect=(W // 2, 0, W, H)), packet(effects=(1, 1, 1)),
                  packet(effects=(0, 0.5, 1)), packet()]
        args = [BIN, src, str(W), str(H), '25', '5']
        fast = cropped_graphic(True)
        reference = cropped_graphic(False)
        # Descriptor 3 carries FFmpeg's acknowledgments. A valid-looking ID
        # on an unsubmitted slot must never unlock a shared texture.
        ack = Path(tmp) / 'ack.txt'
        for data, error in ((b'1\t7\t8\n', b'incorrect encoder acknowledgment'),
                            (b'', b'encoder stopped early')):
            ack.write_bytes(data)
            invalid = subprocess.run(
                ['bash', '-c', 'exec 3<"$1"; shift; exec "$@"', 'ack', ack, *args, '1'],
                input=packet(clear), capture_output=True, timeout=8,
                env={**os.environ, 'FM_POOL': tmp, 'FM_SLOTS': '8'})
            assert invalid.returncode and error in invalid.stderr, invalid.stderr

        def render_one(image):
            return subprocess.check_output([*args, '1'], input=packet(image))
        assert render_one(fast) == render_one(reference)
        mjpeg = subprocess.check_output([*args, str(len(frames))], input=b''.join(frames))
        rgb = subprocess.check_output(['ffmpeg', '-v', 'error', '-nostdin', '-f', 'mjpeg',
                                       '-i', 'pipe:0', '-pix_fmt', 'rgb24', '-f', 'rawvideo', '-'], input=mjpeg)
        assert len(rgb) == len(frames) * W * H * 3

        def pixel(i, x=W // 4):
            pos = ((i * H + H // 2) * W + x) * 3
            return tuple(rgb[pos:pos + 3])

        r, g, b = pixel(0)
        assert b > 220 and max(r, g) < 45
        r, g, b = pixel(1)
        assert 110 <= r <= 145 and 110 <= b <= 145 and g < 30
        assert pixel(1) == pixel(2) and pixel(3)[1] >= 248
        assert max(pixel(4)) <= 2 and max(pixel(5)) <= 2
        assert pixel(5, 3 * W // 4) == pixel(0)
        assert max(pixel(6)) - min(pixel(6)) <= 3
        assert abs(pixel(7)[2] * 2 - pixel(0)[2]) < 5 and pixel(8) == pixel(0)
        # A full-size image shifted even one pixel would overrun the texture.
        shifted = clear[:33] + chunk(b'oFFs', struct.pack('>IIB', 1, 0, 0)) + clear[33:]
        damaged = bytearray(fast)
        damaged[damaged.index(b'IDAT') + 8] ^= 1
        for bad in [packet(damaged), packet(shifted), packet(), packet(clear)[:-7], packet(b'not a PNG'), packet(clear, (0, 0, -1, 1))]:
            result = subprocess.run([*args, '1'], input=bad, capture_output=True)
            assert result.returncode == 1 and result.stderr.startswith(b'hybrid:') and not result.stdout
        # A white/black change on every source frame makes one-frame errors
        # visible. Include a fractional time, backward seek and an end overrun.
        insert = Path(tmp) / 'second.mp4'
        subprocess.run(['ffmpeg', '-v', 'error', '-f', 'rawvideo', '-pixel_format', 'rgb24',
                        '-video_size', '320x180', '-r', '25', '-i', 'pipe:0', '-c:v', 'libx264',
                        '-pix_fmt', 'yuv420p', '-bsf:v', 'h264_metadata=colour_primaries=1:'
                        'transfer_characteristics=1:matrix_coefficients=5:video_full_range_flag=0', insert],
                       input=b''.join(bytes([v]) * (320 * 180 * 3) for v in (255, 0, 255, 0)), check=True)
        records = []
        for i, f in enumerate([0.8, 1, 2, 4, 0, None]):
            header = struct.pack('<I7f', 1 if f is not None else 0, (f or 0) / 25,
                                 W // 2, 0, W // 2, H, 0.62, 1)
            raw = packet(clear if i == 0 else b'')
            records.append(raw[:32] + header + raw[32:])
        encoded = subprocess.check_output([*args, str(len(records)), insert], input=b''.join(records))
        rgb = subprocess.check_output(['ffmpeg', '-v', 'error', '-nostdin', '-f', 'mjpeg',
                                       '-i', 'pipe:0', '-pix_fmt', 'rgb24', '-f', 'rawvideo', '-'], input=encoded)
        for i, white in enumerate([True, False, True, False, True]):
            assert min(pixel(i, 3 * W // 4)) > 245 if white else max(pixel(i, 3 * W // 4)) < 10
            assert pixel(i)[2] >= 220
        assert pixel(5, 3 * W // 4)[2] >= 220
        out = Path(tmp).resolve() / 'hardware.mp4'
        env = dict(os.environ, FM_HW_MOVIE=str(out), FM_HW_BPS='3000000')
        cmd = [*args, str(len(frames))]
        assert subprocess.check_output(cmd, env=env, input=b''.join(frames)) == b''
        stream = json.loads(subprocess.check_output([
            'ffprobe', '-v', 'error', '-count_frames', '-show_streams', '-of', 'json', out]))['streams'][0]
        assert stream['codec_name'] == 'h264' and stream['color_space'] == 'bt709'
        assert int(stream['nb_read_frames']) == len(frames) and float(stream['duration']) == len(frames) / 25
        saved = out.read_bytes()
        assert subprocess.run(cmd, env=env, input=b''.join(frames), capture_output=True).returncode == 1
        assert out.read_bytes() == saved
        print("Hybrid overlays, inserts, frame timing, invalid inputs and hardware H.264 passed.")


if __name__ == '__main__':
    check()
