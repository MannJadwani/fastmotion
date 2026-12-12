import React from 'react';
import {
  AbsoluteFill, Composition, Sequence, Easing, interpolate, registerRoot, spring,
  useCurrentFrame, useVideoConfig,
} from 'remotion';

export const NativeCheck: React.FC = () => {
  const frame = useCurrentFrame();
  const {fps} = useVideoConfig();
  const second = Math.floor(frame / fps);
  const slide = spring({frame, fps, config: {damping: 12}});
  const fade = interpolate(frame, [5, 22], [0.2, 1], {
    easing: Easing.quad, extrapolateLeft: 'clamp', extrapolateRight: 'clamp',
  });
  return (
    <AbsoluteFill style={{backgroundColor: '#122339'}}>
      <div style={{
        position: 'absolute', top: 42, left: 48, color: '#ffffff',
        fontFamily: 'Helvetica', fontWeight: 700, fontSize: 44,
      }}>Second {second + 1}</div>
      <div style={{
        position: 'absolute', left: 48 + frame, top: 128 + frame / 4,
        width: 84 + frame * 2, height: 40, opacity: fade, backgroundColor: '#65d9cb',
      }} />
      <div style={{
        position: 'absolute', left: 48, top: 232, width: 72, height: 72,
        backgroundColor: '#ffaf56', transform: `translateX(${slide * 386}px)`,
      }} />
      <Sequence from={17} durationInFrames={39}>
        <div style={{position: 'absolute', top: 205, left: 120, height: 6,
          width: frame * 3, backgroundColor: '#ffffff'}} />
      </Sequence>
    </AbsoluteFill>
  );
};

// A custom function must keep this composition on React. A single flash
// between second boundaries exposes any attempt to infer a static scene.
const flashColor = (frame: number) => frame === 73 ? '#ffffff' : '#122339';

export const FallbackCheck: React.FC = () => {
  const frame = useCurrentFrame();
  return <AbsoluteFill style={{backgroundColor: flashColor(frame)}} />;
};

const Root: React.FC = () => (
  <>
    <Composition id="NativeCheck" component={NativeCheck} width={640} height={360}
      fps={30} durationInFrames={120} />
    <Composition id="FallbackCheck" component={FallbackCheck} width={640} height={360}
      fps={30} durationInFrames={120} />
  </>
);

registerRoot(Root);
