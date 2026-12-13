// Run inside the render bundle only. OffthreadVideo has already converted
// sequences, trims and playback rates into source time at this point.
function mediaLayer(files, src, frame, time, fps, style, eligible) {
  const base = (window.remotion_staticBase ?? '') + '/';
  if (typeof src !== 'string' || !src.startsWith(base)) return null;
  const index = files.indexOf(src.slice(base.length));
  if (index < 0) return null;
  if (!eligible || !style || !Number.isFinite(time) || time < 0) {
    if (index === 0) throw Error('Metal needs a muted camera without frame callbacks or transparency');
    return null;
  }
  if (index === 0) {
    if (Math.abs(frame - time * fps) > 1e-6) throw Error('Metal camera must follow the composition clock');
    return { 'data-fm-camera': '' };
  }
  // Other media stay in the Remotion graphics pass, including tinted and
  // semitransparent video over a coloured background.
  const pos = String(style.objectPosition ?? '50% 50%').match(/^(\d+(?:\.\d+)?)% 50%$/);
  if (
    style.objectFit !== 'cover' ||
    !pos ||
    +pos[1] > 100 ||
    Number(style.opacity ?? 1) !== 1 ||
    style.filter ||
    style.transform ||
    style.clipPath ||
    style.borderRadius
  )
    return null;
  return { 'data-fm-inset': JSON.stringify([index, time, +pos[1] / 100, 1]) };
}

// Convert only a flat black-backed stack. CSS rules hide the original pixels
// without changing styles that React will reconcile on the next seek.
function extractStack(portal, liftText) {
  const root = portal.firstElementChild;
  if (!root || root.nextElementSibling) throw Error('Use one full-size root for automatic layers');
  let css = document.getElementById('fm-camera-styles');
  if (!css) {
    css = document.createElement('style');
    css.id = 'fm-camera-styles';
    css.textContent =
      '[data-fm-clear]{background-color:transparent!important}' +
      '[data-fm-layer]{transform:none!important;opacity:1!important}';
    document.head.appendChild(css);
  }
  for (const node of portal.querySelectorAll('[data-fm-layer],[data-fm-clear],[data-fm-overlay]')) {
    node.removeAttribute('data-fm-layer');
    node.removeAttribute('data-fm-clear');
    node.removeAttribute('data-fm-overlay');
  }
  const box = root.getBoundingClientRect();
  if (box.x !== 0 || box.y !== 0 || box.width !== innerWidth || box.height !== innerHeight)
    throw Error('Metal needs a full-size stage');
  root.dataset.fmOverlay = '';
  const clear = new Set([root]);
  const camera = root.querySelector('[data-fm-camera]');
  if (camera) {
    if (camera.offsetWidth !== innerWidth || camera.offsetHeight !== innerHeight)
      throw Error('Metal needs a full-size camera before scaling');
    for (let p = camera; p && p !== root; p = p.parentElement) {
      if (p.parentElement !== root && p.parentElement.childElementCount !== 1)
        throw Error('The camera needs its own container');
      clear.add(p);
    }
  }
  const inset = root.querySelector('[data-fm-inset]');
  if (inset) {
    const parent = inset.parentElement;
    const r = inset.getBoundingClientRect(),
      b = parent.getBoundingClientRect();
    if (
      parent.parentElement !== root ||
      parent.childElementCount !== 1 ||
      r.x !== b.x ||
      r.y !== b.y ||
      r.width !== b.width ||
      r.height !== b.height
    )
      throw Error('An insert must fill its own box on the stage');
    for (const p of [inset, parent]) {
      const s = getComputedStyle(p);
      if (s.filter !== 'none' || s.opacity !== '1' || s.transform !== 'none')
        throw Error('Unsupported insert effect');
      clear.add(p);
    }
  }
  // Anything painted before a lifted video would be incorrectly blended
  // above it. Zero-size SVG filter definitions have no pixels of their own.
  if (camera || inset) {
    const video = [...root.children].filter((n) => clear.has(n));
    const visible = [...root.children].filter(
      (n) =>
        !(
          n.localName === 'svg' &&
          n.getAttribute('width') === '0' &&
          n.getAttribute('height') === '0' &&
          [...n.children].every((el) => el.localName === 'defs')
        ),
    );
    if (video.some((n, i) => n !== visible[i]) || (camera && !video[0]?.contains(camera)))
      throw Error('Keep the camera first, the insert second and graphics above both');
  }
  for (const p of clear) {
    const s = getComputedStyle(p);
    if (
      !['rgb(0, 0, 0)', 'rgba(0, 0, 0, 0)'].includes(s.backgroundColor) ||
      s.backgroundImage !== 'none' ||
      s.mixBlendMode !== 'normal' ||
      s.clipPath !== 'none' ||
      s.borderRadius !== '0px' ||
      s.maskImage !== 'none' ||
      s.boxShadow !== 'none' ||
      s.backdropFilter !== 'none' ||
      s.visibility !== 'visible' ||
      s.display === 'none' ||
      s.opacity !== '1' ||
      s.zIndex !== 'auto' ||
      s.rotate !== 'none' ||
      s.scale !== 'none' ||
      s.translate !== 'none' ||
      (p !== root &&
        p !== camera &&
        camera &&
        p.contains(camera) &&
        (s.overflowX !== 'visible' || s.overflowY !== 'visible')) ||
      [s.borderTopWidth, s.borderRightWidth, s.borderBottomWidth, s.borderLeftWidth].some(parseFloat)
    )
      throw Error('Automatic layers need plain black or transparent video backgrounds');
    p.dataset.fmClear = '';
  }
  // Only a topmost plain text block may move independently of the overlay.
  const text = root.lastElementChild;
  const scale =
    text?.style.transform.match(/^scale\(([\d.]+)\)$/) ??
    (!text?.style.transform && text?.style.opacity ? [null, '1'] : null);
  if (
    !liftText ||
    !scale ||
    !(+scale[1] > 0) ||
    text.tagName !== 'DIV' ||
    text.style.transformOrigin ||
    text.style.position !== 'absolute' ||
    !text.textContent.trim() ||
    text.querySelector(':not(span)') ||
    !text.querySelector('span')
  )
    return;
  const style = getComputedStyle(text);
  const opacity = Number(style.opacity);
  if (
    !Number.isFinite(opacity) ||
    opacity < 0 ||
    opacity > 1 ||
    style.zIndex !== 'auto' ||
    style.filter !== 'none' ||
    style.backdropFilter !== 'none' ||
    style.mixBlendMode !== 'normal' ||
    text.getAnimations({ subtree: true }).length
  )
    return;
  if (
    [...text.querySelectorAll('span')].some((child) => {
      const s = getComputedStyle(child);
      return s.backdropFilter !== 'none' || s.mixBlendMode !== 'normal';
    })
  )
    return;
  text.dataset.fmLayer = JSON.stringify([1 / +scale[1], 0, 0, 0, opacity]);
  const r = text.getBoundingClientRect();
  if (!r.width || !r.height || r.left < 0 || r.top < 0 || r.right > innerWidth || r.bottom > innerHeight)
    text.removeAttribute('data-fm-layer');
}

module.exports = function autoLayers(text) {
  const options = this.getOptions();
  this.addDependency(require.resolve('./sync-frame.cjs'));
  const source = require('./sync-frame.cjs')(text);
  const start = source.indexOf('var OffthreadVideoForRendering = (');
  const end = source.indexOf('// src/video/VideoForPreview', start);
  if (start < 0 || end <= start || !source.includes('var portalNode = () =>'))
    throw Error('Unsupported Remotion bundle for automatic layers');
  let body = source.slice(start, end);
  const replace = (pattern, replacement) => {
    const updated = body.replace(pattern, replacement);
    if (updated === body) throw Error('Cannot install automatic video layer adapter');
    body = updated;
  };
  const jsx = body.match(/(jsx\d*)\(Img, \{/);
  const props = body.match(/\.\.\.(props\d*)\s*\}\) =>/);
  if (!jsx || !props) throw Error('Cannot identify video image component');
  replace(
    'const [imageSrc, setImageSrc]',
    `const fmLayer = fmMediaLayer(fmSources, src, absoluteFrame,
      currentTime, videoConfig.fps, ${props[1]}.style, muted && !transparent && !onVideoFrame && !onError && !${props[1]}.className);
  const [imageSrc, setImageSrc]`,
  );
  replace('if (!window.remotion_videoEnabled) {', 'if (fmLayer || !window.remotion_videoEnabled) {');
  replace(/(\[\s*actualSrc,\s*)(delayRenderRetries,)/, '$1Boolean(fmLayer), $2');
  replace(
    'if (!imageSrc || !window.remotion_videoEnabled)',
    'if (fmLayer && window.remotion_videoEnabled) return ' +
      jsx[1] +
      '("div", {...fmLayer, style: ' +
      props[1] +
      '.style});\n' +
      '  if (!imageSrc || !window.remotion_videoEnabled)',
  );
  return (
    source.slice(0, start) +
    body +
    source.slice(end) +
    '\nconst fmSources = ' +
    JSON.stringify(options.files) +
    ';\nconst fmMediaLayer = ' +
    mediaLayer.toString() +
    ';\nwindow.__fmExtractStack = () => (' +
    extractStack.toString() +
    ')(portalNode(), ' +
    !!options.liftText +
    ');\n'
  );
};
