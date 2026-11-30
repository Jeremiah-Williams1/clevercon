#!/usr/bin/env node
// Decide what a release run may publish. Read-only: it asks the registry and git, it never publishes.
//
//   MODE=staging RUN_NUMBER=<n> node ops/ci/release-plan.mjs
//   MODE=prod                   node ops/ci/release-plan.mjs
//
// package.json always holds the TARGET stable version (the one a person bumped to).
//   staging: a new target is published as <target>-next.<RUN_NUMBER> under dist-tag "next" (CI adds the suffix; never committed)
//   prod:    a new target is published as <target> under "latest", and only if a <target>-next.* is already on the
//            registry (it was pre-released). A git tag <name>-v<target> is created after the publish.
// A target that is already on the registry is skipped when the package's PUBLISHED INPUTS are unchanged since
// its tag, and is an error when they changed ("edited but not bumped"). Published inputs are the files that end up
// in the tarball or build it (src, README, package.json, tsconfig files, the MCP's build.mjs); tests and examples
// do not count, nor do *.test.ts files. The MCP bundles the SDK's source, so an SDK source change since the MCP's tag only WARNS.
// A missing baseline tag only warns and skips. Known limit: a dependency update in the root lockfile is not seen.
//
// REGISTRY=<url> points the lookups elsewhere (the rehearsal uses a local registry).
// Output: a table on stdout and in the job summary, and `plan=<json>` in $GITHUB_OUTPUT when it is set.
import { execFileSync } from 'node:child_process';
import { readFileSync, appendFileSync, realpathSync } from 'node:fs';
import { createRequire } from 'node:module';
import { join, dirname } from 'node:path';

const MODE = process.env.MODE;
const RUN_NUMBER = process.env.RUN_NUMBER || '';
const REGISTRY = process.env.REGISTRY || 'https://registry.npmjs.org/';
const PACKAGES = [
  // publish order: the SDK first, the MCP second
  {
    dir: 'packages/agent-sdk',
    tag: 'agent-sdk',
    inputs: ['src', 'README.md', 'package.json', 'tsconfig.json', 'tsconfig.build.json'],
    bundles: [],
  },
  {
    dir: 'packages/mcp',
    tag: 'mcp',
    inputs: ['src', 'README.md', 'package.json', 'tsconfig.json', 'tsconfig.build.json', 'build.mjs'],
    bundles: ['packages/agent-sdk/src'], // bundled into the MCP at build time
  },
];

if (!['staging', 'prod'].includes(MODE)) {
  console.error('MODE must be "staging" or "prod"');
  process.exit(2);
}
if (MODE === 'staging' && !/^[0-9]+$/.test(RUN_NUMBER)) {
  console.error('RUN_NUMBER (a plain number) is required in staging mode');
  process.exit(2);
}

// semver ships inside npm, so nothing needs installing. Look next to the real npm first, then in the global root.
function loadSemver() {
  const require = createRequire(import.meta.url);
  const candidates = [];
  try {
    const npmBin = realpathSync(execFileSync('which', ['npm'], { encoding: 'utf8' }).trim());
    candidates.push(join(dirname(npmBin), '..', 'node_modules', 'semver'));
  } catch {
    // no npm on PATH: fall through
  }
  try {
    const root = execFileSync('npm', ['root', '-g'], { encoding: 'utf8' }).trim();
    candidates.push(join(root, 'npm', 'node_modules', 'semver'));
  } catch {
    // ignore
  }
  for (const c of candidates) {
    try {
      return require(c);
    } catch {
      // try the next one
    }
  }
  throw new Error(`cannot find npm's bundled semver; tried:\n  ${candidates.join('\n  ')}`);
}
const semver = loadSemver();

function registryVersions(name) {
  try {
    const out = execFileSync('npm', ['view', name, 'versions', '--json', '--registry', REGISTRY], {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
    }).trim();
    const v = out ? JSON.parse(out) : [];
    return { ok: true, versions: Array.isArray(v) ? v : [v] };
  } catch (e) {
    const text = `${e.stderr || ''}${e.stdout || ''}`;
    if (text.includes('E404')) return { ok: true, versions: [] }; // never published
    return { ok: false, reason: text.split('\n')[0] || String(e.message) };
  }
}

function tagExists(tag) {
  return execFileSync('git', ['tag', '--list', tag], { encoding: 'utf8' }).trim() === tag;
}

// true when any of the given paths differs between the tag and HEAD
function changedSince(tag, paths) {
  try {
    execFileSync('git', ['diff', '--quiet', tag, 'HEAD', '--', ...paths, ':(exclude,glob)**/*.test.ts']);
    return false;
  } catch (e) {
    if (e.status === 1) return true;
    throw e;
  }
}

const errors = [];
const warnings = [];
const plan = [];

for (const p of PACKAGES) {
  const manifest = JSON.parse(readFileSync(join(p.dir, 'package.json'), 'utf8'));
  const { name, version: target } = manifest;
  const entry = { name, dir: p.dir, target, action: 'skip', version: '', npmTag: '', gitTag: '', reason: '' };
  plan.push(entry);

  if (!semver.valid(target)) {
    errors.push(`${name}: "${target}" is not a valid version`);
    entry.reason = 'invalid version';
    continue;
  }
  if (semver.prerelease(target)) {
    errors.push(`${name}@${target}: package.json must hold the stable target version; CI adds the -next.N suffix itself`);
    entry.reason = 'pre-release in package.json';
    continue;
  }
  const reg = registryVersions(name);
  if (!reg.ok) {
    errors.push(`${name}: registry lookup failed (${reg.reason})`);
    entry.reason = 'registry not reachable';
    continue;
  }
  const topStable = reg.versions.filter((v) => !semver.prerelease(v)).sort(semver.compare).pop();

  if (reg.versions.includes(target)) {
    const tag = `${p.tag}-v${target}`;
    if (!tagExists(tag)) {
      warnings.push(`${name}@${target}: no baseline tag ${tag}, so "edited but not bumped" cannot be checked; skipping`);
      entry.reason = `already published; no baseline tag ${tag}`;
    } else if (changedSince(tag, p.inputs.map((f) => join(p.dir, f)))) {
      errors.push(`${name}@${target}: files that are published changed in ${p.dir} since ${tag} but the version was not bumped; bump it in package.json`);
      entry.reason = `changed since ${tag}; bump the version`;
    } else {
      entry.reason = `already released, unchanged since ${tag}`;
      if (p.bundles.length && changedSince(tag, p.bundles)) {
        warnings.push(`${name}@${target}: ${p.bundles.join(', ')} changed since ${tag} and is bundled into this package; its users do not get the change until it is released again`);
        entry.reason += ' (bundled source changed: consider releasing)';
      }
    }
    continue;
  }

  if (topStable && semver.lt(target, topStable)) {
    errors.push(`${name}@${target}: lower than the highest stable version on the registry (${topStable})`);
    entry.reason = `lower than ${topStable}`;
    continue;
  }

  if (MODE === 'staging') {
    const pre = `${target}-next.${RUN_NUMBER}`;
    if (reg.versions.includes(pre)) {
      errors.push(`${name}@${pre} is already on the registry`);
      entry.reason = 'pre-release already published';
      continue;
    }
    Object.assign(entry, { action: 'publish', version: pre, npmTag: 'next', reason: 'new target, pre-release' });
  } else {
    if (!reg.versions.some((v) => v.startsWith(`${target}-next.`))) {
      errors.push(`${name}@${target}: no ${target}-next.* on the registry; release it through staging first`);
      entry.reason = 'never pre-released';
      continue;
    }
    Object.assign(entry, {
      action: 'publish',
      version: target,
      npmTag: 'latest',
      gitTag: `${p.tag}-v${target}`,
      reason: 'new target, stable',
    });
  }
}

const table = [
  `### Release plan (${MODE} mode, registry ${REGISTRY})`,
  '| package | target | action | version | dist-tag | git tag | note |',
  '|---|---|---|---|---|---|---|',
  ...plan.map((e) => `| ${e.name} | ${e.target} | ${e.action} | ${e.version || '-'} | ${e.npmTag || '-'} | ${e.gitTag || '-'} | ${e.reason} |`),
].join('\n');
console.log(table);
if (process.env.GITHUB_STEP_SUMMARY) appendFileSync(process.env.GITHUB_STEP_SUMMARY, `${table}\n`);
if (process.env.GITHUB_OUTPUT) appendFileSync(process.env.GITHUB_OUTPUT, `plan=${JSON.stringify(plan)}\n`);

for (const w of warnings) console.log(`::warning::${w}`);
for (const e of errors) console.log(`::error::${e}`);
process.exit(errors.length ? 1 : 0);
