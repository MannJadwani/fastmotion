import React from 'react';
import {AbsoluteFill, Audio, Composition, registerRoot, staticFile, useCurrentFrame} from 'remotion';

// A one-frame white flash marks each second of a six-second frequency sweep.
// The block crosses the viewport once. Every frame has a different position.
const AudioCheck: React.FC = () => {
  const frame = useCurrentFrame();
  return (
    <AbsoluteFill style={{backgroundColor: '#172638'}}>
      <Audio src={staticFile('media/tone.wav')} />
      <div
        style={{
          position: 'absolute',
          top: 148,
          left: 16 + 3 * frame,
          width: 64,
          height: 64,
          backgroundColor: frame % 30 === 0 ? '#ffffff' : '#ff9046',
        }}
      />
    </AbsoluteFill>
  );
};

const Root: React.FC = () => (
  <Composition
    id="AudioCheck"
    component={AudioCheck}
    width={640}
    height={360}
    fps={30}
    durationInFrames={180}
  />
);

registerRoot(Root);
