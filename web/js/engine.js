/*
 * Engine adapters for the browser host.
 *
 * The player talks to an engine through one small interface:
 *   await engine.open()
 *   engine.step(input)  -> normalized frame data (or null when finished)
 *   engine.reset()      -> restart from frame 0
 *   engine.close()
 *
 * Three implementations live here:
 *   - WasmEngine: wraps the scratch2lua WebAssembly runtime (wasm/ module)
 *     written by the wasm lane. The player prefers it whenever it is present.
 *   - TraceEngine: replays a recorded frame trace (docs/SPEC.md 4.1 plus the
 *     host extensions); used to verify the renderer against the native host.
 *   - DemoEngine: a standalone scripted project so the page is playable
 *     before the wasm runtime is wired in. It exercises backdrop, sprites,
 *     pen, bubbles and input through the same normalized frame format.
 */

function clamp(v, lo, hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

const EFFECT_BITS = { ghost: 0, brightness: 1, saturation: 2, color: 3 };

/* Normalize an effects object ({ghost, brightness, color, saturation}) into
 * the flat fields the renderer reads. Missing keys stay at their no-op
 * defaults so an empty effects object draws the plain costume. */
function normalizeEffects(effects, target) {
    target.ghost = 0;
    target.brightness = 0;
    target.saturation = 0;
    target.hue = 0;
    target.effectMask = 0;
    if (!effects) return;
    if (Array.isArray(effects)) {
        for (let i = 0; i + 1 < effects.length; i += 2) {
            const key = effects[i];
            const value = Number(effects[i + 1]);
            applyEffectField(target, key, value);
        }
        return;
    }
    for (const key in effects) {
        applyEffectField(target, key, Number(effects[key]));
    }
}

function applyEffectField(target, key, value) {
    const name = String(key).toLowerCase();
    if (name === 'ghost') {
        target.ghost = value;
        target.effectMask |= 1 << EFFECT_BITS.ghost;
    } else if (name === 'brightness') {
        target.brightness = value;
        target.effectMask |= 1 << EFFECT_BITS.brightness;
    } else if (name === 'saturation') {
        target.saturation = value;
        target.effectMask |= 1 << EFFECT_BITS.saturation;
    } else if (name === 'color' || name === 'hue') {
        target.hue = value;
        target.effectMask |= 1 << EFFECT_BITS.color;
    }
}

function normalizeTarget(raw) {
    const target = {
        name: raw.name ?? '',
        clone: !!raw.clone,
        x: Number(raw.x ?? 0),
        y: Number(raw.y ?? 0),
        direction: Number(raw.direction ?? 90),
        size: Number(raw.size ?? 100),
        visible: raw.visible !== undefined ? !!raw.visible : true,
        costume: Number(raw.costume ?? 1),
        volume: Number(raw.volume ?? 100),
        say: raw.say ?? null,
        sayKind: 0,
        penDown: !!raw.pen_down || !!raw.penDown,
        vars: raw.variables ?? raw.vars ?? null,
        lists: raw.lists ?? null,
    };
    if (raw.say_kind === 'think' || raw.sayKind === 2 || raw.sayKind === 'think' || raw.say_think) {
        target.sayKind = 2;
    } else if (raw.say !== null && raw.say !== undefined && raw.say !== '') {
        target.sayKind = 1;
    }
    if (raw.effects !== undefined) {
        normalizeEffects(raw.effects, target);
    } else {
        target.ghost = Number(raw.ghost ?? 0);
        target.brightness = Number(raw.brightness ?? 0);
        target.saturation = Number(raw.saturation ?? 0);
        target.hue = Number(raw.hue ?? 0);
        target.effectMask = Number(raw.effectMask ?? raw.effect_mask ?? 0);
        if (target.effectMask === 0) {
            if (target.ghost !== 0) target.effectMask |= 1 << EFFECT_BITS.ghost;
            if (target.brightness !== 0) target.effectMask |= 1 << EFFECT_BITS.brightness;
            if (target.saturation !== 0) target.effectMask |= 1 << EFFECT_BITS.saturation;
            if (target.hue !== 0) target.effectMask |= 1 << EFFECT_BITS.color;
        }
    }
    return target;
}

/* Normalize a trace/frame pen op list. Ops without an `op` key are the
 * section 4.1 cumulative stroke list (whole pen layer replayed per frame). */
function normalizePenOps(rawPen) {
    const ops = [];
    let cumulative = false;
    if (!Array.isArray(rawPen)) return { ops, cumulative };
    for (const raw of rawPen) {
        if (raw === null || typeof raw !== 'object') continue;
        if (raw.op === undefined) {
            if (raw.x1 === undefined) continue;
            cumulative = true;
            ops.push({
                op: 'line',
                x1: Number(raw.x1 ?? 0),
                y1: Number(raw.y1 ?? 0),
                x2: Number(raw.x2 ?? 0),
                y2: Number(raw.y2 ?? 0),
                color: Number(raw.color ?? 0),
                alpha: Number(raw.a ?? raw.alpha ?? 1),
                size: Number(raw.size ?? 1),
            });
            continue;
        }
        const op = String(raw.op);
        if (op === 'clear') {
            ops.push({ op: 'clear' });
        } else if (op === 'line') {
            ops.push({
                op: 'line',
                x1: Number(raw.x1 ?? 0),
                y1: Number(raw.y1 ?? 0),
                x2: Number(raw.x2 ?? 0),
                y2: Number(raw.y2 ?? 0),
                color: Number(raw.color ?? 0),
                alpha: Number(raw.a ?? raw.alpha ?? 1),
                size: Number(raw.size ?? 1),
            });
        } else if (op === 'dot' || op === 'point') {
            ops.push({
                op: 'dot',
                x1: Number(raw.x ?? raw.x1 ?? 0),
                y1: Number(raw.y ?? raw.y1 ?? 0),
                color: Number(raw.color ?? 0),
                alpha: Number(raw.a ?? raw.alpha ?? 1),
                size: Number(raw.size ?? 1),
            });
        } else if (op === 'stamp') {
            ops.push({
                op: 'stamp',
                x: Number(raw.x ?? 0),
                y: Number(raw.y ?? 0),
                size: Number(raw.size ?? raw.stamp_size ?? 100),
                direction: Number(raw.direction ?? 90),
                target: Number(raw.target ?? -1),
                costume: Number(raw.costume ?? 0),
            });
        } else if (op === 'text') {
            ops.push({ op: 'text' });
        }
    }
    return { ops, cumulative };
}

export function normalizeTraceFrame(raw) {
    const { ops, cumulative } = normalizePenOps(raw.pen);
    return {
        frame: Number(raw.frame ?? 0),
        timer: Number(raw.timer ?? 0),
        mouseX: Number(raw.mouse?.x ?? raw.mouse_x ?? 0),
        mouseY: Number(raw.mouse?.y ?? raw.mouse_y ?? 0),
        mouseDown: !!(raw.mouse?.down ?? raw.mouse_down),
        answer: raw.answer ?? '',
        cloneCount: Number(raw.clones ?? 0),
        targets: Array.isArray(raw.targets) ? raw.targets.map(normalizeTarget) : [],
        penOps: ops,
        penCumulative: cumulative,
        sounds: raw.sounds ?? [],
        threads: raw.threads ?? [],
    };
}

/* ------------------------------------------------------------------------- */
/* Trace replay engine                                                       */
/* ------------------------------------------------------------------------- */

export class TraceEngine {
    constructor(traceText) {
        this.lines = String(traceText)
            .split(/\r?\n/)
            .map((line) => line.trim())
            .filter((line) => line.length > 0);
        this.index = 0;
    }

    async open() {}

    reset() {
        this.index = 0;
    }

    step() {
        if (this.index >= this.lines.length) return null;
        const raw = JSON.parse(this.lines[this.index++]);
        return normalizeTraceFrame(raw);
    }

    close() {}
}

/* ------------------------------------------------------------------------- */
/* Standalone demo engine (fallback while the wasm runtime loads)            */
/* ------------------------------------------------------------------------- */

const DEMO_BACKDROP = `<svg xmlns="http://www.w3.org/2000/svg" width="480" height="360" viewBox="0 0 480 360">
<defs><linearGradient id="g" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#1b2a4a"/><stop offset="1" stop-color="#0b1220"/></linearGradient></defs>
<rect width="480" height="360" fill="url(#g)"/>
<g stroke="#2f4a78" stroke-width="1" opacity="0.6">
${Array.from({ length: 11 }, (_, i) => `<line x1="${(i + 1) * 40}" y1="0" x2="${(i + 1) * 40}" y2="360"/>`).join('')}
${Array.from({ length: 8 }, (_, i) => `<line x1="0" y1="${(i + 1) * 40}" x2="480" y2="${(i + 1) * 40}"/>`).join('')}
</g></svg>`;

const DEMO_BALL = `<svg xmlns="http://www.w3.org/2000/svg" width="40" height="40" viewBox="0 0 40 40">
<circle cx="20" cy="20" r="17" fill="#ffd166" stroke="#f4a261" stroke-width="4"/>
<circle cx="14" cy="13" r="4" fill="#fff3c4" opacity="0.8"/></svg>`;

const DEMO_MOVER = `<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48">
<rect x="6" y="14" width="36" height="20" rx="6" fill="#4cc9f0" stroke="#3a86ff" stroke-width="3"/>
<circle cx="16" cy="24" r="3" fill="#0b1220"/><circle cx="32" cy="24" r="3" fill="#0b1220"/></svg>`;

function encodeText(text) {
    return new TextEncoder().encode(text);
}

export function createDemoProject() {
    const meta = {
        name: 'demo',
        fps: 30,
        stageW: 480,
        stageH: 360,
        targets: [
            {
                name: 'Stage',
                isStage: true,
                layer: 0,
                visible: true,
                rotationStyle: 0,
                costumes: [{ name: 'grid', asset: 'demo-backdrop.svg', resolution: 1, cx: 240, cy: 180, w: 480, h: 360 }],
                sounds: [],
            },
            {
                name: 'Mover',
                isStage: false,
                layer: 2,
                visible: true,
                rotationStyle: 0,
                costumes: [{ name: 'mover', asset: 'demo-mover.svg', resolution: 1, cx: 24, cy: 24, w: 48, h: 48 }],
                sounds: [],
            },
            {
                name: 'Ball',
                isStage: false,
                layer: 3,
                visible: true,
                rotationStyle: 0,
                costumes: [{ name: 'ball', asset: 'demo-ball.svg', resolution: 1, cx: 20, cy: 20, w: 40, h: 40 }],
                sounds: [],
            },
        ],
    };
    const assets = new Map([
        ['demo-backdrop.svg', encodeText(DEMO_BACKDROP)],
        ['demo-ball.svg', encodeText(DEMO_BALL)],
        ['demo-mover.svg', encodeText(DEMO_MOVER)],
    ]);
    return { meta, assets };
}

export class DemoEngine {
    constructor() {
        this.reset();
    }

    async open() {}

    reset() {
        this.frameIndex = 0;
        this.ballX = -120;
        this.ballY = 80;
        this.vx = 4.2;
        this.vy = -3.1;
        this.moverX = 0;
        this.moverY = -110;
        this.hue = 0;
        this.lastKeySpace = false;
        this.penSteps = 0;
        this.penActive = false;
        this.clearPending = true;
    }

    step(input) {
        const f = this.frameIndex++;
        const keys = new Set(input?.keys ?? []);
        this.moverX = clamp(Number(input?.mouseX ?? 0), -216, 216);
        this.moverY = -110;
        if (keys.has('left arrow')) this.moverX = clamp(this.moverX - 8, -216, 216);
        if (keys.has('right arrow')) this.moverX = clamp(this.moverX + 8, -216, 216);
        if ((keys.has('up arrow')) && !keys.has('down arrow')) this.moverY += 20;
        if (keys.has('space') && !this.lastKeySpace) {
            this.clearPending = true;
        }
        this.lastKeySpace = keys.has('space');

        const prevX = this.ballX;
        const prevY = this.ballY;
        this.ballX += this.vx;
        this.ballY += this.vy;
        if (this.ballX > 220 || this.ballX < -220) {
            this.vx = -this.vx;
            this.ballX = clamp(this.ballX, -220, 220);
        }
        if (this.ballY > 160 || this.ballY < -160) {
            this.vy = -this.vy;
            this.ballY = clamp(this.ballY, -160, 160);
        }
        this.hue = (this.hue + 2) % 200;
        const rgb = hslToRgb(this.hue * 0.005, 0.8, 0.6);
        const color = (rgb[0] << 16) | (rgb[1] << 8) | rgb[2];
        const penOps = [];
        if (this.clearPending) {
            penOps.push({ op: 'clear' });
            this.clearPending = false;
        }
        if (!this.penActive) {
            penOps.push({ op: 'dot', x1: prevX, y1: prevY, color, alpha: 1, size: 4 });
            this.penActive = true;
        }
        penOps.push({ op: 'line', x1: prevX, y1: prevY, x2: this.ballX, y2: this.ballY, color, alpha: 1, size: 4 });
        this.penSteps++;

        const targets = [
            normalizeTarget({
                name: 'Stage', clone: false, x: 0, y: 0, direction: 90, size: 100,
                visible: true, costume: 1, volume: 100, effects: {},
            }),
            normalizeTarget({
                name: 'Mover', clone: false, x: this.moverX, y: this.moverY, direction: 90, size: 100,
                visible: true, costume: 1, volume: 100, effects: {},
                say: f < 90 && f % 60 < 45 ? 'Arrow keys or mouse!' : null,
                say_kind: 'say',
            }),
            normalizeTarget({
                name: 'Ball', clone: false, x: this.ballX, y: this.ballY, direction: 90, size: 100,
                visible: true, costume: 1, volume: 100, effects: {},
            }),
        ];
        return {
            frame: f,
            timer: f / 30,
            mouseX: Number(input?.mouseX ?? 0),
            mouseY: Number(input?.mouseY ?? 0),
            mouseDown: !!input?.mouseDown,
            answer: '',
            cloneCount: 0,
            targets,
            penOps,
            penCumulative: false,
            sounds: [],
            threads: [],
        };
    }

    close() {}
}

function hslToRgb(h, s, l) {
    const q = l < 0.5 ? l * (1 + s) : l + s - l * s;
    const p = 2 * l - q;
    const f = (t) => {
        if (t < 0) t += 1;
        if (t > 1) t -= 1;
        if (t < 1 / 6) return p + (q - p) * 6 * t;
        if (t < 1 / 2) return q;
        if (t < 2 / 3) return p + (q - p) * (2 / 3 - t) * 6;
        return p;
    };
    return [Math.round(f(h + 1 / 3) * 255), Math.round(f(h) * 255), Math.round(f(h - 1 / 3) * 255)];
}

/* ------------------------------------------------------------------------- */
/* WebAssembly runtime adapter                                               */
/* ------------------------------------------------------------------------- */

const WASM_ENTRY_CANDIDATES = [
    '../../wasm/index.js',
    '../../wasm/scratch2lua.js',
    '../../wasm/engine.js',
    '../../wasm/api.js',
    '../../wasm/host.js',
    '../../wasm/scratch2lua.mjs',
    '../../wasm/s2l.js',
];

/*
 * Adapt a raw engine frame (whatever shape the wasm JS API returns) to the
 * normalized frame the renderer reads. Accepts the s2l_frame field names
 * (targets/pen_ops/vars, numeric say_kind and pen op codes) as well as the
 * trace field names.
 */
/* The wasm runtime's frame objects are freshly parsed JSON, so they are
 * normalized in place: no per-target or per-pen-op allocations. */
function normalizeWasmTarget(t) {
    t.name = t.name ?? '';
    t.clone = !!(t.clone ?? t.is_clone ?? t.isClone);
    t.x = Number(t.x ?? 0);
    t.y = Number(t.y ?? 0);
    t.direction = Number(t.direction ?? 90);
    t.size = Number(t.size ?? 100);
    t.visible = t.visible !== undefined ? !!t.visible : true;
    t.costume = Number(t.costume ?? 1);
    t.volume = Number(t.volume ?? 100);
    t.say = t.say ?? null;
    t.penDown = !!(t.pen_down ?? t.penDown);
    t.vars = t.variables ?? t.vars ?? null;
    t.lists = t.lists ?? null;
    const sayKind = t.say_kind ?? t.sayKind;
    if (sayKind === 'think' || sayKind === 2 || sayKind === 'think' || t.say_think) {
        t.sayKind = 2;
    } else if (t.say !== null && t.say !== undefined && t.say !== '') {
        t.sayKind = 1;
    } else {
        t.sayKind = 0;
    }
    if (t.effects !== undefined) {
        normalizeEffects(t.effects, t);
    } else {
        t.ghost = Number(t.ghost ?? 0);
        t.brightness = Number(t.brightness ?? 0);
        t.saturation = Number(t.saturation ?? 0);
        t.hue = Number(t.hue ?? 0);
        t.effectMask = Number(t.effectMask ?? t.effect_mask ?? 0);
        if (t.effectMask === 0) {
            if (t.ghost !== 0) t.effectMask |= 1 << EFFECT_BITS.ghost;
            if (t.brightness !== 0) t.effectMask |= 1 << EFFECT_BITS.brightness;
            if (t.saturation !== 0) t.effectMask |= 1 << EFFECT_BITS.saturation;
            if (t.hue !== 0) t.effectMask |= 1 << EFFECT_BITS.color;
        }
    }
    return t;
}

function normalizeWasmPenOps(rawPen) {
    if (!Array.isArray(rawPen)) return { ops: [], cumulative: false };
    let cumulative = false;
    for (let i = 0; i < rawPen.length; i++) {
        const raw = rawPen[i];
        if (raw === null || typeof raw !== 'object') continue;
        if (raw.op === undefined) {
            if (raw.x1 === undefined) continue;
            cumulative = true;
            raw.op = 'line';
            raw.x1 = Number(raw.x1 ?? 0);
            raw.y1 = Number(raw.y1 ?? 0);
            raw.x2 = Number(raw.x2 ?? 0);
            raw.y2 = Number(raw.y2 ?? 0);
            raw.color = Number(raw.color ?? 0);
            raw.alpha = Number(raw.a ?? raw.alpha ?? 1);
            raw.size = Number(raw.size ?? 1);
            continue;
        }
        const op = raw.op;
        if (op === 'line') {
            raw.alpha = raw.a ?? raw.alpha ?? 1;
        } else if (op === 'dot' || op === 'point') {
            raw.op = 'dot';
            raw.x1 = raw.x ?? raw.x1 ?? 0;
            raw.y1 = raw.y ?? raw.y1 ?? 0;
            raw.alpha = raw.a ?? raw.alpha ?? 1;
        } else if (op === 'stamp') {
            raw.alpha = raw.a ?? raw.alpha ?? 1;
            raw.x = Number(raw.x ?? 0);
            raw.y = Number(raw.y ?? 0);
            raw.size = Number(raw.size ?? raw.stamp_size ?? 100);
            raw.direction = Number(raw.direction ?? 90);
            raw.target = Number(raw.target ?? -1);
            raw.costume = Number(raw.costume ?? 0);
        }
    }
    return { ops: rawPen, cumulative };
}

export function normalizeWasmFrame(raw) {
    if (!raw) return null;
    let frame = raw;
    if (raw.frame && typeof raw.frame === 'object' && !Array.isArray(raw.frame)) {
        frame = raw.frame;
    }
    const rawTargets = frame.targets ?? [];
    const targets = new Array(rawTargets.length);
    for (let i = 0; i < rawTargets.length; i++) {
        targets[i] = normalizeWasmTarget(rawTargets[i]);
    }
    const rawPen = frame.pen_ops ?? frame.penOps ?? frame.pen ?? [];
    const normalizedPen = normalizeWasmPenOps(rawPen);
    return {
        frame: Number(frame.frame ?? frame.index ?? 0),
        timer: Number(frame.timer ?? 0),
        mouseX: Number(frame.mouse_x ?? frame.mouseX ?? 0),
        mouseY: Number(frame.mouse_y ?? frame.mouseY ?? 0),
        mouseDown: !!(frame.mouse_down ?? frame.mouseDown),
        answer: frame.answer ?? '',
        cloneCount: Number(frame.clone_count ?? frame.clones ?? 0),
        targets,
        penOps: normalizedPen.ops,
        penCumulative: !!frame.pen_cumulative || normalizedPen.cumulative,
        sounds: frame.sounds ?? [],
        threads: frame.threads ?? [],
    };
}

/* The wasm runtime takes input one frame at a time with newline-separated key
 * names (c/src/host_engine.h `s2l_input`), so the player's key list is joined
 * here rather than in the player. */
function toEngineInput(input) {
    const keys = Array.isArray(input?.keys) ? input.keys : [];
    return {
        keysDown: keys.join('\n'),
        click: input?.click ? 1 : 0,
        mouseDown: input?.mouseDown ? 1 : 0,
        mouseX: Number(input?.mouseX ?? 0),
        mouseY: Number(input?.mouseY ?? 0),
    };
}

export class WasmEngine {
    constructor(module, files, options = {}) {
        this.module = module;
        this.files = files;
        this.options = options;
        this.engine = null;
    }

    async open() {
        const api = this.module;
        const fileMap = new Map();
        for (const path of this.files.paths()) {
            fileMap.set(path, this.files.bytes(path));
        }
        const openFn = api.createEngine ?? api.openEngine ?? api.open ?? api.default;
        if (typeof openFn !== 'function') {
            throw new Error('wasm module exports no engine factory');
        }
        const config = {
            files: fileMap,
            fps: this.options.fps ?? 30,
            seed: this.options.seed ?? 0,
            projectDir: this.options.projectDir ?? '/project',
            stdlibDir: this.options.stdlibDir ?? null,
            wasmUrl: this.options.wasmUrl ?? null,
            // The player renders targets and pen ops only; variables, lists,
            // sounds and threads are unused and are most of a Mast 3D
            // snapshot (2.5 MB of 2.6 MB per frame).
            traceLists: false,
            leanSnapshot: true,
        };
        this.engine = await openFn(config);
        if (this.engine && typeof this.engine.open === 'function' && !this.engine.step) {
            this.engine = await this.engine.open();
        }
    }

    reset() {
        const e = this.engine;
        if (!e) return undefined;
        if (typeof e.reset === 'function') return e.reset();
        if (typeof e.greenFlag === 'function') return e.greenFlag();
        if (typeof e.restart === 'function') return e.restart();
        return undefined;
    }

    /* JSPI makes one engine step asynchronous; the runtime's own `step` keeps
     * one advance in flight and hands back the latest completed frame, which
     * keeps a 30 fps loop rendering while a step is still running. */
    step(input) {
        const e = this.engine;
        if (!e || typeof e.step !== 'function') return null;
        return normalizeWasmFrame(e.step(toEngineInput(input)));
    }

    /* The runtime reports a failed step as a null frame plus `lastError`, and
     * a finished project as null with every thread stopped. Repeating the last
     * good frame would hide a crashed engine behind a frozen stage, so an
     * error is rethrown. */
    async asyncStep(input) {
        const e = this.engine;
        if (!e) return null;
        const raw = typeof e.stepAsync === 'function'
            ? await e.stepAsync(toEngineInput(input))
            : e.step(toEngineInput(input));
        if (raw === null && e.lastError) {
            throw e.lastError;
        }
        return normalizeWasmFrame(raw);
    }

    close() {
        const e = this.engine;
        if (e && typeof e.close === 'function') e.close();
        this.engine = null;
    }
}

/* Try to load the wasm lane's JS module from the repo. Returns the module or
 * null when no runtime has landed yet. */
export async function loadWasmModule(explicitUrl) {
    const candidates = explicitUrl ? [explicitUrl] : WASM_ENTRY_CANDIDATES;
    for (const url of candidates) {
        try {
            const mod = await import(url);
            if (mod && (mod.createEngine || mod.openEngine || mod.open || mod.default)) {
                return { module: mod, url };
            }
        } catch (_) {
            /* try the next candidate */
        }
    }
    return null;
}
