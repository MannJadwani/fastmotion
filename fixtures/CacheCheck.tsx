import React from 'react';
import {
  AbsoluteFill, Composition, interpolate, Loop, OffthreadVideo,
  registerRoot, staticFile, useCurrentFrame,
} from 'remotion';

// Frame counts are deliberate. The loop and the style changes cross different
// worker boundaries. From frame 0 to 15 each of four workers sees a constant
// tree even though the output must alternate between two distinct frames.
const CacheCheck: React.FC = () => {
  const frame = useCurrentFrame();
  const alternating = frame < 16 && frame % 2 === 1;
  const narrow = frame >= 56 && frame < 84;
  const rotated = frame >= 72 && frame < 88;
  const flash = frame === 53 || frame === 111;
  const title = alternating ? 'Orange' : frame < 48 ? 'Blue' : 'A line that wraps when the panel shrinks';
  const progress = frame < 16 ? (alternating ? 85 : 20) :
    frame < 24 ? 30 : frame < 60 ? (frame - 24) * 2.75 :
    frame < 96 ? (frame - 60) * 8.125 : 80;

  return (
    <AbsoluteFill style={{background: 'linear-gradient(115deg, #051d33, #276378)'}}>
      <div style={{
        position: 'absolute', left: 32, top: 40, width: narrow ? 390 : 552, height: 348,
        padding: 28, backgroundColor: flash ? '#ce4f3e' : '#fff7e8',
        boxShadow: flash ? '0 12px 32px #f00000' : '0 20px 64px rgba(0,0,0,0.6)',
        transform: rotated ? 'rotate(4deg)' : 'none',
      }}>
        <div style={{
          fontSize: 40, fontWeight: 700, color: '#1f253b',
          opacity: interpolate(frame, [36, 42, 48], [1, 0, 1], {
            extrapolateLeft: 'clamp', extrapolateRight: 'clamp',
          }),
        }}>{title}</div>
        <div style={{fontSize: 27, color: '#2f5a68'}}>This sits below the title.</div>
      </div>
      {frame >= 16 && frame < 96 && (
        <div style={{
          position: 'absolute', left: 615, top: 40, width: 310, height: 348,
          overflow: 'hidden', borderRadius: frame < 63 ? 0 : 26,
        }}>
          <Loop durationInFrames={23}>
            <OffthreadVideo src={staticFile('media/talking-head.mp4')} muted
              style={{width: '100%', height: '100%', objectFit: 'cover'}} />
          </Loop>
        </div>
      )}
      <div style={{
        position: 'absolute', left: 32, bottom: 40, width: narrow ? 453 : 896, height: 40,
        backgroundColor: '#314b63',
      }}>
        <div style={{
          width: frame >= 60 && frame < 96 ? progress : String(progress) + '%',
          height: '100%', borderRadius: 5,
          backgroundColor: alternating || frame === 74 ? '#ff8f4a' : '#80ceda',
        }} />
      </div>
    </AbsoluteFill>
  );
};

const Root: React.FC = () => (
  <Composition id="CacheCheck" component={CacheCheck} width={960} height={540}
    fps={30} durationInFrames={120} />
);

registerRoot(Root);
