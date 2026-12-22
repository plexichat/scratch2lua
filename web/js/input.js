/*
 * Keyboard and mouse input for the browser host.
 *
 * Key names and mouse coordinates follow the native host
 * (src/host/host_main.c and src/host/tw/tw_mouse.c): letters a-z, digits 0-9,
 * "space", "enter", "shift" and the four arrow keys; mouse position in stage
 * coordinates clamped to the stage and rounded to three decimals.
 */

const CODE_KEYS = {
    Space: 'space',
    Enter: 'enter',
    NumpadEnter: 'enter',
    ShiftLeft: 'shift',
    ShiftRight: 'shift',
    ArrowLeft: 'left arrow',
    ArrowUp: 'up arrow',
    ArrowRight: 'right arrow',
    ArrowDown: 'down arrow',
};

function keyNameForEvent(event) {
    if (event.code) {
        if (CODE_KEYS[event.code]) return CODE_KEYS[event.code];
        if (event.code.startsWith('Key') && event.code.length === 4) {
            return event.code.slice(3).toLowerCase();
        }
        if (event.code.startsWith('Digit') && event.code.length === 6) {
            return event.code.slice(5);
        }
        if (event.code.startsWith('Numpad') && event.code.length === 7) {
            const ch = event.code.slice(6);
            if (ch >= '0' && ch <= '9') return ch;
        }
    }
    const key = event.key;
    if (!key) return null;
    if (key === ' ' || key === 'Spacebar') return 'space';
    if (key === 'Enter') return 'enter';
    if (key === 'Shift') return 'shift';
    if (key === 'ArrowLeft') return 'left arrow';
    if (key === 'ArrowUp') return 'up arrow';
    if (key === 'ArrowRight') return 'right arrow';
    if (key === 'ArrowDown') return 'down arrow';
    if (key.length === 1) {
        const lower = key.toLowerCase();
        if ((lower >= 'a' && lower <= 'z') || (lower >= '0' && lower <= '9')) return lower;
    }
    return null;
}

function jsRound(v) {
    return Math.floor(v + 0.5);
}

export class InputState {
    constructor(canvas, stageW = 480, stageH = 360) {
        this.canvas = canvas;
        this.stageW = stageW;
        this.stageH = stageH;
        this.keys = new Set();
        this.mouseX = 0;
        this.mouseY = 0;
        this.mouseDown = false;
        this.clickPending = false;
        this.attached = false;
        this.onKeyChange = null;
    }

    attach() {
        if (this.attached) return;
        this.attached = true;
        this._onKeyDown = (event) => {
            if (isEditableTarget(event.target)) return;
            const name = keyNameForEvent(event);
            if (!name) return;
            if (event.code === 'Space' || event.code.startsWith('Arrow')) {
                event.preventDefault();
            }
            if (!this.keys.has(name)) {
                this.keys.add(name);
                if (this.onKeyChange) this.onKeyChange(name, true);
            }
        };
        this._onKeyUp = (event) => {
            if (isEditableTarget(event.target)) return;
            const name = keyNameForEvent(event);
            if (!name) return;
            if (this.keys.delete(name) && this.onKeyChange) {
                this.onKeyChange(name, false);
            }
        };
        this._onBlur = () => {
            this.keys.clear();
            this.mouseDown = false;
        };
        window.addEventListener('keydown', this._onKeyDown);
        window.addEventListener('keyup', this._onKeyUp);
        window.addEventListener('blur', this._onBlur);

        const updateMouse = (event) => {
            const rect = this.canvas.getBoundingClientRect();
            if (rect.width <= 0 || rect.height <= 0) return;
            const clientX = event.clientX - rect.left;
            const clientY = event.clientY - rect.top;
            const sx = this.stageW * ((clientX / rect.width) - 0.5);
            const sy = -this.stageH * ((clientY / rect.height) - 0.5);
            this.mouseX = jsRound(Math.max(-this.stageW / 2, Math.min(this.stageW / 2, sx)) * 1000) / 1000;
            this.mouseY = jsRound(Math.max(-this.stageH / 2, Math.min(this.stageH / 2, sy)) * 1000) / 1000;
        };
        this._onPointerMove = (event) => updateMouse(event);
        this._onPointerDown = (event) => {
            if (event.button !== undefined && event.button !== 0) return;
            updateMouse(event);
            this.mouseDown = true;
            this.clickPending = true;
            if (this.canvas.setPointerCapture) {
                try { this.canvas.setPointerCapture(event.pointerId); } catch (_) { /* ignore */ }
            }
            this.canvas.focus({ preventScroll: true });
            event.preventDefault();
        };
        this._onPointerUp = (event) => {
            if (event.button !== undefined && event.button !== 0) return;
            updateMouse(event);
            this.mouseDown = false;
        };
        this._onContextMenu = (event) => event.preventDefault();
        this.canvas.addEventListener('pointermove', this._onPointerMove);
        this.canvas.addEventListener('pointerdown', this._onPointerDown);
        window.addEventListener('pointerup', this._onPointerUp);
        window.addEventListener('pointercancel', this._onPointerUp);
        this.canvas.addEventListener('contextmenu', this._onContextMenu);
    }

    detach() {
        if (!this.attached) return;
        this.attached = false;
        window.removeEventListener('keydown', this._onKeyDown);
        window.removeEventListener('keyup', this._onKeyUp);
        window.removeEventListener('blur', this._onBlur);
        this.canvas.removeEventListener('pointermove', this._onPointerMove);
        this.canvas.removeEventListener('pointerdown', this._onPointerDown);
        window.removeEventListener('pointerup', this._onPointerUp);
        window.removeEventListener('pointercancel', this._onPointerUp);
        this.canvas.removeEventListener('contextmenu', this._onContextMenu);
    }

    setKey(name, down) {
        if (down) this.keys.add(name);
        else this.keys.delete(name);
    }

    setMouse(x, y, down) {
        this.mouseX = x;
        this.mouseY = y;
        if (down !== undefined) this.mouseDown = !!down;
    }

    click() {
        this.clickPending = true;
    }

    /* Input snapshot for one engine step; the click flag is consumed. */
    snapshot() {
        const snap = {
            keys: Array.from(this.keys),
            mouseX: this.mouseX,
            mouseY: this.mouseY,
            mouseDown: this.mouseDown,
            click: this.clickPending,
        };
        this.clickPending = false;
        return snap;
    }
}

function isEditableTarget(target) {
    if (!target || !target.tagName) return false;
    const tag = target.tagName.toLowerCase();
    return tag === 'input' || tag === 'textarea' || tag === 'select' || target.isContentEditable;
}
