// Build-time adapter for Remotion 4.0.532. Only change its timeline update.
// Keep the original delayRender handle open until React commits all layout effects.
module.exports = function syncFrame(source) {
  const start = source.indexOf('window.remotion_setFrame = (f, composition, attempt) => {');
  const end = source.indexOf('window.remotion_isPlayer = false;', start);
  if (start < 0 || end < 0) throw Error('Cannot identify Remotion timeline setter');
  const setter = source.slice(start,end);
  const update = /let asyncUpdate = true;\s*setFrame\(\(s\) => \{([\s\S]*?)\n\s*\}\);\s*if \(asyncUpdate\) \{\s*requestAnimationFrame\(\(\) => (\w+)\(id\)\);\s*\} else \{\s*\2\(id\);\s*\}/;
  if (!update.test(setter)) throw Error('Unsupported Remotion timeline implementation');
  const next = setter.replace(update, (_, body, resume) =>
    `fmFlushSync(() => setFrame((s) => {${body.replace('asyncUpdate = false;', '')}
    }));
    ${resume}(id);`);
  return "import {flushSync as fmFlushSync} from 'react-dom';\n" +
    source.slice(0,start)+next+source.slice(end)+"\nwindow.__fmSync = true;\n";
};
