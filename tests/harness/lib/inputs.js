'use strict';

const fs = require('fs');
const { die } = require('./cli');

function loadInputs(opts) {
    let file = opts.inputs;
    if (!file) {
        const sidecar = opts.project.replace(/\.sb3$/i, '.inputs.json');
        if (fs.existsSync(sidecar)) file = sidecar;
    }
    if (!file) return {keys: [], mouse: [], answers: [], clicks: [], username: [], loudness: []};
    let parsed;
    try {
        parsed = JSON.parse(fs.readFileSync(file, 'utf8'));
    } catch (err) {
        die(`cannot read inputs ${file}: ${err.message}`);
    }
    const asArray = value => (Array.isArray(value) ? value.slice() : []);
    return {
        keys: asArray(parsed.keys),
        mouse: asArray(parsed.mouse),
        answers: asArray(parsed.answers),
        clicks: asArray(parsed.clicks),
        username: asArray(parsed.username),
        loudness: asArray(parsed.loudness)
    };
}

const DOM_KEYS = {
    'space': ' ',
    'left arrow': 'ArrowLeft',
    'up arrow': 'ArrowUp',
    'right arrow': 'ArrowRight',
    'down arrow': 'ArrowDown',
    'enter': 'Enter'
};

function toDomKey(key) {
    const text = String(key);
    return DOM_KEYS[text.toLowerCase()] || text;
}

function mouseClientX(runtime, x) {
    return runtime.constructor.STAGE_WIDTH / 2 + Number(x);
}

function mouseClientY(runtime, y) {
    return runtime.constructor.STAGE_HEIGHT / 2 - Number(y);
}

function applyInputs(runtime, inputs, frame, state) {
    // A click is a one-frame mouse-down: release it at the next frame so the
    // reference and the Lua inputs.lua contract both see down=true then
    // down=false.
    while (state.pendingClickReleases.length > 0 &&
           state.pendingClickReleases[0] <= frame) {
        state.pendingClickReleases.shift();
        const mouse = runtime.ioDevices.mouse;
        mouse.postData({
            x: mouseClientX(runtime, mouse.getScratchX()),
            y: mouseClientY(runtime, mouse.getScratchY()),
            canvasWidth: runtime.constructor.STAGE_WIDTH,
            canvasHeight: runtime.constructor.STAGE_HEIGHT,
            isDown: false
        });
    }
    while (state.keyIndex < inputs.keys.length &&
           Number(inputs.keys[state.keyIndex].frame || 0) <= frame) {
        const event = inputs.keys[state.keyIndex++];
        runtime.ioDevices.keyboard.postData({
            key: toDomKey(event.key),
            isDown: event.down !== false
        });
    }
    while (state.mouseIndex < inputs.mouse.length &&
           Number(inputs.mouse[state.mouseIndex].frame || 0) <= frame) {
        const event = inputs.mouse[state.mouseIndex++];
        const data = {
            canvasWidth: runtime.constructor.STAGE_WIDTH,
            canvasHeight: runtime.constructor.STAGE_HEIGHT
        };
        if (event.x !== undefined) data.x = mouseClientX(runtime, Number(event.x));
        if (event.y !== undefined) data.y = mouseClientY(runtime, Number(event.y));
        if (event.down !== undefined) data.isDown = !!event.down;
        runtime.ioDevices.mouse.postData(data);
    }
    while (state.clickIndex < inputs.clicks.length &&
           Number(inputs.clicks[state.clickIndex].frame || 0) <= frame) {
        const event = inputs.clicks[state.clickIndex++];
        const data = {
            x: mouseClientX(runtime, Number(event.x || 0)),
            y: mouseClientY(runtime, Number(event.y || 0)),
            canvasWidth: runtime.constructor.STAGE_WIDTH,
            canvasHeight: runtime.constructor.STAGE_HEIGHT,
            isDown: true
        };
        runtime.ioDevices.mouse.postData(data);
        state.pendingClickReleases.push(frame + 1);
    }
    while (state.usernameIndex < inputs.username.length &&
           Number(inputs.username[state.usernameIndex].frame || 0) <= frame) {
        const event = inputs.username[state.usernameIndex++];
        runtime.ioDevices.userData.postData({
            username: String(event.username === undefined ? '' : event.username)
        });
    }
    while (state.loudnessIndex < inputs.loudness.length &&
           Number(inputs.loudness[state.loudnessIndex].frame || 0) <= frame) {
        const event = inputs.loudness[state.loudnessIndex++];
        state.loudness = Number(event.loudness);
    }
    while (state.answerIndex < inputs.answers.length) {
        const event = inputs.answers[state.answerIndex];
        const due = event.frame === undefined ? 0 : Number(event.frame);
        if (due > frame) break;
        if (state.pendingQuestions <= 0 && !event.force) break;
        state.answerIndex++;
        if (state.pendingQuestions > 0) state.pendingQuestions--;
        state.lastAnswer = String(event.answer === undefined ? '' : event.answer);
        runtime.emit('ANSWER', state.lastAnswer);
    }
    if (state.autoAnswer !== undefined && state.pendingQuestions > 0) {
        state.pendingQuestions--;
        state.lastAnswer = String(state.autoAnswer);
        runtime.emit('ANSWER', state.lastAnswer);
    }
}

module.exports = {
    loadInputs,
    toDomKey,
    mouseClientX,
    mouseClientY,
    applyInputs
};
