/*
 * Project metadata and file loading for the browser host.
 *
 * The decompiled project directory holds project.lua (plus stage.lua and
 * sprites/*.lua when the decompiler split targets into modules), main.lua,
 * assets/ and stdlib/. The native host reads target/costume metadata from
 * project.lua with a small Lua-subset tokenizer (src/host/host_project.c);
 * this module is the same reader in JavaScript so the browser renderer binds
 * targets and costumes exactly the way the native host does.
 */

const LT_EOF = 0;
const LT_IDENT = 1;
const LT_NUMBER = 2;
const LT_STRING = 3;
const LT_PUNCT = 4;

function isAlpha(ch) {
    return (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch === '_';
}

function isDigit(ch) {
    return ch >= '0' && ch <= '9';
}

function isAlnum(ch) {
    return isAlpha(ch) || isDigit(ch);
}

function isHex(ch) {
    return isDigit(ch) || (ch >= 'a' && ch <= 'f') || (ch >= 'A' && ch <= 'F');
}

class LuaCursor {
    constructor(text) {
        this.text = text;
        this.pos = 0;
        this.end = text.length;
    }

    peek() {
        const text = this.text;
        const end = this.end;
        let p = this.pos;
        while (p < end) {
            const ch = text[p];
            if (ch === ' ' || ch === '\t' || ch === '\r' || ch === '\n') {
                p++;
                continue;
            }
            if (ch === '-' && p + 1 < end && text[p + 1] === '-') {
                p += 2;
                if (p + 1 < end && text[p] === '[' && text[p + 1] === '[') {
                    p += 2;
                    while (p + 1 < end && !(text[p] === ']' && text[p + 1] === ']')) {
                        p++;
                    }
                    p += 2;
                    continue;
                }
                while (p < end && text[p] !== '\n') {
                    p++;
                }
                continue;
            }
            break;
        }
        const tok = { kind: LT_EOF, start: p, end: p, next: p, number: 0 };
        if (p >= end) {
            return tok;
        }
        const ch = text[p];
        if (isAlpha(ch)) {
            while (p < end && isAlnum(text[p])) {
                p++;
            }
            tok.kind = LT_IDENT;
        } else if (isDigit(ch) ||
                   (ch === '.' && p + 1 < end && isDigit(text[p + 1])) ||
                   (ch === '-' && p + 1 < end &&
                    (isDigit(text[p + 1]) ||
                     (text[p + 1] === '.' && p + 2 < end && isDigit(text[p + 2]))))) {
            if (text[p] === '0' && p + 1 < end && (text[p + 1] === 'x' || text[p + 1] === 'X')) {
                p += 2;
                while (p < end && isHex(text[p])) {
                    p++;
                }
            } else {
                if (text[p] === '-') {
                    p++;
                }
                while (p < end) {
                    if (isDigit(text[p]) || text[p] === '.') {
                        p++;
                    } else if ((text[p] === 'e' || text[p] === 'E') && p + 1 < end) {
                        p++;
                        if (p < end && (text[p] === '+' || text[p] === '-')) {
                            p++;
                        }
                    } else {
                        break;
                    }
                }
            }
            tok.number = Number(text.slice(tok.start, p));
            tok.kind = LT_NUMBER;
        } else if (ch === '"' || ch === "'") {
            const quote = ch;
            p++;
            while (p < end) {
                if (text[p] === '\\' && p + 1 < end) {
                    p += 2;
                    continue;
                }
                if (text[p] === quote) {
                    p++;
                    break;
                }
                p++;
            }
            tok.kind = LT_STRING;
            tok.start = tok.start + 1;
            tok.end = p - 1;
            tok.next = p;
            return tok;
        } else if (p + 1 < end && text[p] === '[' && (text[p + 1] === '[' || text[p + 1] === '=')) {
            p += 2;
            while (p < end) {
                if (text[p] === ']' && p + 1 < end && text[p + 1] === ']') {
                    p += 2;
                    break;
                }
                p++;
            }
            tok.kind = LT_STRING;
            tok.start = tok.start + 2;
            tok.end = p - 2;
            tok.next = p;
            return tok;
        } else {
            p++;
            tok.kind = LT_PUNCT;
        }
        tok.end = p;
        tok.next = p;
        return tok;
    }

    advance() {
        const tok = this.peek();
        if (tok.kind !== LT_EOF) {
            this.pos = tok.next;
            return tok;
        }
        return null;
    }
}

function tokText(text, tok) {
    return text.slice(tok.start, tok.end);
}

function tokIs(text, tok, punct) {
    return tok.kind === LT_PUNCT && tokText(text, tok) === punct;
}

function tokIsWord(text, tok, word) {
    return tok.kind === LT_IDENT && tokText(text, tok) === word;
}

function tokString(text, tok) {
    const raw = text.slice(tok.start, tok.end);
    let out = '';
    for (let i = 0; i < raw.length; i++) {
        if (raw[i] === '\\' && i + 1 < raw.length) {
            i++;
            const c = raw[i];
            if (c === 'n') out += '\n';
            else if (c === 't') out += '\t';
            else if (c === 'r') out += '\r';
            else out += c;
        } else {
            out += raw[i];
        }
    }
    return out;
}

function skipTable(cursor) {
    let depth = 0;
    let tok;
    while ((tok = cursor.advance()) !== null) {
        if (tokIs(cursor.text, tok, '{')) {
            depth++;
        } else if (tokIs(cursor.text, tok, '}')) {
            depth--;
            if (depth <= 0) {
                return;
            }
        }
    }
}

function skipValue(cursor) {
    const text = cursor.text;
    let tok = cursor.peek();
    if (tok.kind === LT_EOF) {
        return;
    }
    if (tokIs(text, tok, '{')) {
        cursor.advance();
        let depth = 1;
        while (depth > 0 && (tok = cursor.advance()) !== null) {
            if (tokIs(text, tok, '{')) depth++;
            else if (tokIs(text, tok, '}')) depth--;
        }
        return;
    }
    let depth = 0;
    while ((tok = cursor.advance()) !== null) {
        if (tokIs(text, tok, '{') || tokIs(text, tok, '(') || tokIs(text, tok, '[')) {
            depth++;
        } else if (tokIs(text, tok, '}')) {
            if (depth === 0) {
                cursor.pos = tok.start;
                return;
            }
            depth--;
        } else if (tokIs(text, tok, ')') || tokIs(text, tok, ']')) {
            if (depth > 0) depth--;
        } else if (tokIs(text, tok, ',') && depth === 0) {
            return;
        }
    }
}

function readCostume(cursor) {
    const text = cursor.text;
    const slot = { name: '', asset: '', resolution: 1, cx: 0, cy: 0, w: 0, h: 0 };
    let depth = 1;
    let tok;
    while (depth > 0 && (tok = cursor.advance()) !== null) {
        if (tokIs(text, tok, '{')) {
            depth++;
            continue;
        }
        if (tokIs(text, tok, '}')) {
            depth--;
            if (depth === 0) break;
            continue;
        }
        if (tok.kind !== LT_IDENT) continue;
        const key = tokText(text, tok);
        const eq = cursor.peek();
        if (!tokIs(text, eq, '=')) continue;
        cursor.advance();
        const value = cursor.peek();
        if (value.kind === LT_EOF) break;
        if (key === 'name' && value.kind === LT_STRING) {
            cursor.advance();
            slot.name = tokString(text, value);
        } else if (key === 'asset' && value.kind === LT_STRING) {
            cursor.advance();
            slot.asset = tokString(text, value);
        } else if (key === 'resolution' && value.kind === LT_NUMBER) {
            cursor.advance();
            slot.resolution = Math.trunc(value.number + 0.5);
        } else if (key === 'cx' && value.kind === LT_NUMBER) {
            cursor.advance();
            slot.cx = value.number;
        } else if (key === 'cy' && value.kind === LT_NUMBER) {
            cursor.advance();
            slot.cy = value.number;
        } else if (key === 'w' && value.kind === LT_NUMBER) {
            cursor.advance();
            slot.w = value.number;
        } else if (key === 'h' && value.kind === LT_NUMBER) {
            cursor.advance();
            slot.h = value.number;
        } else {
            skipValue(cursor);
        }
    }
    if (slot.resolution <= 0) slot.resolution = 1;
    return slot.name !== '' ? slot : null;
}

function readSound(cursor) {
    const text = cursor.text;
    const slot = { name: '', asset: '', rate: 48000, sampleCount: 0, duration: 0 };
    let rate = 48000;
    let samples = 0;
    let duration = -1;
    let depth = 1;
    let tok;
    while (depth > 0 && (tok = cursor.advance()) !== null) {
        if (tokIs(text, tok, '{')) {
            depth++;
            continue;
        }
        if (tokIs(text, tok, '}')) {
            depth--;
            if (depth === 0) break;
            continue;
        }
        if (tok.kind !== LT_IDENT) continue;
        const key = tokText(text, tok);
        const eq = cursor.peek();
        if (!tokIs(text, eq, '=')) continue;
        cursor.advance();
        const value = cursor.peek();
        if (value.kind === LT_EOF) break;
        if (key === 'name' && value.kind === LT_STRING) {
            cursor.advance();
            slot.name = tokString(text, value);
        } else if (key === 'asset' && value.kind === LT_STRING) {
            cursor.advance();
            slot.asset = tokString(text, value);
        } else if (key === 'rate' && value.kind === LT_NUMBER) {
            cursor.advance();
            rate = value.number;
        } else if ((key === 'samples' || key === 'sample_count') && value.kind === LT_NUMBER) {
            cursor.advance();
            samples = Math.trunc(value.number);
        } else if (key === 'duration' && value.kind === LT_NUMBER) {
            cursor.advance();
            duration = value.number;
        } else {
            skipValue(cursor);
        }
    }
    slot.rate = rate > 0 ? rate : 48000;
    slot.sampleCount = samples;
    slot.duration = duration > 0 ? duration : samples / slot.rate;
    return slot.name !== '' ? slot : null;
}

function readCostumeList(cursor, target) {
    const text = cursor.text;
    let depth = 1;
    let tok;
    while (depth > 0 && (tok = cursor.advance()) !== null) {
        if (tokIs(text, tok, '{')) {
            const slot = readCostume(cursor);
            if (slot !== null) target.costumes.push(slot);
        } else if (tokIs(text, tok, '}')) {
            depth--;
        }
    }
}

function readSoundList(cursor, target) {
    const text = cursor.text;
    let depth = 1;
    let tok;
    while (depth > 0 && (tok = cursor.advance()) !== null) {
        if (tokIs(text, tok, '{')) {
            const slot = readSound(cursor);
            if (slot !== null) target.sounds.push(slot);
        } else if (tokIs(text, tok, '}')) {
            depth--;
        }
    }
}

function readTarget(cursor, isStage) {
    const text = cursor.text;
    const target = {
        name: '',
        isStage: !!isStage,
        layer: 0,
        visible: true,
        x: 0,
        y: 0,
        direction: 90,
        size: 100,
        rotationStyle: 0,
        currentCostume: 0,
        volume: 100,
        costumes: [],
        sounds: [],
    };
    let depth = 1;
    let tok;
    while (depth > 0 && (tok = cursor.advance()) !== null) {
        if (tokIs(text, tok, '{')) {
            depth++;
            continue;
        }
        if (tokIs(text, tok, '}')) {
            depth--;
            if (depth === 0) break;
            continue;
        }
        if (tok.kind !== LT_IDENT) continue;
        const key = tokText(text, tok);
        const eq = cursor.peek();
        if (eq.kind === LT_EOF) break;
        if (tokIs(text, eq, '[')) {
            skipValue(cursor);
            continue;
        }
        if (!tokIs(text, eq, '=')) continue;
        cursor.advance();
        const value = cursor.peek();
        if (value.kind === LT_EOF) break;
        if (key === 'name' && value.kind === LT_STRING) {
            cursor.advance();
            target.name = tokString(text, value);
        } else if (key === 'x' && value.kind === LT_NUMBER) {
            cursor.advance();
            target.x = value.number;
        } else if (key === 'y' && value.kind === LT_NUMBER) {
            cursor.advance();
            target.y = value.number;
        } else if (key === 'direction' && value.kind === LT_NUMBER) {
            cursor.advance();
            target.direction = value.number;
        } else if (key === 'size' && value.kind === LT_NUMBER) {
            cursor.advance();
            target.size = value.number;
        } else if (key === 'visible') {
            cursor.advance();
            target.visible = tokIsWord(text, value, 'true');
        } else if (key === 'layer_order' && value.kind === LT_NUMBER) {
            cursor.advance();
            target.layer = Math.trunc(value.number);
        } else if (key === 'current_costume' && value.kind === LT_NUMBER) {
            cursor.advance();
            target.currentCostume = Math.trunc(value.number);
        } else if (key === 'volume' && value.kind === LT_NUMBER) {
            cursor.advance();
            target.volume = value.number;
        } else if (key === 'rotation_style' && value.kind === LT_STRING) {
            cursor.advance();
            const style = tokString(text, value);
            if (style === 'left-right') target.rotationStyle = 1;
            else if (style === "don't rotate" || style === 'dont rotate') target.rotationStyle = 2;
            else target.rotationStyle = 0;
        } else if (key === 'costumes' && tokIs(text, value, '{')) {
            cursor.advance();
            readCostumeList(cursor, target);
        } else if (key === 'sounds' && tokIs(text, value, '{')) {
            cursor.advance();
            readSoundList(cursor, target);
        } else if (key === 'scripts' && tokIs(text, value, '{')) {
            skipTable(cursor);
        } else {
            skipValue(cursor);
        }
    }
    return target;
}

/* A target value is either an inline table or a require("module") call. */
function readModuleRef(cursor) {
    const text = cursor.text;
    let tok = cursor.peek();
    if (tokIs(text, tok, '(')) {
        cursor.advance();
        const rc = readModuleRef(cursor);
        tok = cursor.peek();
        if (tokIs(text, tok, ')')) cursor.advance();
        return rc;
    }
    if (!tokIsWord(text, tok, 'require')) return null;
    cursor.advance();
    tok = cursor.peek();
    if (!tokIs(text, tok, '(')) return null;
    cursor.advance();
    tok = cursor.peek();
    if (tok.kind !== LT_STRING) return null;
    cursor.advance();
    const module = tokString(text, tok);
    tok = cursor.peek();
    if (tokIs(text, tok, ')')) cursor.advance();
    return module;
}

function findReturnTable(text) {
    const cursor = new LuaCursor(text);
    let tok;
    while ((tok = cursor.advance()) !== null) {
        if (tokIsWord(text, tok, 'return')) {
            const brace = cursor.peek();
            if (tokIs(text, brace, '{')) {
                cursor.advance();
                return cursor;
            }
        }
    }
    return null;
}

function modulePath(module) {
    return module.replace(/\./g, '/') + '.lua';
}

/*
 * Parse project.lua. `readModule(moduleName)` returns the module source text
 * (or null) for require("sprites.Cat") references.
 */
export async function parseProjectLua(text, readModule) {
    const cursor = new LuaCursor(text);
    const project = {
        name: 'project',
        fps: 30,
        stageW: 480,
        stageH: 360,
        targets: [],
    };
    let sawProject = false;
    let tok;
    while ((tok = cursor.advance()) !== null) {
        if (!tokIsWord(text, tok, 'project') || sawProject) continue;
        const brace = cursor.peek();
        if (!tokIs(text, brace, '{')) continue;
        cursor.advance();
        sawProject = true;
        let depth = 1;
        while (depth > 0 && (tok = cursor.advance()) !== null) {
            if (tokIs(text, tok, '{')) {
                depth++;
                continue;
            }
            if (tokIs(text, tok, '}')) {
                depth--;
                continue;
            }
            if (tok.kind !== LT_IDENT || depth !== 1) continue;
            const key = tokText(text, tok);
            const eq = cursor.peek();
            if (!tokIs(text, eq, '=')) continue;
            cursor.advance();
            const value = cursor.peek();
            if (value.kind === LT_EOF) break;
            if (key === 'name' && value.kind === LT_STRING) {
                cursor.advance();
                project.name = tokString(text, value);
            } else if (key === 'fps' && value.kind === LT_NUMBER) {
                cursor.advance();
                project.fps = Math.trunc(value.number);
            } else if (key === 'stage') {
                let stage = null;
                if (tokIs(text, value, '{')) {
                    cursor.advance();
                    stage = readTarget(cursor, true);
                } else {
                    const module = readModuleRef(cursor);
                    if (module !== null) {
                        const source = await readModule(module);
                        if (source !== null) {
                            const mc = findReturnTable(source);
                            if (mc !== null) stage = readTarget(mc, true);
                        }
                    }
                }
                if (stage !== null) {
                    if (stage.name === '') stage.name = 'Stage';
                    project.targets.push(stage);
                }
            } else if (key === 'sprites' && tokIs(text, value, '{')) {
                cursor.advance();
                let depth2 = 1;
                while (depth2 > 0 && (tok = cursor.advance()) !== null) {
                    const isTable = tokIs(text, tok, '{');
                    const isModule = !isTable &&
                        (tokIs(text, tok, '(') || tokIsWord(text, tok, 'require'));
                    if (!isTable && !isModule) {
                        if (tokIs(text, tok, '}')) depth2--;
                        continue;
                    }
                    let sprite = null;
                    if (isTable) {
                        sprite = readTarget(cursor, false);
                    } else {
                        cursor.pos = tok.start;
                        const module = readModuleRef(cursor);
                        if (module !== null) {
                            const source = await readModule(module);
                            if (source !== null) {
                                const mc = findReturnTable(source);
                                if (mc !== null) sprite = readTarget(mc, false);
                            }
                        }
                    }
                    if (sprite !== null) project.targets.push(sprite);
                }
                depth = 0;
            } else {
                skipValue(cursor);
            }
        }
        break;
    }
    if (!sawProject) {
        throw new Error('project.lua: no scratch.project table found');
    }
    if (project.targets.length === 0) {
        throw new Error('project.lua: scratch.project has no stage or sprites');
    }
    if (project.fps <= 0) project.fps = 30;
    return project;
}

/* ------------------------------------------------------------------------- */
/* Project file sources                                                      */
/* ------------------------------------------------------------------------- */

function normalizePath(path) {
    return path.replace(/\\/g, '/').replace(/^\.?\//, '');
}

export class ProjectFiles {
    constructor(entries) {
        this.files = new Map();
        for (const [path, data] of entries) {
            this.files.set(normalizePath(path), data);
        }
    }

    has(path) {
        return this.files.has(normalizePath(path));
    }

    bytes(path) {
        return this.files.get(normalizePath(path)) ?? null;
    }

    text(path) {
        const data = this.bytes(path);
        if (data === null) return null;
        return new TextDecoder('utf-8').decode(data);
    }

    paths() {
        return Array.from(this.files.keys());
    }
}

const ASSET_EXTENSIONS = ['.svg', '.png', '.jpg', '.jpeg', '.gif', '.wav', '.mp3'];

function assetExtension(name) {
    const dot = name.lastIndexOf('.');
    if (dot < 0) return null;
    const ext = name.slice(dot).toLowerCase();
    return ASSET_EXTENSIONS.includes(ext) ? ext.slice(1) : null;
}

function assetBasename(name) {
    const slash = Math.max(name.lastIndexOf('/'), name.lastIndexOf('\\'));
    return slash >= 0 ? name.slice(slash + 1) : name;
}

/*
 * Parse the project metadata and resolve every costume/sound asset to bytes.
 * Returns { meta, files, assets } where assets maps the asset name used in
 * project.lua (and its basename) to the asset bytes.
 */
export async function loadProject(files) {
    const projectText = files.text('project.lua');
    if (projectText === null) {
        throw new Error('project.lua not found in the project directory');
    }
    const meta = await parseProjectLua(projectText, (module) => {
        const path = modulePath(module);
        return files.text(path);
    });

    const assetPaths = files.paths().filter((p) => p.startsWith('assets/') && assetExtension(p) !== null);
    const byExact = new Map();
    const byBase = new Map();
    for (const path of assetPaths) {
        const rel = path.slice('assets/'.length);
        byExact.set(rel, path);
        const base = assetBasename(rel);
        if (!byBase.has(base)) byBase.set(base, path);
    }
    const assets = new Map();
    const resolve = (name) => {
        if (!name) return null;
        let path = byExact.get(name);
        if (path === undefined) path = byBase.get(assetBasename(name));
        if (path === undefined) return null;
        return files.bytes(path);
    };
    for (const target of meta.targets) {
        for (const costume of target.costumes) {
            const data = resolve(costume.asset);
            if (data !== null) {
                assets.set(costume.asset, data);
                assets.set(assetBasename(costume.asset), data);
            }
        }
        for (const sound of target.sounds) {
            const data = resolve(sound.asset);
            if (data !== null) {
                assets.set(sound.asset, data);
                assets.set(assetBasename(sound.asset), data);
            }
        }
    }
    return { meta, files, assets };
}

async function fetchBytes(url) {
    const response = await fetch(url);
    if (!response.ok) {
        throw new Error(`fetch ${url}: HTTP ${response.status}`);
    }
    return new Uint8Array(await response.arrayBuffer());
}

async function fetchManifest(base) {
    const root = base.endsWith('/') ? base : base + '/';
    const candidates = [root + 'manifest.json', root + '?listing=1'];
    let lastError = null;
    for (const url of candidates) {
        try {
            const response = await fetch(url, { headers: { Accept: 'application/json' } });
            if (!response.ok) {
                lastError = new Error(`HTTP ${response.status}`);
                continue;
            }
            const data = await response.json();
            const list = Array.isArray(data) ? data : data.files;
            if (Array.isArray(list)) {
                return { root, files: list };
            }
            lastError = new Error('manifest has no file list');
        } catch (err) {
            lastError = err;
        }
    }
    throw new Error(`cannot list project at ${root}: ${lastError ? lastError.message : 'no manifest'}`);
}

/*
 * Load a project directory served over HTTP. The directory must expose a
 * manifest.json (a JSON array of relative paths, or { files: [...] }), or a
 * directory listing at ?listing=1 (web/serve.mjs synthesises both).
 */
export async function fetchProjectFromUrl(baseUrl) {
    const { root, files } = await fetchManifest(baseUrl);
    const entries = [];
    const queue = files.slice();
    const workers = [];
    const workerCount = Math.min(8, Math.max(1, queue.length));
    let next = 0;
    for (let w = 0; w < workerCount; w++) {
        workers.push((async () => {
            while (next < queue.length) {
                const rel = normalizePath(queue[next++]);
                const data = await fetchBytes(root + rel);
                entries.push([rel, data]);
            }
        })());
    }
    await Promise.all(workers);
    return new ProjectFiles(entries);
}

/*
 * A decompiled project usually carries its own stdlib/ directory, but the
 * decompiler does not copy the runtime and the bundled demo ships without one.
 * When the project has no stdlib/ files, try the repository's stdlib/ (served
 * next to web/) so the engine still gets a runtime; a missing one is not an
 * error here because the engine may bundle its own copy.
 */
export async function withStdlib(files, stdlibUrl = '../stdlib/') {
    if (files.paths().some((p) => p === 'stdlib/scratch.lua')) return files;
    try {
        const stdlib = await fetchProjectFromUrl(stdlibUrl);
        const merged = new Map();
        for (const path of stdlib.paths()) {
            merged.set(`stdlib/${path}`, stdlib.bytes(path));
        }
        for (const path of files.paths()) {
            merged.set(path, files.bytes(path));
        }
        return new ProjectFiles(merged);
    } catch (_) {
        return files;
    }
}

/* Build ProjectFiles from an <input webkitdirectory> FileList or a dropped
 * directory. Paths are relative to the picked folder. */
export async function projectFilesFromFileList(fileList) {
    const entries = [];
    for (const file of Array.from(fileList)) {
        let rel = normalizePath(file.webkitRelativePath || file.name);
        const slash = rel.indexOf('/');
        if (slash >= 0) rel = rel.slice(slash + 1);
        entries.push([rel, new Uint8Array(await file.arrayBuffer())]);
    }
    return new ProjectFiles(entries);
}

/* Build ProjectFiles from a drag-and-drop DataTransfer (folders included). */
export async function projectFilesFromDataTransfer(dataTransfer) {
    const entries = [];
    const walk = async (entry, prefix) => {
        if (entry.isFile) {
            const file = await new Promise((resolve, reject) => entry.file(resolve, reject));
            entries.push([prefix + entry.name, new Uint8Array(await file.arrayBuffer())]);
            return;
        }
        if (entry.isDirectory) {
            const reader = entry.createReader();
            for (;;) {
                const batch = await new Promise((resolve, reject) => reader.readEntries(resolve, reject));
                if (batch.length === 0) break;
                for (const child of batch) {
                    await walk(child, prefix + entry.name + '/');
                }
            }
        }
    };
    const items = Array.from(dataTransfer.items || []);
    const roots = [];
    for (const item of items) {
        const entry = item.webkitGetAsEntry ? item.webkitGetAsEntry() : null;
        if (entry) roots.push(entry);
    }
    if (roots.length === 0) {
        return projectFilesFromFileList(dataTransfer.files);
    }
    for (const root of roots) {
        await walk(root, '');
    }
    // A dropped folder contributes "<folder>/..." paths; strip the common root.
    const first = entries.length > 0 ? entries[0][0] : '';
    const slash = first.indexOf('/');
    if (slash >= 0) {
        const prefix = first.slice(0, slash + 1);
        if (entries.every(([p]) => p.startsWith(prefix))) {
            for (const e of entries) e[0] = e[0].slice(prefix.length);
        }
    }
    return new ProjectFiles(entries);
}
