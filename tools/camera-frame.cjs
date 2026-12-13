// Webpack adapter for a single export. Keep the original audio logic, Img,
// retry settings and sequence clock. A normal fetch still handles all inserts,
// transparent video, callbacks and trimmed or retimed camera requests.
module.exports = function cameraFrame(text) {
  const source = require('./sync-frame.cjs')(text);
  const start = source.indexOf('var OffthreadVideoForRendering = (');
  const end = source.indexOf('// src/video/VideoForPreview', start);
  if (start < 0 || end <= start) throw Error('Cannot identify OffthreadVideo in this Remotion version');
  let body = source.slice(start, end);
  const replace = (before, after) => {
    const next = body.replace(before, after);
    if (next === body) throw Error('Unsupported Remotion OffthreadVideo implementation');
    body = next;
  };
  replace(
    'const [imageSrc, setImageSrc]',
    `const fmSrc = window.__fmCamera && !transparent && !onVideoFrame && !onError
    ? window.__fmCamera(src, absoluteFrame, currentTime, videoConfig.fps)
    : null;
  const [imageSrc, setImageSrc]`,
  );
  replace('if (!window.remotion_videoEnabled) {', 'if (fmSrc || !window.remotion_videoEnabled) {');
  replace(/(\[\s*actualSrc,\s*)(delayRenderRetries,)/, '$1fmSrc, $2');
  replace(
    'if (!imageSrc || !window.remotion_videoEnabled)',
    'if ((!fmSrc && !imageSrc) || !window.remotion_videoEnabled)',
  );
  replace(/(continueRender\d*\(imageSrc\.handle\);)/, 'if (!fmSrc) $1');
  replace('src: imageSrc.src,', 'src: fmSrc || imageSrc.src,');
  return source.slice(0, start) + body + source.slice(end);
};
