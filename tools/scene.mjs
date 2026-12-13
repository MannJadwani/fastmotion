// Explicit, opt-in compiler for trusted, synchronous React compositions.
// Evaluate the component at each frame. Separate the video clock and reuse
// identical markup. Project JavaScript runs in Node with local user access.
import { createHash } from 'node:crypto';
import { readFile, realpath } from 'node:fs/promises';
import { join, resolve, relative, isAbsolute, sep } from 'node:path';
import { createRequire } from 'node:module';

const check = (ok, why) => {
  if (!ok) throw Error('Scene mode: ' + why);
};
const hash = (data, algo = 'sha256') => createHash(algo).update(data).digest('hex');
const only = (props, keys) => Object.keys(props).every((key) => keys.includes(key));
const number = '([-+]?(?:[0-9]+(?:[.][0-9]*)?|[.][0-9]+)(?:[eE][-+]?[0-9]+)?)';
const scaleBy = new RegExp('^scale[(]' + number + '[)]$');

// A constant vertical black shade is safe to combine with the camera.
// Keep all other backgrounds in Chromium.
function gradient(el, rem) {
  if (
    el?.type !== rem.AbsoluteFill ||
    !only(el.props, ['style']) ||
    !only(el.props.style ?? {}, ['background'])
  )
    return null;
  const m = /^linear-gradient\(to bottom,\s*(.*)\)$/.exec(el.props.style?.background);
  if (!m) return null;
  const stops = [];
  for (const token of m[1].split(/,\s*(?=rgba)/)) {
    const parts = /^rgba\(\s*0,\s*0,\s*0,\s*(\d*\.?\d+)\s*\)\s+(\d*\.?\d+)%$/.exec(token);
    if (!parts || +parts[1] > 1 || +parts[2] > 100 || +parts[2] / 100 <= (stops.at(-1)?.[0] ?? -1))
      return null;
    stops.push([+parts[2] / 100, +parts[1]]);
  }
  return stops.length >= 2 && stops.length <= 16 ? stops : null;
}

async function prepare(o, load) {
  const React = load('react');
  const { renderToString } = load('react-dom/server');
  const rem = load('remotion');
  const fonts = new Map();
  const cli = createRequire(load.resolve('@remotion/cli'));
  const bundler = createRequire(cli.resolve('@remotion/bundler'));
  const build = await bundler('esbuild').build({
    absWorkingDir: o.project,
    entryPoints: [o.entry],
    platform: 'node',
    jsx: 'automatic',
    bundle: true,
    packages: 'external',
    format: 'cjs',
    write: false,
    logLevel: 'silent',
  });
  check(build.outputFiles.length === 1, 'external stylesheets and assets require full Remotion');
  const input = JSON.parse(o.props ?? '{}');
  const environment = () => ({
    ...rem.getRemotionEnvironment(),
    isRendering: true,
    isPlayer: false,
    isStudio: false,
    isReadOnlyStudio: false,
  });
  let root, config, frame;
  const offset = React.createContext(null);
  let rendering = false;
  const sequence = () => (rendering ? React.useContext(offset) : null);
  function MediaVideo() {
    throw Error('Scene mode requires a single background video');
  }
  const api = {
    ...rem,
    getInputProps: () => input,
    getRemotionEnvironment: environment,
    useRemotionEnvironment: environment,
    AbsoluteFill(props) {
      check(only(props, ['style', 'children']), 'timed or extended AbsoluteFill needs full Remotion');
      return React.createElement(rem.AbsoluteFill, props);
    },
    OffthreadVideo: () => {
      throw Error('Scene mode requires exactly one background camera');
    },
    registerRoot(fn) {
      root = fn;
    },
    useCurrentFrame: () => frame - (sequence()?.start ?? 0),
    useVideoConfig: () => {
      const ctx = sequence();
      return ctx ? { ...config, durationInFrames: ctx.length } : config;
    },
    Sequence(props) {
      const parent = sequence();
      const { layout, from = 0, durationInFrames = Infinity, children } = props;
      check(
        only(props, ['from', 'durationInFrames', 'layout', 'children']) &&
          layout === 'none' &&
          Number.isSafeInteger(from) &&
          from >= 0 &&
          (durationInFrames === Infinity || (Number.isSafeInteger(durationInFrames) && durationInFrames > 0)),
        'only non-negative, whole-frame overlay sequences with layout="none" are supported',
      );
      const start = (parent?.start ?? 0) + from;
      const length = Math.min((parent?.length ?? config.durationInFrames) - from, durationInFrames);
      if (frame < start || frame >= start + length) return null;
      return React.createElement(offset.Provider, { value: { start, length } }, children);
    },
    staticFile: (name) => resolve(o.project, 'public', name),
  };
  for (const name of [
    'Audio',
    'Html5Audio',
    'Html5Video',
    'Video',
    'Img',
    'Series',
    'Loop',
    'Freeze',
    'Still',
    'IFrame',
    'AnimatedImage',
    'delayRender',
    'continueRender',
    'cancelRender',
    'useDelayRender',
    'useCurrentScale',
  ]) {
    api[name] = () => {
      throw Error('Scene mode: ' + name + ' needs full Remotion');
    };
  }
  const require = (name) => {
    if (name === 'remotion') return api;
    if (name === '@remotion/media') return { Video: MediaVideo };
    if (name === '@remotion/fonts')
      return {
        loadFont(options) {
          const { family: fontFamily, url, weight = '400', style = 'normal', format } = options;
          check(
            only(options, ['family', 'url', 'weight', 'style', 'format']) &&
              ['truetype', 'woff2'].includes(format) &&
              typeof url === 'string' &&
              isAbsolute(url),
            'use a local staticFile TrueType or WOFF2 font',
          );
          const font = { fontFamily, url, weight, style, format };
          fonts.set(JSON.stringify(font), font);
          return Promise.resolve();
        },
      };
    if (!name.startsWith('@remotion/google-fonts/')) return load(name);
    const mod = load(name);
    return {
      ...mod,
      loadFont(style, { weights, subsets } = {}) {
        const { fontFamily, fonts: src } = mod.getInfo();
        check(weights?.length && subsets?.length === 1, 'use explicit font weights and a single subset');
        for (const weight of weights) {
          const url = src[style]?.[weight]?.[subsets[0]];
          check(url && /^https:\/\/fonts\.gstatic\.com\//.test(url), 'unknown Google font');
          const font = { fontFamily, style, weight, url };
          fonts.set(JSON.stringify(font), font);
        }
        return { fontFamily };
      },
    };
  };
  const module = { exports: {} };
  new Function('require', 'module', 'exports', build.outputFiles[0].text)(require, module, module.exports);
  check(typeof root === 'function', 'register a synchronous root');
  const tree = root();
  const entries = React.Children.toArray(tree.type === React.Fragment ? tree.props.children : tree);
  const entry = entries.find((c) => c.type === rem.Composition && c.props.id === o.comp);
  check(
    entry && typeof entry.props.component === 'function' && !entry.props.calculateMetadata,
    'use a direct composition with fixed metadata',
  );
  const c = entry.props;
  const { width, height, fps, durationInFrames: duration } = c;
  check(
    [width, height, fps, duration].every((n) => Number.isSafeInteger(n) && n > 0) &&
      fps <= 240 &&
      width * height <= 4096 * 2160,
    'invalid dimensions or frame rate',
  );
  const props = { ...c.defaultProps, ...input };
  config = {
    id: o.comp,
    width,
    height,
    fps,
    durationInFrames: duration,
    props,
    defaultProps: c.defaultProps ?? {},
  };
  const [first, last] = o.frames ? o.frames.split('-').map(Number) : [0, duration - 1];
  check(first <= last && last < duration, 'invalid frame range');
  const plan = {
    version: o.layers ? 2 : 1,
    insertCount: 0,
    comp: o.comp,
    width,
    height,
    fps,
    first,
    count: last - first + 1,
    duration,
    timed: true,
    assume709: !!o['assume-bt709'],
    frames: [],
  };
  check(plan.count <= 1_000_000, 'export a smaller range');
  const camera = await realpath(o.camera);
  let src;
  function evaluate(i) {
    frame = i;
    const stage = c.component(props);
    check(
      stage?.type === api.AbsoluteFill &&
        only(stage.props, ['children', 'style']) &&
        only(stage.props.style ?? {}, ['backgroundColor', 'background']) &&
        [stage.props.style?.backgroundColor, stage.props.style?.background].every((c) =>
          ['#000', '#000000', 'black', undefined].includes(c),
        ),
      'use a black or transparent AbsoluteFill root',
    );
    const [base, ...art] = React.Children.toArray(stage.props.children);
    let v = base,
      zoom = 1;
    if (base?.type === api.AbsoluteFill) {
      const m = scaleBy.exec(base.props.style?.transform);
      check(
        only(base.props, ['children', 'style']) &&
          only(base.props.style ?? {}, ['transform']) &&
          m &&
          Number.isFinite(+m[1]) &&
          +m[1] >= 1,
        'only centered camera zoom is supported',
      );
      zoom = +m[1];
      v = React.Children.only(base.props.children);
    }
    const style = v?.props.style;
    const media = v?.type === MediaVideo;
    if (i === first && media) plan.mediaCover = true;
    check(
      media === !!plan.mediaCover && (!media || o.painter === 'metal'),
      'a stationary @remotion/media video track requires --painter metal',
    );
    check(
      (media
        ? only(v.props, ['src', 'muted', 'style', 'objectFit']) &&
          v.props.objectFit === 'cover' &&
          !style?.objectFit
        : v?.type === api.OffthreadVideo &&
          only(v.props, ['src', 'muted', 'style']) &&
          style?.objectFit === 'cover') &&
        [width, '100%'].includes(style?.width) &&
        [height, '100%'].includes(style?.height) &&
        only(style, ['width', 'height', 'objectFit']) &&
        typeof v.props.src === 'string',
      'expected one full-frame, untrimmed OffthreadVideo or media Video behind the artwork',
    );
    src ??= v.props.src;
    plan.muted ??= v.props.muted === true;
    check(
      src === v.props.src && plan.muted === (v.props.muted === true),
      'camera source or mute setting changed',
    );
    const w = width * zoom,
      h = height * zoom;
    return {
      art,
      wrapper: base.type === api.AbsoluteFill,
      zoom,
      geometry: [(width - w) / 2, (height - h) / 2, w, h, 0, 1, 1],
    };
  }
  function markup(art) {
    rendering = true;
    let html;
    try {
      html = renderToString(React.createElement(rem.AbsoluteFill, null, ...art));
    } finally {
      rendering = false;
    }
    check(
      !/<!--\$|<(?:template|video|audio|iframe|img|canvas|style|script|link|object|embed|input|textarea|animate\w*|set|image|foreignObject)\b|\b(?:(?:animation|transition)(?:-[a-z-]+)?|backdrop-filter|mix-blend-mode|z-index):|url\s*[(](?!#[a-z0-9_-]+[)])/i.test(
        html,
      ),
      'use self-contained, inline, deterministic overlays without external assets or time-based effects',
    );
    return html;
  }
  const runs = [];
  let markupBytes = 0;
  let previous, sprite;
  const translate = new RegExp('^translate([XY])[(]' + number + 'px[)]$');
  for (let i = first; i <= last; i++) {
    const { art, geometry, wrapper, zoom } = evaluate(i);
    if (i === first) plan.wrapped = wrapper;
    check(plan.wrapped === wrapper, 'camera wrapper changed during export');
    const shade = o.painter !== 'metal' || o['browser-gradient'] ? null : gradient(art[0], api);
    if (i === first && shade) plan.shade = shade;
    if (plan.shade) {
      check(JSON.stringify(shade) === JSON.stringify(plan.shade), 'gradient changed, use --browser-gradient');
      art.shift();
    }
    let pose;
    if (o.layers) {
      const el = art.shift();
      const style = el?.props.style;
      const m = translate.exec(style?.transform);
      check(
        el?.type === 'div' && style?.position === 'absolute' && m && Number.isFinite(+m[2]),
        'first overlay must be an absolutely positioned, translated div for --layers',
      );
      const html = markup([
        React.cloneElement(el, { style: { ...style, transform: 'translate(0px, 0px)' } }),
      ]);
      sprite ??= html;
      check(sprite === html, 'the moving artwork itself must stay identical');
      pose = [1, 0, m[1] === 'X' ? +m[2] : 0, m[1] === 'Y' ? +m[2] : 0, 0, 0, 1];
    }
    // The camera, zoom and optional shade are already in the Metal plan.
    // An empty React child list needs no DOM, layout or snapshot.
    const html = !art.length && o.painter === 'metal' && !o['no-reuse'] ? '' : markup(art);
    if (!previous || html !== previous.html || o['no-reuse']) {
      markupBytes += Buffer.byteLength(html);
      check(markupBytes <= 128 * 1024 * 1024, 'graphics plan exceeds 128 MiB, export a smaller range');
      previous = { html, frames: [] };
      runs.push(previous);
    }
    previous.frames.push({ i, geometry, pose, zoom });
  }
  check((await realpath(src)) === camera, '--camera must match the composition source');
  const data = new Map();
  const css = [];
  for (const { url, fontFamily, weight, style, format } of fonts.values()) {
    check(
      /^[a-zA-Z0-9 _-]+$/.test(fontFamily) &&
        /^\d{1,3}(?: \d{1,3})?$/.test(weight) &&
        /^(normal|italic)$/.test(style),
      'invalid font declaration',
    );
    if (!data.has(url)) {
      const dir = o['font-dir'] ?? join(o.project, 'node_modules/.cache/metalreel/fontlar');
      const file = format ? await realpath(url) : join(dir, hash(url, 'sha1') + '.woff2');
      if (format) {
        const sub = relative(await realpath(join(o.project, 'public')), file);
        check(
          sub && !isAbsolute(sub) && sub !== '..' && !sub.startsWith('..' + sep),
          'load fonts from the public directory',
        );
      }
      const bytes = await readFile(file).catch(() => {
        throw Error('Missing local font ' + file + ' for ' + url);
      });
      check(
        format === 'truetype'
          ? bytes.readUInt32BE(0) === 0x00010000
          : bytes.toString('ascii', 0, 4) === 'wOF2',
        'unexpected font format',
      );
      data.set(url, bytes.toString('base64'));
    }
    css.push(
      '@font-face{font-family:"' +
        fontFamily +
        '";font-weight:' +
        weight +
        ';font-style:' +
        style +
        ';src:url(data:font/' +
        (format === 'truetype' ? 'ttf' : 'woff2') +
        ';base64,' +
        data.get(url) +
        ') format("' +
        (format ?? 'woff2') +
        '")}',
    );
  }
  return { plan, runs, sprite, css: css.join('') };
}

export async function evaluate(client, fn, ...args) {
  const { value } = await client.send('Runtime.evaluate', {
    expression: '(' + fn.toString() + ')(...' + JSON.stringify(args) + ')',
    awaitPromise: true,
    returnByValue: true,
    timeout: 30000,
  });
  if (value.exceptionDetails)
    throw Error(value.exceptionDetails.exception?.description ?? 'Chromium evaluation failed');
  return value.result.value;
}
export async function pageFor(browser, index, { width, height }, css, url) {
  const page = await browser.newPage({
    context: () => null,
    logLevel: 'error',
    indent: false,
    pageIndex: index,
    onBrowserLog: null,
    onLog: () => {},
  });
  await page.setViewport({ width, height, deviceScaleFactor: 1 });
  const client = page._client();
  if (url) {
    const { once } = await import('node:events');
    const loaded = once(client, 'Page.loadEventFired', { signal: AbortSignal.timeout(30000) });
    loaded.catch(() => {});
    const { value } = await client.send('Page.navigate', { url });
    check(!value.errorText, 'camera server unavailable');
    await loaded;
  } else {
    await client.send('Emulation.setDefaultBackgroundColorOverride', { color: { r: 0, g: 0, b: 0, a: 0 } });
  }
  await evaluate(
    client,
    async (css, transparent) => {
      if (transparent) {
        document.open();
        document.write('<!doctype html><html><head></head><body></body></html>');
        document.close();
      }
      const sheet = document.createElement('style');
      sheet.textContent = '*{box-sizing:border-box}body{margin:0;overflow:hidden}' + css;
      document.body.style.background = transparent ? 'transparent' : 'black';
      document.head.appendChild(sheet);
      await Promise.all(Array.from(document.fonts, (font) => font.load()));
      await document.fonts.ready;
      return true;
    },
    css,
    !url,
  );
  return page;
}
async function paint(page, html, { width, height }, layer = false) {
  const client = page._client();
  await evaluate(
    client,
    (html, layer) => {
      document.body.innerHTML = html;
      if (layer) {
        const node = document.body.firstElementChild.firstElementChild;
        for (const el of [node, ...node.querySelectorAll('*')]) {
          const r = el.getBoundingClientRect();
          const css = getComputedStyle(el);
          if (
            r.left < 0 ||
            r.top < 0 ||
            r.right > innerWidth ||
            r.bottom > innerHeight ||
            css.filter !== 'none' ||
            css.boxShadow !== 'none' ||
            css.textShadow !== 'none' ||
            css.outlineStyle !== 'none'
          )
            throw Error('Untranslated artwork must fit within the stage');
        }
      }
      return true;
    },
    html,
    layer,
  );
  const { value } = await client.send('Page.captureScreenshot', {
    format: 'png',
    clip: { x: 0, y: 0, width, height, scale: 1 },
    captureBeyondViewport: true,
    optimizeForSpeed: true,
    fromSurface: true,
  });
  const png = Buffer.from(value.data, 'base64');
  return { png, id: hash(png) };
}

export async function compileScene(o, load, stats) {
  const begin = performance.now();
  const { plan, runs, sprite, css } = await prepare(o, load);
  const needsBrowser = o.painter !== 'metal' || !!sprite || runs.some(({ html }) => html !== '');
  stats.scene = { runs: runs.length, compileMs: performance.now() - begin, needsBrowser };
  return {
    plan,
    needsBrowser,
    async renderMovie(options) {
      const { renderMovie } = await import('./scene-browser.mjs');
      return renderMovie({ ...options, o, plan, runs, css, stats });
    },
    async render(browser, workers, send) {
      if (!needsBrowser) {
        // A transparent RGBA texel with a PNG oFFs at (0, 0). The same
        // cropped-image path clears the rest of the surface on replay.
        const png = Buffer.from(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACW9GRnMAAAAAAAAAAADaKrbOAAAAC0lEQVR4nGNgAAIAAAUAAXpeqz8AAAAASUVORK5CYII=',
          'base64',
        );
        const id = hash(png);
        stats.scene.pagesMs = 0;
        for (const run of runs) for (const { i, geometry } of run.frames) await send(i, geometry, id, png);
        return;
      }
      const start = performance.now();
      const pages = await Promise.all(
        Array.from({ length: Math.min(workers, runs.length) }, (_, i) => pageFor(browser, i, plan, css)),
      );
      stats.scene.pagesMs = performance.now() - start;
      let layer;
      if (sprite) {
        layer = await paint(pages[0], sprite, plan, true);
        stats.layerCaptures++;
        stats.layerBytes += layer.png.length;
      }
      // Limit each page to a single outstanding capture, even if the
      // encoder stalls. Present in timeline order regardless of completion.
      const pending = new Map();
      const queue = (index) => {
        if (index >= runs.length) return;
        const promise = paint(pages[index % pages.length], runs[index].html, plan);
        promise.catch(() => {});
        pending.set(index, promise);
      };
      pages.forEach((_, i) => queue(i));
      for (const [k, run] of runs.entries()) {
        const { png, id } = await pending.get(k);
        pending.delete(k);
        queue(k + pages.length);
        stats.captured++;
        stats.fullPixels += plan.width * plan.height;
        stats.capturedPixels += plan.width * plan.height;
        stats.cacheHits += run.frames.length - 1;
        for (const { i, geometry, pose } of run.frames) {
          if (pose) stats.layerFrames++;
          await send(i, geometry, id, png, pose ? { ...layer, pose } : undefined);
        }
      }
    },
  };
}
