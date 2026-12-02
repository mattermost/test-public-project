#!/usr/bin/env node
// The flows a Mobile v2 Maestro lane queues (e2e-test-stack-mobile-v2-maestro.yml), worked out before any server is
// created, by Test System IO dispatch-begin's own rules (test-system-io-dispatch-begin/src/maestro.ts on the branch
// the lane's actions come from): *.yml/*.yaml flow files under each path, less helper (_*) and picker (*_picker.yml)
// flows, flows whose `tags:` (block or inline list) share a tag with --exclude-tags, and flows matching an
// --exclude-paths glob. Keep it in step with that file.
//
// Usage: maestro-select-flows.mjs --maestro-dir DIR [--exclude-tags a,b] [--exclude-paths "glob ..."]
//          [--drop-excluded-files] PATH...
//   Each PATH is relative to DIR: a flow directory, walked recursively, or one flow file. Prints the queue, one flow
//   per line, relative to DIR. Fails when a PATH is missing, a flow file PATH would not be queued (with the reason), or
//   the queue is empty, so the lane is refused before begin finds nothing to run. With --drop-excluded-files, a flow
//   file PATH that would not be queued is left out, as begin leaves it out, and only an empty queue fails: for
//   exclusions the lane adds after the caller's PATHs were checked.

import fs from 'node:fs';
import path from 'node:path';

const FLOW_RE = /\.ya?ml$/;
const HELPER_RE = /^_/;
const PICKER_RE = /_picker\.ya?ml$/;

function fail(message) {
  console.error(`::error::${message}`);
  process.exit(1);
}

function parseArgs(argv) {
  const opts = { maestroDir: '', excludeTags: [], excludePaths: [], dropExcludedFiles: false, paths: [] };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    const value = () => {
      if (i + 1 >= argv.length) fail(`${arg} needs a value`);
      return argv[++i];
    };
    if (arg === '--maestro-dir') opts.maestroDir = value();
    else if (arg === '--exclude-tags')
      opts.excludeTags = value()
        .split(',')
        .map((t) => t.trim())
        .filter(Boolean);
    else if (arg === '--exclude-paths') opts.excludePaths = value().split(/\s+/).filter(Boolean);
    else if (arg === '--drop-excluded-files') opts.dropExcludedFiles = true;
    else if (arg.startsWith('--')) fail(`unknown option ${arg}`);
    else opts.paths.push(arg);
  }
  if (!opts.maestroDir) fail('--maestro-dir is required');
  if (opts.paths.length === 0) fail('at least one flow path is required');
  return opts;
}

// dispatch-begin's globToRegExp: `**` any number of path segments (`**/` also none), `*` anything but `/`, `?` one
// character but `/`.
function globToRegExp(glob) {
  let re = '';
  for (let i = 0; i < glob.length; i++) {
    const ch = glob[i];
    if (ch === '*' && glob[i + 1] === '*') {
      if (glob[i + 2] === '/') {
        re += '(?:.*/)?';
        i += 2;
      } else {
        re += '.*';
        i += 1;
      }
    } else if (ch === '*') {
      re += '[^/]*';
    } else if (ch === '?') {
      re += '[^/]';
    } else {
      re += ch.replace(/[.+^${}()|[\]\\]/g, '\\$&');
    }
  }
  return new RegExp(`^${re}$`);
}

// dispatch-begin's parseMaestroFlowTags.
function parseFlowTags(text) {
  const inline = /^tags:\s*\[([^\]]*)\]\s*$/m.exec(text);
  if (inline) {
    return [...inline[1].matchAll(/['"]?([^,'"\s]+)['"]?/g)].map((m) => m[1]).filter((s) => s.length > 0);
  }
  const block = /^tags:[ \t]*\n((?:[ \t]+-[ \t]*.+\n?)+)/m.exec(text);
  if (!block) return [];
  return [...block[1].matchAll(/^[ \t]+-[ \t]*['"]?([^'"\n]+?)['"]?[ \t]*$/gm)].map((m) => m[1].trim());
}

// Why dispatch-begin would drop this flow file, or "" when it queues it.
function dropReason(absPath, rel, opts, excluded) {
  const base = path.basename(absPath);
  if (HELPER_RE.test(base)) return 'is a helper flow (its name starts with _), which flows run through runFlow';
  if (PICKER_RE.test(base)) return 'is a picker flow (*_picker.yml), which flows run through runFlow';
  if (opts.excludeTags.length > 0) {
    const tags = parseFlowTags(fs.readFileSync(absPath, 'utf8'));
    const hit = tags.find((t) => opts.excludeTags.includes(t));
    if (hit) return `has the excluded tag ${hit}`;
  }
  const glob = opts.excludePaths.find((_, i) => excluded[i].test(rel));
  if (glob) return `matches the excluded path ${glob}`;
  return '';
}

function walk(dir, maestroDir, opts, excluded, out) {
  for (const ent of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, ent.name);
    if (ent.isDirectory()) {
      walk(full, maestroDir, opts, excluded, out);
    } else if (ent.isFile() && FLOW_RE.test(ent.name)) {
      const rel = path.relative(maestroDir, full).split(path.sep).join('/');
      if (!dropReason(full, rel, opts, excluded)) out.add(rel);
    }
  }
}

function main() {
  const opts = parseArgs(process.argv.slice(2));
  const excluded = opts.excludePaths.map(globToRegExp);
  const out = new Set();
  for (const p of opts.paths) {
    const target = path.join(opts.maestroDir, p);
    let stat;
    try {
      stat = fs.statSync(target);
    } catch {
      fail(`${target} is neither a flow directory nor a flow file at the commit under test`);
    }
    if (stat.isFile()) {
      if (!FLOW_RE.test(target)) fail(`${target} is a file but not a *.yml or *.yaml flow`);
      const rel = path.relative(opts.maestroDir, target).split(path.sep).join('/');
      const reason = dropReason(target, rel, opts, excluded);
      if (!reason) out.add(rel);
      else if (opts.dropExcludedFiles) console.error(`==> Leaving out ${rel}: it ${reason}`);
      else fail(`${target} ${reason}, so the lane does not run it`);
    } else if (stat.isDirectory()) {
      walk(target, opts.maestroDir, opts, excluded, out);
    } else {
      fail(`${target} is neither a flow directory nor a flow file at the commit under test`);
    }
  }
  if (out.size === 0) fail(`the lane would run no flow under ${opts.paths.join(' ')}: every one is excluded`);
  for (const flow of [...out].sort()) console.log(flow);
}

main();
