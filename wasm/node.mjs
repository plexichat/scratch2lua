// Node helpers for loading a decompiled project directory into the wasm
// runtime's virtual filesystem.  Kept separate from s2l_wasm.mjs so the core
// module stays browser-compatible.

import fs from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO_STDLIB = path.resolve(HERE, '..', 'stdlib');

async function walk(dir, prefix, out) {
  const entries = await fs.readdir(dir, { withFileTypes: true });
  entries.sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
  for (const entry of entries) {
    const full = path.join(dir, entry.name);
    const rel = prefix ? `${prefix}/${entry.name}` : entry.name;
    if (entry.isDirectory()) {
      await walk(full, rel, out);
    } else if (entry.isFile()) {
      out.set(rel, new Uint8Array(await fs.readFile(full)));
    }
  }
}

/**
 * Read a decompiled project directory into a Map of relative path -> bytes.
 * If the directory has no stdlib/scratch.lua, the repository's stdlib/ is
 * merged in under stdlib/ (decompiled projects normally carry their own copy).
 */
export async function readProjectDir(dir, options = {}) {
  const files = new Map();
  await walk(path.resolve(dir), '', files);
  if (options.includeRepoStdlib !== false && !files.has('stdlib/scratch.lua')) {
    const stdlib = new Map();
    await walk(REPO_STDLIB, '', stdlib);
    for (const [name, data] of stdlib) {
      files.set(`stdlib/${name}`, data);
    }
  }
  return files;
}

export async function openProjectDir(engine, dir, options = {}) {
  const files = await readProjectDir(dir, options);
  return engine.openProject(files, options);
}
