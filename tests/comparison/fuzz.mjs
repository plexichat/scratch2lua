#!/usr/bin/env node
// Differential fuzzer for scratch2lua.
//
// Generates deterministic random Lua programs from a seed, compiles each one
// to .sb3 with `s2l compile`, runs the .sb3 under scratch-vm
// (tests/harness/run_sb3.js), decompiles the .sb3 back to Lua with `s2l
// decompile`, runs the decompiled project under our runtime
// (stdlib/scratch.lua), and compares its trace against the scratch-vm trace
// with tests/harness/compare_traces.lua. This is the same path the 35 fixed
// differential fixtures exercise, on programs the fixtures do not cover.
//
// The original Lua source is not run against scratch-vm: native Lua operators
// have Lua semantics, while the compiler maps them to Scratch blocks with
// Scratch's coercion rules, so a type-mixing program legitimately differs
// between the two before the decompiler is involved.
//
// Failures are written to the corpus directory (program.lua, case.json,
// diff.txt, and the traces) and replayed on every run. The generator is a
// pure function of the seed, so the same seed always produces the same cases.

import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '..', '..');

// ---------------------------------------------------------------------------
// deterministic PRNG (mulberry32)
// ---------------------------------------------------------------------------

function makeRng(seed) {
    let state = seed >>> 0;
    return function next() {
        state = (state + 0x6D2B79F5) >>> 0;
        let t = state;
        t = Math.imul(t ^ (t >>> 15), t | 1);
        t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
        return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
}

// ---------------------------------------------------------------------------
// program generator
// ---------------------------------------------------------------------------

const NUM_VARS = ['a', 'b', 'c', 'd'];
const STR_VARS = ['s1', 's2'];
const COUNTERS = ['w1', 'w2'];
const LISTS = ['xs', 'ys'];

const NUM_LITERALS = [0, 1, 2, 3, 4, 5, 7, 10, 100, -1, -3, 0.5, 1.5, 2.25, 0.1, 3.14159];
const STR_LITERALS = [
    '', 'a', 'abc', 'ABC', 'hello world', '5', ' 7 ', '1.5', '-2', '10',
    '1e2', '0x10', 'true', 'false', '  ', 'x y', '3.0', '007', 'Hello', 'world'
];
const MATHOPS = ['abs', 'floor', 'ceiling', 'sqrt', 'sin', 'cos', 'tan', 'ln', 'log', 'e ^', '10 ^'];
const PEN_COLORS = ['0xFF0000', '0x00FF00', '0x0000FF', '0x123456', '0x000000', '0xFFFFFF'];
const PEN_SIZES = ['1', '2', '3', '5', '10'];

function luaString(text) {
    return JSON.stringify(text);
}

class Generator {
    constructor(rng) {
        this.rng = rng;
    }

    chance(p) {
        return this.rng() < p;
    }

    pick(list) {
        return list[Math.floor(this.rng() * list.length)];
    }

    int(lo, hi) {
        return lo + Math.floor(this.rng() * (hi - lo + 1));
    }

    numLit() {
        return String(this.pick(NUM_LITERALS));
    }

    strLit() {
        return luaString(this.pick(STR_LITERALS));
    }

    idxExpr() {
        return this.pick([
            '1', '2', '3', '0', '-1', '99',
            '#self.lists.xs', '#self.lists.xs + 1', '#self.lists.ys',
            'scratch.random(1, 3)'
        ]);
    }

    numExpr(depth) {
        if (depth <= 0) {
            return this.pick([
                () => this.numLit(),
                () => `self.vars.${this.pick(NUM_VARS)}`,
                () => '#self.lists.xs',
                () => '#self.lists.ys',
                () => `scratch.list_length(self.lists.${this.pick(LISTS)})`,
                () => `scratch.list_item(self.lists.${this.pick(LISTS)}, ${this.idxExpr()})`,
                () => `self.lists.${this.pick(LISTS)}[${this.idxExpr()}]`,
                () => `scratch.list_index_of(self.lists.${this.pick(LISTS)}, ${this.valueExpr(0)})`
            ])();
        }
        const d = depth - 1;
        const choice = this.int(0, 9);
        if (choice <= 4) {
            const op = this.pick(['+', '-', '*', '/', '%', '//']);
            return `(${this.numExpr(d)} ${op} ${this.numExpr(d)})`;
        }
        if (choice === 5) {
            return `(-(${this.numExpr(d)}))`;
        }
        if (choice === 6) {
            return `scratch.round(${this.numExpr(d)})`;
        }
        if (choice === 7) {
            return `scratch.mathop(${luaString(this.pick(MATHOPS))}, ${this.numExpr(d)})`;
        }
        if (choice === 8) {
            if (this.chance(0.5)) {
                return `scratch.random(${this.int(-5, 5)}, ${this.int(-5, 10)})`;
            }
            return `scratch.random(${this.pick(['0.5', '1.5', '-2.5'])}, ${this.pick(['2.5', '4.75', '0.25'])})`;
        }
        return `scratch.length(${this.strExpr(d)})`;
    }

    strExpr(depth) {
        if (depth <= 0) {
            return this.pick([
                () => this.strLit(),
                () => `self.vars.${this.pick(STR_VARS)}`,
                () => `scratch.list_contents(self.lists.${this.pick(LISTS)})`,
                () => `table.concat(self.lists.${this.pick(LISTS)}, " ")`,
                () => `scratch.get(${luaString(this.pick(STR_VARS))})`
            ])();
        }
        const d = depth - 1;
        const choice = this.int(0, 5);
        if (choice <= 1) {
            return `(${this.strExpr(d)} .. ${this.strExpr(d)})`;
        }
        if (choice === 2) {
            return `scratch.join(${this.strExpr(d)}, ${this.strExpr(d)})`;
        }
        if (choice === 3) {
            return `scratch.letter_of(${this.idxExpr()}, ${this.strExpr(d)})`;
        }
        if (choice === 4) {
            return `scratch.list_contents(self.lists.${this.pick(LISTS)})`;
        }
        return `table.concat(self.lists.${this.pick(LISTS)}, " ")`;
    }

    valueExpr(depth) {
        return this.chance(0.6) ? this.numExpr(depth) : this.strExpr(depth);
    }

    condExpr(depth) {
        if (depth <= 0) {
            const choice = this.int(0, 8);
            if (choice === 0) return 'true';
            if (choice === 1) return 'false';
            if (choice <= 5) {
                const op = this.pick(['<', '>', '<=', '>=', '==', '~=']);
                const left = this.chance(0.5) ? this.numExpr(0) : this.strExpr(0);
                const right = this.chance(0.5) ? this.numExpr(0) : this.strExpr(0);
                return `(${left} ${op} ${right})`;
            }
            if (choice === 6) {
                return `scratch.contains(${this.strExpr(0)}, ${this.strExpr(0)})`;
            }
            if (choice === 7) {
                return `scratch.list_contains(self.lists.${this.pick(LISTS)}, ${this.valueExpr(0)})`;
            }
            return `(${this.numExpr(0)} == ${this.numExpr(0)})`;
        }
        const d = depth - 1;
        const choice = this.int(0, 5);
        if (choice === 0) return `(${this.condExpr(d)} and ${this.condExpr(d)})`;
        if (choice === 1) return `(${this.condExpr(d)} or ${this.condExpr(d)})`;
        if (choice === 2) return `(not ${this.condExpr(d)})`;
        if (choice === 3) {
            const op = this.pick(['<', '>', '<=', '>=', '==', '~=']);
            return `(${this.numExpr(d)} ${op} ${this.numExpr(d)})`;
        }
        if (choice === 4) {
            const op = this.pick(['==', '~=', '<', '>']);
            return `(${this.strExpr(d)} ${op} ${this.strExpr(d)})`;
        }
        return `scratch.contains(${this.strExpr(d)}, ${this.strExpr(d)})`;
    }

    simpleStmt() {
        const choice = this.int(0, 19);
        switch (choice) {
        case 0: return `self.vars.${this.pick(NUM_VARS)} = ${this.numExpr(2)}`;
        case 1: return `self.vars.${this.pick(STR_VARS)} = ${this.strExpr(2)}`;
        case 2: return `self.vars.${this.pick(NUM_VARS)} = ${this.strExpr(1)}`;
        case 3: return `self.vars.${this.pick(STR_VARS)} = ${this.numExpr(1)}`;
        case 4: {
            const v = this.pick(NUM_VARS);
            return `self.vars.${v} = self.vars.${v} + ${this.numExpr(1)}`;
        }
        case 5: return `table.insert(self.lists.${this.pick(LISTS)}, ${this.valueExpr(1)})`;
        case 6: return `table.insert(self.lists.${this.pick(LISTS)}, ${this.idxExpr()}, ${this.valueExpr(1)})`;
        case 7: return this.chance(0.5)
            ? `table.remove(self.lists.${this.pick(LISTS)})`
            : `table.remove(self.lists.${this.pick(LISTS)}, ${this.idxExpr()})`;
        case 8: return `self.lists.${this.pick(LISTS)}[${this.idxExpr()}] = ${this.valueExpr(1)}`;
        case 9: return `self.lists.${this.pick(LISTS)} = {}`;
        case 10: {
            const method = this.pick([
                `self:goto_xy(${this.numExpr(1)}, ${this.numExpr(1)})`,
                `self:move(${this.numExpr(1)})`,
                `self:turn_right(${this.numExpr(1)})`,
                `self:turn_left(${this.numExpr(1)})`,
                `self:change_x(${this.numExpr(1)})`,
                `self:change_y(${this.numExpr(1)})`,
                `self.x = ${this.numExpr(1)}`,
                `self.y = ${this.numExpr(1)}`,
                `self.direction = ${this.numExpr(1)}`,
                `self:set_size(${this.numExpr(1)})`,
                `self.visible = ${this.pick(['true', 'false'])}`
            ]);
            return method;
        }
        case 11: return `self:say(${this.strExpr(1)})`;
        case 12: return this.pick([
            'self:pen_clear()',
            `self:set_pen_color(${this.pick(PEN_COLORS)})`,
            `self:set_pen_size(${this.pick(PEN_SIZES)})`,
            'self:pen_down()',
            'self:pen_up()',
            'self:stamp()'
        ]);
        case 13: return this.chance(0.5)
            ? `scratch.wait(${this.pick(['0.1', '0.05', '0'])})`
            : 'scratch.yield()';
        case 14: return `self:bump(${this.numExpr(1)})`;
        case 15: {
            const v = this.pick(NUM_VARS);
            return this.chance(0.5)
                ? `scratch.set(${luaString(v)}, ${this.numExpr(1)})`
                : `scratch.change(${luaString(v)}, ${this.numExpr(1)})`;
        }
        case 16: return `self:countdown(${this.int(2, 5)})`;
        case 17: return `self:halt(${this.pick(['true', 'false'])})`;
        case 18: return `self:spin(${this.int(2, 5)})`;
        default: return 'self:create_clone("_myself_")';
        }
    }

    block(depth, indent, loopDepth) {
        const lines = [];
        const count = this.int(1, 3);
        for (let i = 0; i < count; i++) {
            lines.push(...this.stmt(depth, indent, loopDepth));
        }
        return lines;
    }

    stmt(depth, indent, loopDepth) {
        const pad = '  '.repeat(indent);
        if (depth <= 0 || this.chance(0.55)) {
            return [pad + this.simpleStmt()];
        }
        const choice = this.int(0, 6);
        if (choice === 0) {
            const lines = [`${pad}if ${this.condExpr(1)} then`];
            lines.push(...this.block(depth - 1, indent + 1, loopDepth));
            if (this.chance(0.4)) {
                lines.push(`${pad}elseif ${this.condExpr(1)} then`);
                lines.push(...this.block(depth - 1, indent + 1, loopDepth));
            }
            if (this.chance(0.6)) {
                lines.push(`${pad}else`);
                lines.push(...this.block(depth - 1, indent + 1, loopDepth));
            }
            lines.push(`${pad}end`);
            return lines;
        }
        if (choice === 1) {
            const loopVar = this.chance(0.7) ? '_' : `i${loopDepth + 1}`;
            const lines = [`${pad}for ${loopVar} = 1, ${this.int(2, 4)} do`];
            lines.push(...this.block(depth - 1, indent + 1, loopDepth + 1));
            lines.push(`${pad}  scratch.yield()`);
            lines.push(`${pad}end`);
            return lines;
        }
        if (choice === 2) {
            const counter = COUNTERS[loopDepth % COUNTERS.length];
            const lines = [
                `${pad}self.vars.${counter} = 0`,
                `${pad}while self.vars.${counter} < ${this.int(2, 4)} do`,
                `${pad}  self.vars.${counter} = self.vars.${counter} + 1`
            ];
            lines.push(...this.block(depth - 1, indent + 1, loopDepth + 1));
            lines.push(`${pad}  scratch.yield()`);
            lines.push(`${pad}end`);
            return lines;
        }
        if (choice === 3) {
            const counter = COUNTERS[loopDepth % COUNTERS.length];
            const lines = [
                `${pad}self.vars.${counter} = 0`,
                `${pad}repeat`
            ];
            lines.push(...this.block(depth - 1, indent + 1, loopDepth + 1));
            lines.push(`${pad}  self.vars.${counter} = self.vars.${counter} + 1`);
            lines.push(`${pad}  scratch.yield()`);
            lines.push(`${pad}until self.vars.${counter} >= ${this.int(2, 4)}`);
            return lines;
        }
        if (choice === 4) {
            return [pad + `self:say(${this.strExpr(2)})`];
        }
        if (choice === 5) {
            return [pad + `self.vars.${this.pick(NUM_VARS)} = ${this.numExpr(2)}`];
        }
        return [
            `${pad}for _ = 1, ${this.int(10, 30)} do`,
            `${pad}  table.insert(self.lists.${this.pick(LISTS)}, ${this.valueExpr(0)})`,
            `${pad}  scratch.yield()`,
            `${pad}end`
        ];
    }

    program(index, seed) {
        const initial = [];
        for (const v of NUM_VARS) initial.push(`${v} = ${this.numLit()}`);
        for (const v of STR_VARS) initial.push(`${v} = ${this.strLit()}`);
        for (const v of COUNTERS) initial.push(`${v} = 0`);
        const listInit = LISTS.map(l => {
            const n = this.int(0, 3);
            const items = [];
            for (let i = 0; i < n; i++) {
                items.push(this.chance(0.6) ? this.numLit() : this.strLit());
            }
            return `${l} = { ${items.join(', ')} }`;
        });

        const procBody = this.pick([
            'self.vars.c = self.vars.c + n',
            'self.vars.a = self.vars.a + n * 2',
            'table.insert(self.lists.xs, n)',
            'self.vars.b = self.vars.b - n'
        ]);
        const warp = this.chance(0.5) ? 'true' : 'false';
        const recurseWarp = this.chance(0.5) ? 'true' : 'false';
        const haltWarp = this.chance(0.5) ? 'true' : 'false';
        const spinWarp = this.chance(0.5) ? 'true' : 'false';

        const body = [];
        const count = this.int(8, 14);
        for (let i = 0; i < count; i++) {
            body.push(...this.stmt(2, 5, 0));
        }
        if (!body.some(line => line.includes('yield') || line.includes('wait(') || line.includes('for ') ||
            line.includes('while ') || line.includes('repeat'))) {
            body.push('          scratch.yield()');
        }

        const source = [
            'local scratch = require("scratch")',
            '',
            'return scratch.project{',
            `  name = "fuzz-${seed}-${index}",`,
            '  stage = {},',
            '  sprites = {',
            '    {',
            '      name = "Fuzzer",',
            '      x = 0, y = 0,',
            `      variables = { ${initial.join(', ')} },`,
            `      lists = { ${listInit.join(', ')} },`,
            '      procedures = {',
            '        bump = {',
            '          proccode = "bump %s",',
            '          params = { { name = "n", type = "number", default = "" } },',
            `          warp = ${warp},`,
            '          body = function(self, n)',
            `            ${procBody}`,
            '          end,',
            '        },',
            '        countdown = {',
            '          proccode = "countdown %n",',
            '          params = { { name = "n", type = "number", default = "0" } },',
            `          warp = ${recurseWarp},`,
            '          body = function(self, n)',
            '            if n > 0 then',
            '              self.vars.c = self.vars.c + 1',
            '              self:countdown(n - 1)',
            '            end',
            '          end,',
            '        },',
            '        halt = {',
            '          proccode = "halt %b",',
            '          params = { { name = "stop", type = "boolean", default = "false" } },',
            `          warp = ${haltWarp},`,
            '          body = function(self, stop)',
            '            if stop then',
            '              self.vars.d = self.vars.d + 1',
            '              scratch.stop_this_script()',
            '            end',
            '            self.vars.d = self.vars.d + 1',
            '          end,',
            '        },',
            '        spin = {',
            '          proccode = "spin %n",',
            '          params = { { name = "n", type = "number", default = "0" } },',
            `          warp = ${spinWarp},`,
            '          body = function(self, n)',
            '            for i = 1, n do',
            '              self.vars.b = self.vars.b + i',
            '            end',
            '          end,',
            '        },',
            '      },',
            '      scripts = {',
            '        scratch.when_green_flag(function(self)',
            ...body,
            '        end),',
            '        scratch.when_cloned(function(self)',
            '          self.vars.a = self.vars.a + 1',
            '          table.insert(self.lists.ys, "clone")',
            '        end),',
            '      },',
            '    },',
            '  },',
            '}',
            ''
        ].join('\n');
        return source;
    }
}

// ---------------------------------------------------------------------------
// running one case
// ---------------------------------------------------------------------------

function run(cmd, args, options = {}) {
    const res = spawnSync(cmd, args, {
        encoding: 'utf8',
        maxBuffer: 64 * 1024 * 1024,
        cwd: options.cwd,
        env: options.env ? { ...process.env, ...options.env } : process.env,
        timeout: options.timeout || 240000
    });
    if (res.error) {
        return {
            status: -1,
            stdout: res.stdout || '',
            stderr: String(res.error),
            timedOut: res.error.code === 'ETIMEDOUT'
        };
    }
    return { status: res.status, stdout: res.stdout || '', stderr: res.stderr || '' };
}

function tail(text, max = 4000) {
    if (!text) return '';
    return text.length > max ? text.slice(text.length - max) : text;
}

function failureText(res, label) {
    const text = tail(res.stderr || res.stdout);
    if (text) return text;
    if (res.timedOut) return `${label} timed out`;
    return `${label} exited with status ${res.status}`;
}

function runCase(ctx, spec) {
    const { root, work, lua, node, s2l, nodePath } = ctx;
    const dir = path.join(work, 'fuzz', spec.id);
    fs.rmSync(dir, { recursive: true, force: true });
    fs.mkdirSync(dir, { recursive: true });
    const program = path.join(dir, 'program.lua');
    const sb3 = path.join(dir, 'case.sb3');
    const refTrace = path.join(dir, 'ref.jsonl');
    const decompTrace = path.join(dir, 'decomp.jsonl');
    fs.writeFileSync(program, spec.source);

    const result = {
        id: spec.id,
        seed: spec.seed,
        index: spec.index,
        frames: spec.frames,
        traceSeed: spec.traceSeed,
        kind: 'pass',
        mismatches: [],
        diff: ''
    };

    const compile = run(s2l, ['compile', program, '-o', sb3], { cwd: root });
    if (compile.status !== 0 || !fs.existsSync(sb3)) {
        result.kind = 'compile-error';
        result.diff = failureText(compile, 'compile');
        return result;
    }

    const ref = run(node, [
        path.join(root, 'tests', 'harness', 'run_sb3.js'), sb3,
        '--frames', String(spec.frames), '--seed', String(spec.traceSeed),
        '--trace', refTrace, '--quiet'
    ], { cwd: root, env: { NODE_PATH: nodePath } });
    if (ref.status !== 0 || !fs.existsSync(refTrace)) {
        result.kind = 'reference-error';
        result.diff = failureText(ref, 'reference');
        return result;
    }

    const outDir = path.join(dir, 'out');
    const decompile = run(s2l, ['decompile', sb3, '-o', outDir, '--no-stdlib'], { cwd: root });
    if (decompile.status !== 0) {
        result.kind = 'decompile-error';
        result.diff = failureText(decompile, 'decompile');
        return result;
    }
    fs.writeFileSync(path.join(outDir, 'inputs.lua'), 'return {}\n');
    const decompRun = run(lua, ['main.lua'], {
        cwd: outDir,
        env: {
            S2L_FRAMES: String(spec.frames),
            S2L_SEED: String(spec.traceSeed),
            S2L_TRACE: '1',
            S2L_TRACE_LISTS: '1',
            LUA_PATH: `${path.join(root, 'stdlib', '?.lua')};${path.join(root, 'stdlib', '?', 'init.lua')};;`
        }
    });
    if (decompRun.status !== 0) {
        result.kind = 'decompiled-lua-error';
        result.diff = failureText(decompRun, 'decompiled project');
        return result;
    }
    fs.writeFileSync(decompTrace, decompRun.stdout);
    const compareDecomp = run(lua, [
        path.join(root, 'tests', 'harness', 'compare_traces.lua'), refTrace, decompTrace
    ], { cwd: root });
    if (compareDecomp.status !== 0) {
        result.mismatches.push({ side: 'decompiled', diff: tail(compareDecomp.stdout + compareDecomp.stderr) });
        result.kind = 'decompiler-mismatch';
        result.diff = result.mismatches[0].diff;
    }
    return result;
}

function saveCorpusCase(corpusDir, spec, result, workDir) {
    const dir = path.join(corpusDir, spec.id);
    if (fs.existsSync(dir)) return false;
    fs.mkdirSync(dir, { recursive: true });
    fs.writeFileSync(path.join(dir, 'program.lua'), spec.source);
    fs.writeFileSync(path.join(dir, 'case.json'), JSON.stringify({
        id: spec.id,
        seed: spec.seed,
        index: spec.index,
        frames: spec.frames,
        trace_seed: spec.traceSeed,
        kind: result.kind,
        sides: result.mismatches.map(m => m.side),
        summary: result.diff.split('\n').slice(0, 6).join('\n')
    }, null, 2) + '\n');
    fs.writeFileSync(path.join(dir, 'diff.txt'), result.diff + '\n');
    const caseDir = path.join(workDir, 'fuzz', spec.id);
    for (const name of ['ref.jsonl', 'decomp.jsonl']) {
        const src = path.join(caseDir, name);
        if (fs.existsSync(src) && fs.statSync(src).size <= 512 * 1024) {
            fs.copyFileSync(src, path.join(dir, name));
        }
    }
    return true;
}

// ---------------------------------------------------------------------------
// public entry point
// ---------------------------------------------------------------------------

export function runFuzz(options) {
    const root = options.root || REPO;
    const work = options.work;
    const lua = options.lua;
    const node = options.node || process.execPath;
    const s2l = options.s2l || path.join(root, 'bin', process.platform === 'win32' ? 's2l.exe' : 's2l');
    const nodePath = options.nodePath;
    const seed = options.seed >>> 0;
    const cases = options.cases;
    const frames = options.frames || 10;
    const traceSeed = options.traceSeed !== undefined ? options.traceSeed : 12345;
    const corpusDir = options.corpusDir || path.join(root, 'tests', 'comparison', 'fuzz', 'corpus');
    const log = options.log || (() => {});

    fs.mkdirSync(path.join(work, 'fuzz'), { recursive: true });
    const ctx = { root, work, lua, node, s2l, nodePath };
    const summary = {
        seed,
        cases,
        frames,
        traceSeed,
        generated: [],
        corpus: [],
        failures: [],
        newFailures: []
    };

    // Replay committed corpus cases first.
    if (fs.existsSync(corpusDir)) {
        const entries = fs.readdirSync(corpusDir, { withFileTypes: true })
            .filter(entry => entry.isDirectory())
            .map(entry => entry.name)
            .sort();
        for (const name of entries) {
            const dir = path.join(corpusDir, name);
            const caseFile = path.join(dir, 'case.json');
            const programFile = path.join(dir, 'program.lua');
            if (!fs.existsSync(caseFile) || !fs.existsSync(programFile)) continue;
            const meta = JSON.parse(fs.readFileSync(caseFile, 'utf8'));
            const spec = {
                id: meta.id || name,
                seed: meta.seed || 0,
                index: meta.index || 0,
                frames: meta.frames || frames,
                traceSeed: meta.trace_seed !== undefined ? meta.trace_seed : traceSeed,
                source: fs.readFileSync(programFile, 'utf8')
            };
            const result = runCase(ctx, spec);
            result.corpus = true;
            summary.corpus.push(result);
            if (result.kind !== 'pass') {
                summary.failures.push(result);
                log(`  corpus ${spec.id}: ${result.kind} (known failure)`);
            } else {
                log(`  corpus ${spec.id}: pass (fixed)`);
            }
        }
    }

    // Generate and run new cases from the seed.
    const rng = makeRng(seed);
    const gen = new Generator(rng);
    for (let index = 0; index < cases; index++) {
        const id = `seed-${seed}-case-${String(index).padStart(4, '0')}`;
        const source = gen.program(index, seed);
        const spec = { id, seed, index, frames, traceSeed, source };
        const result = runCase(ctx, spec);
        summary.generated.push(result);
        if (result.kind === 'pass') {
            log(`  case ${String(index).padStart(4, '0')}: pass`);
        } else {
            summary.failures.push(result);
            const saved = saveCorpusCase(corpusDir, spec, result, work);
            if (saved) summary.newFailures.push(result);
            log(`  case ${String(index).padStart(4, '0')}: ${result.kind}${saved ? ' (saved to corpus)' : ' (already in corpus)'}`);
        }
    }
    return summary;
}

// ---------------------------------------------------------------------------
// CLI
// ---------------------------------------------------------------------------

function parseCli(argv) {
    const opts = {
        seed: 20261222,
        cases: 40,
        frames: 10,
        traceSeed: 12345,
        work: path.join(REPO, 'build', 'comparison'),
        lua: null,
        nodePath: null,
        corpusDir: path.join(REPO, 'tests', 'comparison', 'fuzz', 'corpus')
    };
    for (let i = 0; i < argv.length; i++) {
        const arg = argv[i];
        const next = () => {
            if (i + 1 >= argv.length) throw new Error(`${arg} needs a value`);
            return argv[++i];
        };
        switch (arg) {
        case '--seed': opts.seed = Number(next()); break;
        case '--cases': opts.cases = Number(next()); break;
        case '--frames': opts.frames = Number(next()); break;
        case '--trace-seed': opts.traceSeed = Number(next()); break;
        case '--work': opts.work = path.resolve(next()); break;
        case '--lua': opts.lua = next(); break;
        case '--node-path': opts.nodePath = next(); break;
        case '--corpus': opts.corpusDir = path.resolve(next()); break;
        case '--help': case '-h':
            console.log('usage: node tests/comparison/fuzz.mjs [--seed N] [--cases N] [--frames N] ' +
                '[--trace-seed N] [--work DIR] [--lua PATH] [--node-path DIR] [--corpus DIR]');
            process.exit(0);
            break;
        default:
            throw new Error(`unknown option ${arg}`);
        }
    }
    return opts;
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
    const opts = parseCli(process.argv.slice(2));
    const home = process.env.HOME || process.env.USERPROFILE || '';
    const lua = opts.lua || process.env.LUA || path.join(home, '.capy', 'work', 'ref',
        process.platform === 'win32' ? 'lua.exe' : 'lua');
    const nodePath = opts.nodePath || process.env.NODE_PATH ||
        path.join(home, '.capy', 'work', 'ref', 'node_modules');
    const summary = runFuzz({
        ...opts,
        lua,
        nodePath,
        log: line => console.log(line)
    });
    console.log(`\nfuzz: seed ${summary.seed}, ${summary.generated.length} generated, ` +
        `${summary.corpus.length} corpus, ${summary.failures.length} failure(s) ` +
        `(${summary.newFailures.length} new)`);
    process.exit(summary.failures.length > 0 ? 1 : 0);
}
