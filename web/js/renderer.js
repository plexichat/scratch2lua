/*
 * Canvas 2D stage renderer for the browser host.
 *
 * Mirrors the native host's software renderer (src/host/host_render.c):
 *   - opaque white stage, backdrop (target 0), pen layer, sprites in frame
 *     order, say/think bubbles last;
 *   - costume placement: rotation centre, size, direction and rotation style,
 *     ghost/brightness/colour/saturation effects;
 *   - pen: clear/line/dot/stamp with the odd-width half-unit snap, round caps
 *     and the premultiplied pen layer composited over the backdrop;
 *   - bubbles: Segoe UI 14px, 180px wrap width, 8px padding, black border,
 *     white body and a tail (say) or three dots (think).
 */

const STAGE_W = 480;
const STAGE_H = 360;

const FX_GHOST = 1 << 0;
const FX_BRIGHTNESS = 1 << 1;
const FX_SATURATION = 1 << 2;
const FX_COLOR = 1 << 3;

function clamp(v, lo, hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

function clamp255(v) {
    if (v <= 0) return 0;
    if (v >= 255) return 255;
    return (v + 0.5) | 0;
}

function assetBasename(name) {
    const slash = Math.max(name.lastIndexOf('/'), name.lastIndexOf('\\'));
    return slash >= 0 ? name.slice(slash + 1) : name;
}

function mimeForAsset(name) {
    const lower = name.toLowerCase();
    if (lower.endsWith('.svg')) return 'image/svg+xml';
    if (lower.endsWith('.png')) return 'image/png';
    if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
    if (lower.endsWith('.gif')) return 'image/gif';
    return 'application/octet-stream';
}

function isSvgAsset(name, bytes) {
    if (name.toLowerCase().endsWith('.svg')) return true;
    if (!bytes) return false;
    const head = new TextDecoder('utf-8', { fatal: false })
        .decode(bytes.subarray(0, Math.min(bytes.length, 512)))
        .toLowerCase();
    return head.includes('<svg');
}

/* Native apply_effects (host_render.c): HSL hue/saturation, then brightness. */
function applyEffectsToPixels(data, hue, saturation, brightness) {
    const needsColor = hue !== 0 || saturation !== 1;
    const needsBrightness = brightness !== 0;
    if (!needsColor && !needsBrightness) return;
    for (let i = 0; i < data.length; i += 4) {
        let r = data[i];
        let g = data[i + 1];
        let b = data[i + 2];
        if (needsColor) {
            let rr = r / 255;
            let gg = g / 255;
            let bb = b / 255;
            const maxv = rr > gg ? (rr > bb ? rr : bb) : (gg > bb ? gg : bb);
            const minv = rr < gg ? (rr < bb ? rr : bb) : (gg < bb ? gg : bb);
            const l = (maxv + minv) * 0.5;
            let h = 0;
            let s = 0;
            if (maxv > minv) {
                const d = maxv - minv;
                s = l > 0.5 ? d / (2 - maxv - minv) : d / (maxv + minv);
                if (maxv === rr) h = (gg - bb) / d + (gg < bb ? 6 : 0);
                else if (maxv === gg) h = (bb - rr) / d + 2;
                else h = (rr - gg) / d + 4;
                h /= 6;
            }
            h += hue;
            h = h - Math.floor(h);
            s = clamp(s * saturation, 0, 1);
            const q = l < 0.5 ? l * (1 + s) : l + s - l * s;
            const p = 2 * l - q;
            const t = [h + 1 / 3, h, h - 1 / 3];
            const out = [0, 0, 0];
            for (let k = 0; k < 3; k++) {
                let tv = t[k];
                if (tv < 0) tv += 1;
                if (tv > 1) tv -= 1;
                let v;
                if (tv < 1 / 6) v = p + (q - p) * 6 * tv;
                else if (tv < 1 / 2) v = q;
                else if (tv < 2 / 3) v = p + (q - p) * (2 / 3 - tv) * 6;
                else v = p;
                out[k] = v * 255;
            }
            r = out[0];
            g = out[1];
            b = out[2];
        }
        if (needsBrightness) {
            r = clamp(r + brightness, 0, 255);
            g = clamp(g + brightness, 0, 255);
            b = clamp(b + brightness, 0, 255);
        }
        data[i] = clamp255(r);
        data[i + 1] = clamp255(g);
        data[i + 2] = clamp255(b);
    }
}

export class StageRenderer {
    constructor(canvas, meta) {
        this.canvas = canvas;
        this.meta = meta;
        this.stageW = meta.stageW > 0 ? meta.stageW : STAGE_W;
        this.stageH = meta.stageH > 0 ? meta.stageH : STAGE_H;
        this.width = Math.round(this.stageW);
        this.height = Math.round(this.stageH);
        canvas.width = this.width;
        canvas.height = this.height;
        this.ctx = canvas.getContext('2d', { alpha: false });
        this.penCanvas = document.createElement('canvas');
        this.penCanvas.width = this.width;
        this.penCanvas.height = this.height;
        this.penCtx = this.penCanvas.getContext('2d');
        this.penCtx.lineCap = 'round';
        this.penCtx.lineJoin = 'round';
        this.penCtx.globalCompositeOperation = 'source-over';
        this.penHasInk = false;
        this.penStyleKey = '';
        this.penStyle = '';
        this.penStyles = new Map();
        this.bubbleCache = new Map();
        this.stampTarget = {};
        this.images = new Map();
        this.effectCache = new Map();
        this.defsByName = new Map();
        this.defIndexByName = new Map();
        for (let i = 0; i < meta.targets.length; i++) {
            const def = meta.targets[i];
            if (!this.defsByName.has(def.name)) {
                this.defsByName.set(def.name, def);
                this.defIndexByName.set(def.name, i);
            }
        }
        this.missing = new Set();
    }

    async loadAssets(assets) {
        const wanted = new Map();
        for (const target of this.meta.targets) {
            for (const costume of target.costumes) {
                if (!costume.asset) continue;
                const bytes = assets.get(costume.asset) ?? assets.get(assetBasename(costume.asset));
                if (bytes) wanted.set(costume.asset, bytes);
            }
        }
        const jobs = [];
        for (const [name, bytes] of wanted) {
            jobs.push(this.loadImage(name, bytes).then((entry) => {
                if (entry) {
                    this.images.set(name, entry);
                    this.images.set(assetBasename(name), entry);
                }
            }));
        }
        await Promise.all(jobs);
    }

    async loadImage(name, bytes) {
        const svg = isSvgAsset(name, bytes);
        const blob = new Blob([bytes], { type: mimeForAsset(name) });
        const url = URL.createObjectURL(blob);
        try {
            const img = new Image();
            img.decoding = 'async';
            img.src = url;
            await img.decode();
            let w = img.naturalWidth;
            let h = img.naturalHeight;
            if (!w || !h) {
                w = 300;
                h = 150;
            }
            // Rasterise once at the costume's natural size, like the native
            // host's nanosvg pass at scale 1, so scaled sprites sample the
            // same source bitmap instead of re-rasterising per draw.
            const canvas = document.createElement('canvas');
            canvas.width = w;
            canvas.height = h;
            const ctx = canvas.getContext('2d');
            ctx.drawImage(img, 0, 0, w, h);
            return { canvas, width: w, height: h, isVector: svg, name };
        } catch (err) {
            console.warn(`renderer: failed to load costume ${name}:`, err);
            return null;
        } finally {
            URL.revokeObjectURL(url);
        }
    }

    getImage(assetName) {
        return this.images.get(assetName) ?? this.images.get(assetBasename(assetName)) ?? null;
    }

    getEffectImage(assetName, entry, hue, saturation, brightness) {
        if (hue === 0 && saturation === 1 && brightness === 0) {
            return entry.canvas;
        }
        const key = `${assetName}|${hue}|${saturation}|${brightness}`;
        const cached = this.effectCache.get(key);
        if (cached) return cached;
        const canvas = document.createElement('canvas');
        canvas.width = entry.width;
        canvas.height = entry.height;
        const ctx = canvas.getContext('2d');
        ctx.drawImage(entry.canvas, 0, 0);
        const imageData = ctx.getImageData(0, 0, entry.width, entry.height);
        applyEffectsToPixels(imageData.data, hue, saturation, brightness);
        ctx.putImageData(imageData, 0, 0);
        if (this.effectCache.size >= 64) {
            const oldest = this.effectCache.keys().next().value;
            this.effectCache.delete(oldest);
        }
        this.effectCache.set(key, canvas);
        return canvas;
    }

    clearPen() {
        this.penCtx.clearRect(0, 0, this.width, this.height);
        this.penHasInk = false;
    }

    resetPen() {
        this.clearPen();
    }

    penStyleFor(color, alpha) {
        const a = clamp(alpha, 0, 1);
        const key = `${color}|${a}`;
        if (key === this.penStyleKey) return this.penStyle;
        let style = this.penStyles.get(key);
        if (style === undefined) {
            const r = (color >> 16) & 0xff;
            const g = (color >> 8) & 0xff;
            const b = color & 0xff;
            style = `rgba(${r},${g},${b},${a})`;
            if (this.penStyles.size >= 256) this.penStyles.clear();
            this.penStyles.set(key, style);
        }
        this.penStyleKey = key;
        this.penStyle = style;
        return style;
    }

    penSegment(x1, y1, x2, y2, color, width, alpha) {
        const snap = (width === 1 || width === 3) ? 0.5 : 0;
        const sx1 = this.stageW * 0.5 + x1 + snap;
        const sy1 = this.stageH * 0.5 - y1 - snap;
        const sx2 = this.stageW * 0.5 + x2 + snap;
        const sy2 = this.stageH * 0.5 - y2 - snap;
        const ctx = this.penCtx;
        const style = this.penStyleFor(color, alpha);
        ctx.strokeStyle = style;
        ctx.fillStyle = style;
        if (x1 === x2 && y1 === y2) {
            // A dot is a zero-length line: a disc whose 50% coverage contour
            // sits at radius width/2, matching the native round-cap profile.
            ctx.beginPath();
            ctx.arc(sx1, sy1, Math.max(width * 0.5, 0), 0, Math.PI * 2);
            ctx.fill();
        } else {
            ctx.lineWidth = width > 0 ? width : 1;
            ctx.beginPath();
            ctx.moveTo(sx1, sy1);
            ctx.lineTo(sx2, sy2);
            ctx.stroke();
        }
        this.penHasInk = true;
    }

    drawStampOp(op, targets) {
        const target = targets[op.target];
        if (!target) return;
        const def = this.defsByName.get(target.name);
        if (!def) return;
        const stamp = this.stampTarget;
        stamp.name = target.name;
        stamp.clone = target.clone;
        stamp.x = op.x;
        stamp.y = op.y;
        stamp.direction = op.direction;
        stamp.size = op.size;
        stamp.visible = true;
        stamp.costume = op.costume > 0 ? op.costume : target.costume;
        stamp.ghost = target.ghost;
        stamp.brightness = target.brightness;
        stamp.saturation = target.saturation;
        stamp.hue = target.hue;
        stamp.effectMask = target.effectMask;
        this.drawTarget(this.penCtx, stamp, def, false);
        this.penHasInk = true;
    }

    /* Draws a frame's pen ops. Opaque runs of the same style share one path
     * and one fill/stroke call; translucent ops stay separate so overlapping
     * segments composite exactly as before. */
    drawPenOps(ops, targets) {
        const ctx = this.penCtx;
        const halfW = this.stageW * 0.5;
        const halfH = this.stageH * 0.5;
        const n = ops.length;
        let i = 0;
        while (i < n) {
            const op = ops[i];
            const kind = op.op;
            if (kind === 'clear') {
                this.clearPen();
                i++;
                continue;
            }
            if (kind === 'stamp') {
                this.drawStampOp(op, targets);
                i++;
                continue;
            }
            if (kind !== 'line' && kind !== 'dot') {
                // Pen text has no native rasteriser yet; skip like the host.
                i++;
                continue;
            }
            const color = op.color;
            const size = op.size;
            const alpha = op.alpha ?? 1;
            const snap = (size === 1 || size === 3) ? 0.5 : 0;
            const opaque = alpha >= 1;
            const isDot = kind === 'dot' || (op.x1 === op.x2 && op.y1 === op.y2);
            const style = this.penStyleFor(color, alpha);
            if (isDot) {
                const radius = Math.max(size * 0.5, 0);
                const sx = halfW + (op.x1 ?? op.x ?? 0) + snap;
                const sy = halfH - (op.y1 ?? op.y ?? 0) - snap;
                if (this.dotOffscreen(sx, sy, radius)) {
                    i++;
                    continue;
                }
                if (this.dotCoversStage(sx, sy, radius)) {
                    ctx.fillStyle = style;
                    ctx.fillRect(0, 0, this.width, this.height);
                    this.penHasInk = true;
                    i++;
                    continue;
                }
                ctx.fillStyle = style;
                ctx.beginPath();
                if (opaque) {
                    let j = i;
                    while (j < n) {
                        const o = ops[j];
                        if (o.op !== 'dot' && !(o.op === 'line' && o.x1 === o.x2 && o.y1 === o.y2)) break;
                        if (o.color !== color || o.size !== size || (o.alpha ?? 1) < 1) break;
                        const osx = halfW + (o.x1 ?? o.x ?? 0) + snap;
                        const osy = halfH - (o.y1 ?? o.y ?? 0) - snap;
                        if (this.dotOffscreen(osx, osy, radius)) {
                            j++;
                            continue;
                        }
                        if (this.dotCoversStage(osx, osy, radius)) break;
                        ctx.moveTo(osx + radius, osy);
                        ctx.arc(osx, osy, radius, 0, Math.PI * 2);
                        j++;
                    }
                    ctx.fill();
                    i = j;
                } else {
                    ctx.arc(sx, sy, radius, 0, Math.PI * 2);
                    ctx.fill();
                    i++;
                }
                this.penHasInk = true;
                continue;
            }
            const lineWidth = size > 0 ? size : 1;
            const half = lineWidth * 0.5;
            const sx1 = halfW + op.x1 + snap;
            const sy1 = halfH - op.y1 - snap;
            const sx2 = halfW + op.x2 + snap;
            const sy2 = halfH - op.y2 - snap;
            if (this.lineOffscreen(sx1, sy1, sx2, sy2, half)) {
                i++;
                continue;
            }
            ctx.strokeStyle = style;
            ctx.lineWidth = lineWidth;
            ctx.beginPath();
            if (opaque) {
                let j = i;
                while (j < n) {
                    const o = ops[j];
                    if (o.op !== 'line') break;
                    if (o.x1 === o.x2 && o.y1 === o.y2) break;
                    if (o.color !== color || o.size !== size || (o.alpha ?? 1) < 1) break;
                    const ox1 = halfW + o.x1 + snap;
                    const oy1 = halfH - o.y1 - snap;
                    const ox2 = halfW + o.x2 + snap;
                    const oy2 = halfH - o.y2 - snap;
                    if (this.lineOffscreen(ox1, oy1, ox2, oy2, half)) {
                        j++;
                        continue;
                    }
                    ctx.moveTo(ox1, oy1);
                    ctx.lineTo(ox2, oy2);
                    j++;
                }
                ctx.stroke();
                i = j;
            } else {
                ctx.moveTo(sx1, sy1);
                ctx.lineTo(sx2, sy2);
                ctx.stroke();
                i++;
            }
            this.penHasInk = true;
        }
    }

    dotOffscreen(sx, sy, radius) {
        return sx + radius < 0 || sx - radius > this.width ||
            sy + radius < 0 || sy - radius > this.height;
    }

    dotCoversStage(sx, sy, radius) {
        const dx = Math.max(sx, this.width - sx);
        const dy = Math.max(sy, this.height - sy);
        return dx * dx + dy * dy <= radius * radius;
    }

    lineOffscreen(x1, y1, x2, y2, half) {
        return Math.max(x1, x2) + half < 0 || Math.min(x1, x2) - half > this.width ||
            Math.max(y1, y2) + half < 0 || Math.min(y1, y2) - half > this.height;
    }

    applyPenOps(frame) {
        const ops = frame.penOps;
        if (!ops || ops.length === 0) return;
        if (frame.penCumulative) this.clearPen();
        this.drawPenOps(ops, frame.targets);
    }

    drawTarget(ctx, target, def, isStage) {
        if (!target.visible) return;
        const costumeIndex = target.costume - 1;
        if (costumeIndex < 0 || costumeIndex >= def.costumes.length) return;
        const costume = def.costumes[costumeIndex];
        const entry = this.getImage(costume.asset);
        if (!entry) {
            if (!this.missing.has(costume.asset)) {
                this.missing.add(costume.asset);
                console.warn(`renderer: missing costume asset ${costume.asset} (${def.name}/${costume.name})`);
            }
            return;
        }
        const logicalW = costume.w > 0 ? costume.w : entry.width / costume.resolution;
        const logicalH = costume.h > 0 ? costume.h : entry.height / costume.resolution;
        if (!(logicalW > 0) || !(logicalH > 0)) return;
        const sizeFactor = target.size / 100;
        const drawW = logicalW * sizeFactor;
        const drawH = logicalH * sizeFactor;
        let direction = target.direction;
        if (direction > 180) direction -= 360;
        else if (direction < -180) direction += 360;
        let mirror = false;
        let angle = 0;
        if (!isStage) {
            switch (def.rotationStyle) {
            case 1:
                mirror = direction < 0;
                angle = 0;
                break;
            case 2:
                angle = 0;
                break;
            default:
                angle = (direction - 90) * Math.PI / 180;
                break;
            }
        }
        const originX = this.stageW * 0.5 + target.x;
        const originY = this.stageH * 0.5 - target.y;
        const deltaX = (costume.cx - logicalW * 0.5) * sizeFactor;
        const deltaY = (costume.cy - logicalH * 0.5) * sizeFactor;
        const cosA = Math.cos(angle);
        const sinA = Math.sin(angle);
        const rotDx = deltaX * cosA - deltaY * sinA;
        const rotDy = deltaX * sinA + deltaY * cosA;
        let ox = originX - rotDx;
        const oy = originY - rotDy;
        if (mirror) ox = originX + rotDx;

        const mask = target.effectMask ?? 0;
        const ghostSet = (mask & FX_GHOST) !== 0 || (target.ghost ?? 0) !== 0;
        const brightnessSet = (mask & FX_BRIGHTNESS) !== 0 || (target.brightness ?? 0) !== 0;
        const saturationSet = (mask & FX_SATURATION) !== 0 || (target.saturation ?? 0) !== 0;
        const colorSet = (mask & FX_COLOR) !== 0 || (target.hue ?? 0) !== 0;
        const alpha = ghostSet ? clamp(1 - (target.ghost ?? 0) / 100, 0, 1) : 1;
        if (alpha <= 0) return;
        const brightness = brightnessSet ? (target.brightness ?? 0) * 2.55 : 0;
        const saturation = saturationSet ? clamp(1 + (target.saturation ?? 0) / 100, 0, 3) : 1;
        const hue = colorSet ? (target.hue ?? 0) * 0.005 : 0;
        const image = this.getEffectImage(costume.asset, entry, hue, saturation, brightness);
        if (angle === 0 && !mirror && alpha === 1 && image === entry.canvas && entry.isVector) {
            ctx.drawImage(image, ox - drawW * 0.5, oy - drawH * 0.5, drawW, drawH);
            return;
        }

        ctx.save();
        ctx.globalAlpha = alpha;
        ctx.imageSmoothingEnabled = entry.isVector;
        ctx.translate(ox, oy);
        if (angle !== 0) ctx.rotate(angle);
        if (mirror) ctx.scale(-1, 1);
        ctx.drawImage(image, -drawW * 0.5, -drawH * 0.5, drawW, drawH);
        ctx.restore();
    }

    wrapText(ctx, text, maxWidth) {
        const lines = [];
        const paragraphs = String(text).split(/\r?\n/);
        for (const paragraph of paragraphs) {
            if (paragraph === '') {
                lines.push('');
                continue;
            }
            const words = paragraph.split(' ');
            let line = '';
            for (const word of words) {
                const candidate = line === '' ? word : line + ' ' + word;
                if (ctx.measureText(candidate).width <= maxWidth) {
                    line = candidate;
                    continue;
                }
                if (line !== '') {
                    lines.push(line);
                    line = '';
                }
                if (ctx.measureText(word).width <= maxWidth) {
                    line = word;
                    continue;
                }
                // A single word wider than the bubble breaks by character.
                let chunk = '';
                for (const ch of word) {
                    if (chunk !== '' && ctx.measureText(chunk + ch).width > maxWidth) {
                        lines.push(chunk);
                        chunk = ch;
                    } else {
                        chunk += ch;
                    }
                }
                line = chunk;
            }
            lines.push(line);
        }
        return lines;
    }

    drawBubble(ctx, target, text, think) {
        if (text === null || text === undefined || text === '') return;
        const fontPx = 14;
        const pad = 8;
        const maxTextW = 180;
        const lineHeight = 16;
        ctx.save();
        ctx.font = `${fontPx}px "Segoe UI", "Helvetica Neue", Arial, sans-serif`;
        ctx.textBaseline = 'top';
        ctx.textAlign = 'left';
        let layout = this.bubbleCache.get(text);
        if (!layout) {
            const wrapped = this.wrapText(ctx, text, maxTextW);
            let width = 0;
            for (const line of wrapped) {
                const w = ctx.measureText(line).width;
                if (w > width) width = w;
            }
            layout = { lines: wrapped, textW: Math.ceil(width) };
            if (this.bubbleCache.size >= 64) this.bubbleCache.clear();
            this.bubbleCache.set(text, layout);
        }
        const lines = layout.lines;
        const textW = layout.textW;
        const textH = lines.length * lineHeight;
        if (textW <= 0 || textH <= 0) {
            ctx.restore();
            return;
        }
        const bubbleW = textW + pad * 2;
        const bubbleH = textH + pad * 2;
        const left = this.stageW * 0.5 + target.x;
        const top = this.stageH * 0.5 - target.y;
        let bx = Math.trunc(left - bubbleW / 2);
        let by = Math.trunc(top - bubbleH - 12);
        if (bx + bubbleW > this.width - 4) bx = this.width - bubbleW - 4;
        if (bx < 4) bx = 4;
        if (by < 4) by = 4;

        ctx.fillStyle = '#000000';
        ctx.fillRect(bx - 1, by - 1, bubbleW + 2, bubbleH + 2);
        ctx.fillStyle = '#ffffff';
        ctx.fillRect(bx, by, bubbleW, bubbleH);
        const tailW = 10;
        const tailH = 8;
        const tailX = bx + Math.trunc(bubbleW / 2) - Math.trunc(tailW / 2);
        if (!think) {
            for (let row = 0; row < tailH; row++) {
                const inset = Math.trunc(row * tailW / (tailH * 2));
                ctx.fillRect(tailX + inset, by + bubbleH + 1 + row, tailW - inset * 2, 1);
            }
        } else {
            for (let dot = 0; dot < 3; dot++) {
                let radius = 3 - dot;
                if (radius < 1) radius = 1;
                const dotX = tailX + Math.trunc(tailW / 2) + (dot - 1) * radius;
                const dotY = by + bubbleH + 1 + dot * 4;
                ctx.fillRect(dotX - radius, dotY, radius * 2, radius * 2);
            }
        }
        ctx.fillStyle = '#000000';
        for (let i = 0; i < lines.length; i++) {
            ctx.fillText(lines[i], bx + pad, by + pad + i * lineHeight);
        }
        ctx.restore();
    }

    render(frame) {
        const ctx = this.ctx;
        const targets = frame.targets || [];
        // Opaque white stage under-layer, as scratch-render clears to white.
        ctx.setTransform(1, 0, 0, 1, 0, 0);
        ctx.globalAlpha = 1;
        ctx.globalCompositeOperation = 'source-over';
        ctx.fillStyle = '#ffffff';
        ctx.fillRect(0, 0, this.width, this.height);

        // Backdrop (target 0).
        if (targets.length > 0) {
            const stage = targets[0];
            const def = this.defsByName.get(stage.name);
            if (def) this.drawTarget(ctx, stage, def, true);
        }

        // Pen layer between backdrop and sprites.
        this.applyPenOps(frame);
        if (this.penHasInk) {
            ctx.globalAlpha = 1;
            ctx.globalCompositeOperation = 'source-over';
            ctx.drawImage(this.penCanvas, 0, 0);
        }

        // Sprites and clones in frame order.
        for (let i = 1; i < targets.length; i++) {
            const target = targets[i];
            const def = this.defsByName.get(target.name);
            if (!def) continue;
            this.drawTarget(ctx, target, def, false);
        }

        // Bubbles last, over the composited stage.
        for (const target of targets) {
            if (target.say && target.visible) {
                this.drawBubble(ctx, target, target.say, target.sayKind === 2 || target.sayThink === true);
            }
        }
    }
}
