import {writePlans} from './compile.mjs';
import {createRequire} from 'node:module';
import {existsSync} from 'node:fs';
import {mkdir, mkdtemp, rename, rm} from 'node:fs/promises';
import {resolve, dirname} from 'node:path';
import {fileURLToPath} from 'node:url';

if (process.argv.length !== 5) {
  console.error('Usage: node tools/bundle.mjs PROJECT ENTRY_RELATIVE_TO_PROJECT NEW_DIRECTORY');
  process.exit(2);
}
const project = resolve(process.argv[2]);
const entryPoint = resolve(project, process.argv[3]);
const destination = resolve(process.argv[4]);
const shim = fileURLToPath(new URL('../.work/reference/js/dist/react-dom.cjs', import.meta.url));
if (existsSync(destination)) throw Error('Choose a new directory for the bundle');
if (!existsSync(shim)) throw Error('Run ./build.sh first');
const require = createRequire(resolve(project, 'package.json'));
const {bundle} = require('@remotion/bundler');
await mkdir(dirname(destination), {recursive: true});
const temp = await mkdtemp(destination + '.tmp-');
try {
  await bundle({
    rootDir: project, entryPoint, outDir: temp, enableCaching: true,
    ...(existsSync(resolve(project, 'public'))
      ? {publicDir: resolve(project, 'public'), symlinkPublicDir: true}
      : {publicDir: null}),
    webpackOverride(config) {
      const alias = {...config.resolve?.alias, 'react-dom$': shim, 'react-dom/client$': shim};
      return {...config, resolve: {...config.resolve, alias}};
    },
  });
  writePlans(require, entryPoint, temp);
  await rename(temp, destination);
  console.log(destination);
} finally {
  await rm(temp, {force: true, recursive: true});
}
