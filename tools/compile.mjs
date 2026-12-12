// Narrow, fail-closed compiler for numeric Remotion animations. It never
// executes project code. React still builds the actual tree at text changes.
import { readFileSync, existsSync, writeFileSync } from 'node:fs';
import { resolve, dirname, join } from 'node:path';
import { createHash } from 'node:crypto';

function check(ok, reason = 'unsupported syntax') {
  if (!ok) throw Error(reason);
}
const math = new Set(['abs', 'min', 'max', 'floor', 'ceil', 'round', 'sin', 'cos']);
const binary = {
  '+': (x, y) => x + y,
  '-': (x, y) => x - y,
  '*': (x, y) => x * y,
  '/': (x, y) => x / y,
  '%': (x, y) => x % y,
  '**': (x, y) => x ** y,
};
const isNumber = (x) => typeof x === 'number' || Array.isArray(x);
const literal = (x) => ['string', 'number', 'boolean'].includes(typeof x);
const dimensions = new Set(['left', 'top', 'width', 'height']);

export function compileProject(ts, entry) {
  const modules = new Map();
  function load(file) {
    if (modules.has(file)) return modules.get(file);
    const ast = ts.createSourceFile(file, readFileSync(file, 'utf8'), ts.ScriptTarget.Latest, true);
    check(!ast.parseDiagnostics.length, 'syntax error');
    const mod = { file, ast, imports: new Map(), defs: new Map() };
    modules.set(file, mod);
    for (const stmt of ast.statements) {
      if (ts.isImportDeclaration(stmt)) {
        const names = stmt.importClause?.namedBindings;
        if (names && ts.isNamedImports(names))
          for (const e of names.elements) {
            mod.imports.set(e.name.text, {
              path: stmt.moduleSpecifier.text,
              name: (e.propertyName ?? e.name).text,
            });
          }
      }
      if (ts.isVariableStatement(stmt) && stmt.declarationList.flags & ts.NodeFlags.Const) {
        for (const d of stmt.declarationList.declarations)
          if (ts.isIdentifier(d.name)) mod.defs.set(d.name.text, d.initializer);
      }
    }
    return mod;
  }
  function local(mod, name) {
    check(name && typeof name === 'string');
    if (mod.defs.has(name)) return [mod, mod.defs.get(name)];
    const item = mod.imports.get(name);
    check(item?.path.startsWith('.'), 'expected local import');
    const path = resolve(dirname(mod.file), item.path);
    const file = ['', '.tsx', '.ts', '.jsx', '.js']
      .map((ext) => path + ext)
      .find((f) => existsSync(f) && /\.[jt]sx?$/.test(f));
    check(file, 'unresolved module');
    const source = load(file);
    check(source.defs.has(item.name), 'unresolved export');
    return [source, source.defs.get(item.name)];
  }
  const isRemotion = (mod, name) =>
    mod.imports.get(name)?.path === 'remotion' && mod.imports.get(name).name === name;
  function unwrap(n) {
    check(n);
    while (ts.isParenthesizedExpression(n)) n = n.expression;
    return n;
  }
  function attrs(node) {
    const result = Object.create(null);
    for (const a of node.attributes.properties) {
      check(ts.isJsxAttribute(a) && !(a.name.text in result));
      const init = a.initializer;
      result[a.name.text] = !init ? true : ts.isJsxExpression(init) ? init.expression : init;
    }
    return result;
  }
  function fields(n) {
    const obj = Object.create(null);
    check(n && ts.isObjectLiteralExpression(n));
    for (const p of n.properties) {
      check(ts.isPropertyAssignment(p) || ts.isShorthandPropertyAssignment(p));
      check(ts.isIdentifier(p.name) || ts.isStringLiteral(p.name));
      check(!(p.name.text in obj));
      obj[p.name.text] = ts.isShorthandPropertyAssignment(p) ? p.name : p.initializer;
    }
    return obj;
  }
  function compile(mod, fn) {
    const env = new Map(),
      rem = (name) => isRemotion(mod, name) && !env.has(name);
    const nodes = [],
      tracks = [],
      guards = [],
      expressions = [];
    // A local expression can be referenced twice at every level. Bound its
    // expanded size before serializing the resulting tree into the manifest.
    let remaining = 32768;
    function measure(expr, depth = 0) {
      check(--remaining >= 0 && depth < 48, 'animation plan too large');
      if (Array.isArray(expr)) for (const part of expr) measure(part, depth + 1);
    }
    const add = (ir) => {
      check(expressions.length < 256);
      measure(ir);
      expressions.push(ir);
      return expressions.length - 1;
    };
    check(
      ts.isArrowFunction(fn) && !fn.parameters.length && !fn.modifiers,
      'component takes props or is async',
    );
    check(!mod.defs.has('Math') && !mod.imports.has('Math'));
    let budget = 10000;
    function val(raw) {
      check(--budget > 0, 'expression too large');
      const n = unwrap(raw);
      if (ts.isNumericLiteral(n)) return Number(n.text);
      if (ts.isStringLiteral(n) || ts.isNoSubstitutionTemplateLiteral(n)) return n.text;
      if (n.kind === ts.SyntaxKind.TrueKeyword) return true;
      if (n.kind === ts.SyntaxKind.FalseKeyword) return false;
      if (ts.isIdentifier(n)) {
        if (env.has(n.text)) return env.get(n.text);
        const [where, init] = local(mod, n.text);
        if (ts.isArrayLiteralExpression(init) && where === mod) {
          check(init.elements.every((e) => ts.isStringLiteral(e) || ts.isNumericLiteral(e)));
          return { items: init.elements.map(val) };
        }
        if (where === mod && (ts.isStringLiteral(init) || ts.isNumericLiteral(init))) return val(init);
        if (
          ts.isPropertyAccessExpression(init) &&
          init.name.text === 'fontFamily' &&
          ts.isCallExpression(init.expression) &&
          where.imports
            .get(init.expression.expression.getText())
            ?.path.startsWith('@remotion/google-fonts/')
        )
          return { font: true };
        throw Error('nonconstant identifier ' + n.text);
      }
      if (ts.isArrayLiteralExpression(n)) return { items: n.elements.map(val) };
      if (ts.isPropertyAccessExpression(n) && n.name.text === 'length') {
        const a = val(n.expression);
        check(a.items);
        return a.items.length;
      }
      if (ts.isElementAccessExpression(n)) {
        const a = val(n.expression),
          index = val(n.argumentExpression);
        check(a.items && a.items.every(literal) && isNumber(index));
        if (typeof index === 'number') {
          check(literal(a.items[index]));
          return a.items[index];
        }
        return { textIndex: index };
      }
      if (ts.isBinaryExpression(n)) {
        const op = n.operatorToken.getText(),
          a = val(n.left),
          b = val(n.right);
        check(Object.hasOwn(binary, op) && isNumber(a) && isNumber(b));
        if (typeof a === 'number' && typeof b === 'number') {
          const result = binary[op](a, b);
          check(Number.isFinite(result));
          return result;
        }
        return [op, a, b];
      }
      if (ts.isPrefixUnaryExpression(n) && n.operator === ts.SyntaxKind.MinusToken) {
        const a = val(n.operand);
        check(isNumber(a));
        return typeof a === 'number' ? -a : ['neg', a];
      }
      if (ts.isCallExpression(n)) {
        const name = n.expression.getText(),
          args = n.arguments;
        if (name === 'useCurrentFrame' && rem(name) && !args.length) return ['frame'];
        if (name.startsWith('Math.') && !env.has('Math') && math.has(name.slice(5))) {
          const values = args.map(val);
          check(values.every(isNumber));
          return [name.slice(5), ...values];
        }
        if (name === 'interpolate' && rem(name)) {
          check(args.length === 3 || args.length === 4);
          const input = val(args[0]),
            x = val(args[1]).items,
            y = val(args[2]).items;
          check(isNumber(input) && x && y && [...x, ...y].every(Number.isFinite));
          const opts = args[3] ? fields(args[3]) : {};
          check(
            Object.keys(opts).every((k) =>
              ['extrapolateLeft', 'extrapolateRight', 'easing'].includes(k),
            ),
          );
          const left = opts.extrapolateLeft ? val(opts.extrapolateLeft) : 'extend';
          const right = opts.extrapolateRight ? val(opts.extrapolateRight) : 'extend';
          const easing = opts.easing?.getText() ?? 'Easing.linear';
          if (opts.easing) check(rem('Easing'));
          const choices = {
            'Easing.linear': 'linear',
            'Easing.quad': 'quad',
            'Easing.cubic': 'cubic',
            'Easing.inOut(Easing.quad)': 'inOutQuad',
          };
          check(Object.hasOwn(choices, easing));
          return ['interpolate', input, x, y, left, right, choices[easing]];
        }
        if (name === 'spring' && rem(name) && args.length === 1) {
          const opts = fields(args[0]),
            config = {};
          check(Object.keys(opts).every((k) => ['frame', 'fps', 'config'].includes(k)));
          for (const [k, v] of Object.entries(opts.config ? fields(opts.config) : {})) {
            check(['damping', 'mass', 'stiffness', 'overshootClamping'].includes(k));
            const x = val(v);
            check(literal(x));
            config[k] = x;
          }
          return ['spring', val(opts.frame), val(opts.fps), config];
        }
      }
      throw Error('unsupported expression ' + n.getText().slice(0, 60));
    }
    function bind(name, value) {
      check(!env.has(name) && !mod.imports.has(name) && !mod.defs.has(name) && name !== 'Math');
      env.set(name, value);
    }
    function styles(node, style) {
      for (const [name, e] of Object.entries(fields(style))) {
        let expr,
          prefix = '',
          suffix = '',
          percent = false;
        if (ts.isTemplateExpression(e)) {
          check(e.templateSpans.length === 1);
          prefix = e.head.text;
          suffix = e.templateSpans[0].literal.text;
          expr = val(e.templateSpans[0].expression);
          if (name === 'transform') {
            check(
              (['translateX(', 'translateY('].includes(prefix) && suffix === 'px)') ||
                (prefix === 'rotate(' && suffix === 'deg)') ||
                (prefix === 'scale(' && suffix === ')'),
            );
          } else {
            check(dimensions.has(name) && prefix === '' && ['px', '%'].includes(suffix));
            percent = suffix === '%';
          }
        } else {
          expr = val(e);
          if (literal(expr) || (name === 'fontFamily' && expr.font)) continue;
          check(name === 'opacity' || dimensions.has(name), 'unsupported dynamic style ' + name);
        }
        check(isNumber(expr));
        tracks.push({ node, name, expr: add(expr), prefix, suffix, percent });
      }
    }
    function walk(raw, parent, clock) {
      const n = unwrap(raw);
      if (ts.isJsxText(n)) return;
      if (ts.isJsxExpression(n)) {
        if (!n.expression) return;
        const e = unwrap(n.expression);
        if (
          ts.isCallExpression(e) &&
          ts.isPropertyAccessExpression(e.expression) &&
          e.expression.name.text === 'map'
        ) {
          const list = val(e.expression.expression).items,
            cb = e.arguments[0];
          check(
            list &&
              list.length <= 64 &&
              list.every(literal) &&
              e.arguments.length === 1 &&
              ts.isArrowFunction(cb) &&
              cb.parameters.length === 1 &&
              ts.isIdentifier(cb.parameters[0].name),
          );
          const name = cb.parameters[0].name.text;
          for (const item of list) {
            bind(name, item);
            walk(cb.body, parent, clock);
            env.delete(name);
          }
          return;
        }
        const text = val(e);
        if (literal(text)) return;
        const expr = text.textIndex ?? text;
        check(isNumber(expr));
        guards.push(add(expr));
        return;
      }
      if (ts.isJsxFragment(n)) {
        for (const c of n.children) walk(c, parent, clock);
        return;
      }
      const tag = ts.isJsxElement(n) ? n.openingElement : n;
      check(ts.isJsxOpeningElement(tag) || ts.isJsxSelfClosingElement(tag));
      const name = tag.tagName.getText(),
        props = attrs(tag),
        children = n.children ?? [];
      check(
        name === 'div' ||
          (rem(name) && ['AbsoluteFill', 'OffthreadVideo', 'Loop', 'Sequence'].includes(name)),
        'unsupported element ' + name,
      );
      const video = name === 'OffthreadVideo';
      check(nodes.length < 1024);
      const node = nodes.push({ tag: video ? 'img' : 'div', parent }) - 1;
      for (const attr of Object.keys(props)) {
        if (attr === 'style') {
          styles(node, props.style);
          continue;
        }
        if (attr === 'key') {
          check(literal(val(props.key)));
          continue;
        }
        check(
          (video && ['src', 'muted'].includes(attr)) ||
            (name === 'Loop' && attr === 'durationInFrames') ||
            (name === 'Sequence' && ['from', 'durationInFrames'].includes(attr)),
          'unsupported prop ' + attr,
        );
      }
      if (name === 'Sequence') {
        const start = props.from ? val(props.from) : 0,
          duration = val(props.durationInFrames);
        check(
          clock[0] === 'frame' &&
            parent >= 0 &&
            Number.isSafeInteger(start) &&
            Number.isSafeInteger(duration) &&
            duration > 0 &&
            Number.isSafeInteger(start + duration),
        );
        nodes[node].active = add(['window', start, duration]);
        guards.push(nodes[node].active);
        clock = ['-', clock, start];
      }
      if (name === 'Loop') {
        const duration = val(props.durationInFrames);
        check(Number.isSafeInteger(duration) && duration > 0 && clock[0] === 'frame');
        clock = ['%', clock, duration];
      }
      if (video) {
        const src = props.src;
        check(
          ts.isCallExpression(src) &&
            src.expression.getText() === 'staticFile' &&
            rem('staticFile') &&
            src.arguments.length === 1 &&
            ts.isStringLiteral(src.arguments[0]) &&
            !children.length,
        );
        check(!props.muted || props.muted === true || val(props.muted) === true);
        tracks.push({
          node,
          name: 'time',
          expr: add(['/', ['*', clock, ['/', 1000, ['fps']]], 1000]),
          prefix: '',
          suffix: '',
          percent: false,
        });
      }
      for (const c of children) walk(c, node, clock);
    }
    let body = fn.body;
    if (ts.isBlock(body)) {
      const stmts = body.statements;
      check(stmts.length && ts.isReturnStatement(stmts.at(-1)));
      for (const stmt of stmts.slice(0, -1)) {
        check(
          ts.isVariableStatement(stmt) && stmt.declarationList.flags & ts.NodeFlags.Const,
          'imperative code',
        );
        for (const decl of stmt.declarationList.declarations) {
          if (ts.isIdentifier(decl.name)) bind(decl.name.text, val(decl.initializer));
          else {
            const call = decl.initializer;
            check(
              ts.isObjectBindingPattern(decl.name) &&
                ts.isCallExpression(call) &&
                !call.arguments.length &&
                call.expression.getText() === 'useVideoConfig' &&
                rem('useVideoConfig'),
            );
            for (const element of decl.name.elements) {
              const k = element.name.text;
              check(
                !element.propertyName && !element.initializer && ['fps', 'durationInFrames'].includes(k),
              );
              bind(k, [k === 'fps' ? 'fps' : 'duration']);
            }
          }
        }
      }
      body = stmts.at(-1).expression;
    }
    walk(body, -1, ['frame']);
    check(nodes.length && tracks.length && tracks.length <= 128, 'no supported numeric animation');
    return { nodes, tracks, guards, expressions };
  }
  const main = load(entry);
  const calls = main.ast.statements.filter(
    (s) =>
      ts.isExpressionStatement(s) &&
      ts.isCallExpression(s.expression) &&
      s.expression.expression.getText() === 'registerRoot',
  );
  check(calls.length === 1 && isRemotion(main, 'registerRoot'), 'unrecognized entry');
  const [root, fn] = local(main, calls[0].expression.arguments[0]?.text);
  check(
    ts.isArrowFunction(fn) && !fn.parameters.length && isRemotion(root, 'Composition'),
    'unrecognized root',
  );
  const plans = Object.create(null),
    failures = Object.create(null);
  function visit(raw) {
    const node = unwrap(raw);
    if (ts.isJsxText(node) || (ts.isJsxExpression(node) && !node.expression)) return;
    if (ts.isJsxFragment(node)) {
      for (const c of node.children) visit(c);
      return;
    }
    check(
      ts.isJsxSelfClosingElement(node) && node.tagName.getText() === 'Composition',
      'conditional root',
    );
    const props = attrs(node);
    check(ts.isStringLiteral(props.id), 'computed composition id');
    const id = props.id.text;
    check(!(id in plans) && !(id in failures));
    try {
      check(
        Object.keys(props).every((k) =>
          ['id', 'width', 'height', 'component', 'fps', 'durationInFrames'].includes(k),
        ),
      );
      check(ts.isIdentifier(props.component));
      plans[id] = compile(...local(root, props.component.text));
    } catch (error) {
      failures[id] = error.message;
    }
  }
  visit(fn.body);
  return { plans, failures };
}

export function writePlans(require, entry, bundle) {
  try {
    const ts = require('typescript');
    const { plans, failures } = compileProject(ts, entry);
    const digest = createHash('sha256')
      .update(readFileSync(join(bundle, 'bundle.js')))
      .digest('hex');
    writeFileSync(join(bundle, 'fastmotion.json'), JSON.stringify({ version: 1, digest, plans }));
    console.error('Native animation plans:', Object.keys(plans).join(', ') || 'none');
    if (process.env.FASTMOTION_DEBUG) console.error(failures);
  } catch (e) {
    console.error('Using React for all frames:', e.message);
  }
}
