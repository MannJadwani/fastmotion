// Sample a deterministic animation once, outside the React component.
// x and y are translations from the element's laid-out position in pixels.
// Rotation is clockwise in degrees. Scaling and rotation use the box center.
export function motionTrack(
  length: number,
  sample: (frame: number) => {
    x?: number;
    y?: number;
    scale?: number;
    rotation?: number;
    opacity?: number;
  },
) {
  if (!Number.isSafeInteger(length) || length < 1) throw Error('Invalid track length');
  const poses = Array.from({ length }, (_, frame) => {
    const { x = 0, y = 0, scale = 1, rotation = 0, opacity = 1 } = sample(frame);
    if (![x, y, scale, rotation, opacity].every(Number.isFinite) || scale <= 0 || opacity < 0 || opacity > 1)
      throw Error('Invalid layer pose at frame ' + frame);
    const radians = (rotation * Math.PI) / 180;
    const a = Math.cos(radians) / scale,
      b = Math.sin(radians) / scale;
    return JSON.stringify([a, b, x, y, opacity]);
  });
  return (frame: number) => {
    if (!Number.isInteger(frame) || frame < 0 || frame >= length) throw Error('Frame outside motion track');
    return poses[frame];
  };
}
