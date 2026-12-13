#!/usr/bin/env node
// One process per export. Remotion and its browser belong to the project.
import {spawn} from 'node:child_process';
import {existsSync} from 'node:fs';
import {link, mkdir, mkdtemp, readFile, realpath, rm, writeFile} from 'node:fs/promises';
import {createRequire} from 'node:module';
import {availableParallelism} from 'node:os';
import {basename, dirname, isAbsolute, join, relative, resolve, sep} from 'node:path';
import {performance} from 'node:perf_hooks';
import {fileURLToPath} from 'node:url';
import {parseArgs} from 'node:util';

const root = fileURLToPath(new URL('..', import.meta.url));
const start = performance.now();
const seconds = since => +(0.001 * (performance.now() - since)).toFixed(4);
const usage = [
  'node tools/render.mjs --project DIR --entry src/index.ts --comp ID --out movie.mp4',
  '     [--mode match|native|remotion] [--workers 1-16] [--bitrate 6M | --crf 16]',
  '     [--color-space bt709|bt601] [--x264-preset medium|fast] [--single-ref]',
  '     [--stream-camera FILE_IN_PUBLIC] [--decoder videotoolbox|software] [--prefetch-camera] [--chrome PATH]',
  '     [--frames FIRST-LAST] [--props JSON] [--muted] [--development]',
  '     [--audio-from FILE] [--report FILE.json] [--compare-with FILE.mp4]',
  '     [--deduplicate] [--jpeg-capture] [--codec x264|h264|hevc] [--bundle DIR]',
  '',
  'Match uses the project’s Chromium renderer. Native draws through Metal and Core Image.',
  'Remotion runs the unmodified renderer for comparison. --development is for test exports.',
  'Use --deduplicate only with deterministic markup in match mode.',
  'Native accepts an existing FastMotion bundle in place of the project and entry.',
  'Use --audio-from to copy an existing soundtrack over a full-length picture.',
].join('\n');

function options() {
  const strings = ['project','entry','comp','out','mode','workers','bitrate','crf','color-space','x264-preset','frames','props',
    'audio-from','report','compare-with','codec','bundle','stream-camera','decoder','chrome'];
  const flags = ['help','muted','development','deduplicate','jpeg-capture','single-ref','prefetch-camera'];
  const {values: v} = parseArgs({options: Object.fromEntries([
    ...strings.map(k => [k,{type:'string'}]), ...flags.map(k => [k,{type:'boolean'}])
  ])});
  if (v.help) { console.log(usage); return; }
  const mode = v.mode ?? 'match';
  if (!['native','remotion','match'].includes(mode)) throw Error('Invalid --mode');
  const native = mode === 'native';
  const chrome = v.chrome && resolve(v.chrome);
  if (chrome && (native || !existsSync(chrome))) throw Error('--chrome requires a browser mode and an installed executable');
  const streamCamera = v['stream-camera'];
  const prefetchCamera = Boolean(v['prefetch-camera']);
  if (prefetchCamera && !streamCamera) throw Error('--prefetch-camera needs --stream-camera');
  if (streamCamera && mode !== 'match') throw Error('--stream-camera needs Match mode');
  if (v.decoder && (!streamCamera || !['software', 'videotoolbox'].includes(v.decoder))) {
    throw Error('Use --decoder software or videotoolbox with --stream-camera');
  }
  const bundle = v.bundle && resolve(v.bundle);
  if (!v.out?.toLowerCase().endsWith('.mp4') || !v.comp || (!bundle && (!v.project || !v.entry))) throw Error(usage);
  if (bundle && (!native || v.project || v.entry)) throw Error('Use --bundle only for native mode, without --project or --entry');
  if (v.codec && (!native || !['x264','h264','hevc'].includes(v.codec))) throw Error('Select x264, h264 or hevc in native mode');
  if (v.deduplicate && mode !== 'match') throw Error('Frame deduplication requires match mode');
  const workers = Number(v.workers ?? (native ? 4 : mode === 'remotion' ? 3 : Math.min(6, availableParallelism())));
  if (!Number.isInteger(workers) || workers < 1 || workers > 16) throw Error('Expected --workers 1 through 16');
  const singleRef = Boolean(v['single-ref']);
  if (singleRef && (mode !== 'match' || v.crf === undefined || v['x264-preset'] !== 'fast')) {
    throw Error('Use --single-ref with Match, --crf and --x264-preset fast');
  }
  const jpeg = Boolean(v['jpeg-capture']);
  if (jpeg && (!native || bundle || (v.codec && v.codec !== 'x264'))) {
    throw Error('Use --jpeg-capture with --mode native, --project, --entry and x264');
  }
  const project = v.project && resolve(v.project);
  const entry = project && resolve(project, v.entry);
  if (!existsSync(bundle ? join(bundle,'index.html') : entry)) throw Error('Cannot find entry or bundle');
  const props = JSON.parse(v.props ?? '{}');
  if (!props || Array.isArray(props) || typeof props !== 'object') throw Error('Expected a JSON object for --props');
  const out = resolve(v.out);
  const report = v.report && resolve(v.report);
  if (report && !report.toLowerCase().endsWith('.json')) throw Error('The report must be a .json file');
  const compare = v['compare-with'] && resolve(v['compare-with']);
  const audio = v['audio-from'] && resolve(v['audio-from']);
  if (audio && (v.frames || v.muted)) throw Error('Use --audio-from for a full-length export without --muted');
  for (const path of [compare, audio]) if (path && !existsSync(path)) throw Error('Missing input ' + path);
  for (const path of [out, report]) if (path && existsSync(path)) throw Error('Choose an unused output path for ' + path);
  let range;
  if (v.frames) {
    if (!/^\d+(-\d+)?$/.test(v.frames)) throw Error('Expected --frames FIRST-LAST');
    const [a, b = a] = v.frames.split('-').map(Number);
    if (!Number.isSafeInteger(a) || !Number.isSafeInteger(b) || b < a) throw Error('Invalid frame range');
    range = [a,b];
  }
  const preset = v['x264-preset'];
  if (preset !== undefined && ((native && !jpeg) || !['medium', 'fast'].includes(preset))) {
    throw Error('Use --x264-preset medium or fast with Match, Remotion or --jpeg-capture');
  }
  const colorSpace = v['color-space'] ?? 'bt709';
  if (!['bt709','bt601'].includes(colorSpace) || (native && !jpeg && colorSpace !== 'bt709')) {
    throw Error('Use bt709 or bt601 with Match or Remotion. Native exports without --jpeg-capture use bt709');
  }
  let crf;
  if (v.crf !== undefined) {
    if ((native && !jpeg) || v.bitrate !== undefined) throw Error('Use --crf with Match, Remotion or --jpeg-capture, without --bitrate');
    crf = Number(v.crf);
    if (!v.crf.trim() || !Number.isFinite(crf) || crf < 0 || crf > 51) throw Error('Expected --crf 0 through 51');
  }
  let bitrate;
  if (v.bitrate !== undefined) {
    const parsed = /^(\d+(?:\.\d+)?)([kKmM]?)$/.exec(v.bitrate);
    if (!parsed) throw Error('Expected --bitrate 6M, 6000k or an integer in bits per second');
    bitrate = Math.round(Number(parsed[1]) * ({m:1e6,k:1e3}[parsed[2].toLowerCase()] ?? 1));
    if (!Number.isSafeInteger(bitrate) || bitrate < 1 || bitrate > 2147483647) throw Error('Invalid video bitrate');
  }
  return {mode, chrome, streamCamera, prefetchCamera, decoder:v.decoder ?? 'videotoolbox', singleRef, jpeg, project, entry, bundle, comp:v.comp, workers, props, out, report, compare, audio, range, bitrate, crf, colorSpace, preset,
          muted: Boolean(v.muted), development: Boolean(v.development), deduplicate: Boolean(v.deduplicate),
          codec: native ? v.codec ?? 'x264' : 'h264'};
}

function run(command, args, {accept=[0], log=true, env=process.env}={}) {
  return new Promise((resolve, reject) => {
    const child = spawn(command, args, {cwd:root, env, stdio:['ignore','pipe','inherit']});
    let output = '';
    child.stdout.on('data', b => {if (log) process.stdout.write(b); output += b;});
    child.once('error', reject);
    child.once('close', (code, signal) => {
      if (accept.includes(code)) resolve(output);
      else reject(Error(command + ' failed (' + (signal ?? code) + ')'));
    });
  });
}

async function nativeRender(o, work, dest, info) {
  const binary = join(root,'.build/release/fastmotion');
  if (!existsSync(binary)) throw Error('Run ./build.sh before using native mode');
  let bundle = o.bundle;
  if (!bundle) {
    const begin = performance.now();
    bundle = join(work, 'bundle');
    await run(process.execPath, [join(root,'tools/bundle.mjs'),o.project,o.entry,bundle]);
    info.bundleSeconds = seconds(begin);
  }
  const begin = performance.now();
  const env = {...process.env};
  for (const key of Object.keys(env)) if (key.startsWith('FASTMOTION_JPEG_')) delete env[key];
  if (o.jpeg) {
    const load = createRequire(projectModule(o.project, '@remotion/renderer'));
    const {getExecutablePath} = load('./compositor/get-executable-path.js');
    env.FASTMOTION_JPEG_FFMPEG = getExecutablePath({type:'ffmpeg', logLevel:'error', indent:false, binariesDirectory:null});
    env.FASTMOTION_JPEG_COLOR = o.colorSpace;
    if (o.crf !== undefined) env.FASTMOTION_JPEG_CRF = String(o.crf);
    if (o.preset) env.FASTMOTION_JPEG_PRESET = o.preset;
    info.jpegCapture = true;
  }
  const output = await run(binary, ['--bundle',bundle,'--comp',o.comp,'--out',dest,'--codec',o.codec,
    '--workers',String(o.workers),'--props',JSON.stringify(o.props),
    ...(o.audio || o.muted ? ['--muted'] : []),
    ...(o.range ? ['--frames',o.range.join('-')] : []), ...(o.bitrate ? ['--bitrate',String(o.bitrate)] : [])], {env});
  if (o.jpeg && !/^JPEG capture: 80$/m.test(output)) throw Error('Run ./build.sh to enable JPEG capture');
  info.renderSeconds = seconds(begin);
  const device = output.match(/^Metal device: (.+)$/m)?.[1];
  if (device) info.gpu = {renderer:device, backend:'Core Image / Metal'};
  info.native = {};
  for (const [key, label] of Object.entries({rustFrames:'Native frames',reactFrames:'React frames',
      directFrames:'Direct Metal frames',vectorLayers:'Metal vectors',filterGroups:'Filter groups',
      pageLoads:'WebKit loads',snapshots:'Snapshots',heldFrames:'Held frames'})) {
    const match = output.match(new RegExp(label + ': (\\d+)'));
    if (match) info.native[key] = Number(match[1]);
  }
}

function projectModule(project, name) {
  const req = createRequire(join(project, 'package.json'));
  try { return req.resolve(name); } catch (e) {
    if (e.code !== 'MODULE_NOT_FOUND') throw e;
    return createRequire(req.resolve('@remotion/cli')).resolve(name);
  }
}

async function browserRender(o, work, dest, info) {
  const req = createRequire(import.meta.url);
  const rendererEntry = projectModule(o.project, '@remotion/renderer');
  const {openBrowser, selectComposition, renderMedia} = req(rendererEntry);
  const {bundle} = req(projectModule(o.project, '@remotion/bundler'));
  const opts = {browserExecutable:o.chrome, chromiumOptions:{gl:'angle'}, logLevel:'warn', timeoutInMilliseconds:120000};
  const original = process.cwd();
  let hooks, browser, stopCamera;
  let completed = false;
  const camera = o.streamCamera ? await import('./match-camera.mjs') : null;
  try {
    process.chdir(o.project);
    if (o.mode === 'match') {
      const {installCapture} = await import('./capture.mjs');
      hooks = installCapture({rendererEntry, concurrency:o.workers, deduplicate:o.deduplicate});
      info.capture = hooks.stats;
      if (!hooks.stats.active) console.warn((camera ? 'Using the project renderer for other clips. ' : 'Using the stock renderer. ') + hooks.stats.reason);
    }
    const begin = performance.now();
    // Wait for both startup tasks even on failure so a late browser cannot
    // escape cleanup if Webpack rejects the composition.
    const publicDir = join(o.project, 'public');
    const [build, launch] = await Promise.allSettled([
      bundle({...(camera ? {webpackOverride:camera.cameraWebpack} : {}),
              rootDir:o.project, entryPoint:o.entry, outDir:join(work,'bundle'), enableCaching:true,
              ...(existsSync(publicDir) ? {publicDir, symlinkPublicDir:true} : {publicDir:null})}),
      openBrowser('chrome', opts)
    ]);
    if (launch.status === 'fulfilled') browser = launch.value;
    if (build.status === 'rejected') throw build.reason;
    if (launch.status === 'rejected') throw launch.reason;
    const common = {...opts, serveUrl:build.value, puppeteerInstance:browser, inputProps:o.props};
    const composition = await selectComposition({...common,id:o.comp});
    // A requested GL option does not prove hardware was selected. Query the
    // browser actually rendering the job. Other releases may hide this API.
    try {
      const {value:{gpu}} = await browser.connection.send('SystemInfo.getInfo');
      info.gpu = {renderer:gpu.auxAttributes?.glRenderer, backend:gpu.auxAttributes?.glImplementationParts,
        compositing:gpu.featureStatus?.gpu_compositing, rasterization:gpu.featureStatus?.rasterization};
    } catch { /* Unsupported renderer. Leave hardware unspecified. */ }
    if (camera) stopCamera = await camera.startCamera(o, browser, composition, rendererEntry, info);
    info.setupSeconds = seconds(begin);
    // Retain medium's lookahead and prediction, but search only one reference.
    // Remotion may also call this hook for a stream-copy or audio-only pass.
    const ffmpegOverride = ({args}) => {
      const i = args.findIndex((arg, index) => arg === 'libx264' && args[index - 1] === '-c:v');
      if (i < 0) return args;
      info.singleRef = true;
      return [...args.slice(0,i + 1), '-x264-params', 'ref=1:rc-lookahead=40:weightp=2', ...args.slice(i + 1)];
    };
    const startJob = performance.now();
    await renderMedia({...common, composition, outputLocation:dest, overwrite:false, codec:'h264',
      pixelFormat:'yuv420p', colorSpace:o.colorSpace, jpegQuality:80, imageFormat:'jpeg',
      muted: o.muted || Boolean(o.audio), concurrency:o.workers,
      ...(o.mode === 'match' && hooks?.stats.active ? {offthreadVideoThreads:2} : {}),
      ...(o.development ? {isProduction:false} : {}),
      ...(o.range ? {frameRange:o.range} : {}),
      ...(o.singleRef ? {ffmpegOverride} : {}),
      ...(o.preset ? {x264Preset:o.preset} : {}),
      ...(o.crf !== undefined ? {crf:o.crf} : {}),
      ...(o.bitrate ? {videoBitrate:(o.bitrate / 1000) + 'K'} : {})});
    if (o.singleRef && !info.singleRef) throw Error('Could not select a single H.264 reference frame');
    info.renderSeconds = seconds(startJob);
    completed = true;
  } finally {
    try { await browser?.close({silent:true}); }
    finally {
      process.chdir(original);
      const cleanup = await Promise.allSettled([hooks?.restore(), stopCamera?.(completed)]);
      const error = cleanup.find(result => result.status === 'rejected');
      if (completed && error) throw error.reason;
    }
  }
}

async function main() {
  const o = options();
  if (!o) return;
  const info = {mode:o.mode, composition:o.comp, workers:o.workers, codec:o.codec, bitrate:o.bitrate, crf:o.crf, colorSpace:o.colorSpace,
                preset:o.preset,
                range:o.range, audio:o.audio ? 'copied' : o.muted ? 'muted' : 'project'};
  await mkdir(dirname(o.out), {recursive:true});
  if (o.report) await mkdir(dirname(o.report), {recursive:true});
  // Do not put a bundle inside its own public assets, even via a symlink.
  const assets = o.project && join(o.project, 'public');
  if (assets && existsSync(assets)) {
    const dir = relative(await realpath(assets), await realpath(dirname(o.out)));
    if (!isAbsolute(dir) && dir !== '..' && !dir.startsWith('..' + sep)) {
      throw Error('Choose an output directory outside the project’s public assets');
    }
  }
  const work = await mkdtemp(join(dirname(o.out), '.fastmotion-'));
  try {
    const picture = join(work, 'picture.mp4');
    const isNative = o.mode === 'native';
    if (isNative) await nativeRender(o, work, picture, info);
    else await browserRender(o, work, picture, info);
    let movie = picture;
    if (o.audio) {
      const mux = performance.now();
      movie = join(work, 'final.mp4');
      await run('ffmpeg', ['-nostdin','-v','error','-n','-i', picture,
        '-i',o.audio,'-map','0:v:0','-map','1:a:0',
        '-c','copy','-movflags','+faststart',movie]);
      info.muxSeconds = seconds(mux);
    }
    info.totalSeconds = seconds(start);
    if (o.compare) {
      const diff = join(work,'check.json');
      await run('python3', [join(root,'tools/compare.py'),o.compare,movie,'--output',diff,'--max-pts-ms','0'],
                {accept:[0,1],log:false});
      info.comparison = JSON.parse(await readFile(diff, 'utf8'));
      info.comparison.candidate.file = basename(o.out);
      if (!info.comparison.passed) {
        console.warn('Rendered with differences. ' + info.comparison.errors.join('. '));
        process.exitCode = 1;
      }
    }
    // link fails atomically if another export claimed the same destination.
    // The temporary file is on the same volume and is unlinked in finally.
    await link(movie, o.out);
    if (o.report) await writeFile(o.report, JSON.stringify(info, null, 2) + '\n', {flag:'wx'});
    console.log(JSON.stringify({out:o.out, ...info, comparison:info.comparison?.passed}, null, 2));
  } finally {
    await rm(work, {recursive:true,force:true});
  }
}

main().catch(e => {console.error(e.stack ?? e); process.exitCode = 2;});
