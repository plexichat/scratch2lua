'use strict';

const { normalizeNumber, normalizeValue } = require('./cli');

function globMatch(pattern, name) {
    let patternIndex = 0;
    let nameIndex = 0;
    let starIndex = -1;
    let matchIndex = 0;
    while (nameIndex < name.length) {
        if (patternIndex < pattern.length && pattern[patternIndex] === name[nameIndex]) {
            patternIndex++;
            nameIndex++;
        } else if (patternIndex < pattern.length && pattern[patternIndex] === '*') {
            starIndex = patternIndex++;
            matchIndex = nameIndex;
        } else if (starIndex !== -1) {
            patternIndex = starIndex + 1;
            nameIndex = ++matchIndex;
        } else {
            return false;
        }
    }
    while (patternIndex < pattern.length && pattern[patternIndex] === '*') patternIndex++;
    return patternIndex === pattern.length;
}

function matchesFilter(name, filter) {
    if (filter === 'all') return true;
    if (filter === 'none' || filter === '') return false;
    const patterns = String(filter).split(',').map(part => part.trim()).filter(Boolean);
    for (const pattern of patterns) {
        if (pattern === name || (pattern.includes('*') && globMatch(pattern, name))) {
            return true;
        }
    }
    return false;
}

function targetSnapshot(target, state) {
    const variables = [];
    const lists = [];
    for (const id of Object.keys(target.variables).sort()) {
        const variable = target.variables[id];
        if (!variable || variable.type === 'broadcast_msg') continue;
        const filter = variable.type === 'list' ? state.listsFilter : state.varsFilter;
        if (!matchesFilter(variable.name, filter)) continue;
        if (variable.type === 'list') {
            lists.push([variable.name, Array.isArray(variable.value) ?
                variable.value.map(normalizeValue) : []]);
        } else {
            variables.push([variable.name, normalizeValue(variable.value)]);
        }
    }
    const byName = (a, b) => (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0);
    variables.sort(byName);
    lists.sort(byName);

    const effects = [];
    if (target.effects) {
        for (const key of Object.keys(target.effects).sort()) {
            const value = normalizeNumber(target.effects[key]);
            if (value === 0 || value === null) continue;
            effects.push([key, value]);
        }
    }

    const bubble = target.getCustomState ? target.getCustomState('Scratch.looks') : null;
    const sayText = bubble && typeof bubble.text === 'string' ? bubble.text : '';
    const penState = target.getCustomState ? target.getCustomState('Scratch.pen') : null;

    const snapshot = {
        name: target.getName(),
        clone: !target.isOriginal,
        x: normalizeNumber(target.x),
        y: normalizeNumber(target.y),
        direction: normalizeNumber(target.direction),
        size: normalizeNumber(target.size),
        visible: !!target.visible,
        costume: target.currentCostume + 1,
        variables: Object.fromEntries(variables),
        lists: Object.fromEntries(lists)
    };
    if (state.fields === 'all') {
        snapshot.volume = normalizeNumber(target.volume);
        snapshot.effects = Object.fromEntries(effects);
        snapshot.say = sayText === '' ? null : sayText;
        snapshot.pen_down = !!(penState && penState.penDown);
    }
    return snapshot;
}

function orderedTargets(runtime) {
    const stage = runtime.targets.find(target => target.isStage);
    const executable = runtime.executableTargets || [];
    const executableIndex = new Map();
    executable.forEach((target, index) => executableIndex.set(target, index));
    const creationIndex = new Map();
    runtime.targets.forEach((target, index) => creationIndex.set(target, index));

    const originals = runtime.targets.filter(target => !target.isStage && target.isOriginal);
    originals.sort((a, b) => {
        const ai = executableIndex.has(a) ? executableIndex.get(a) : 1e9;
        const bi = executableIndex.has(b) ? executableIndex.get(b) : 1e9;
        if (ai !== bi) return ai - bi;
        return (creationIndex.get(a) || 0) - (creationIndex.get(b) || 0);
    });
    const clones = runtime.targets.filter(target => !target.isOriginal);
    clones.sort((a, b) => (creationIndex.get(a) || 0) - (creationIndex.get(b) || 0));
    return [stage].concat(originals, clones).filter(Boolean);
}

function snapshot(runtime, frame, state) {
    const mouse = runtime.ioDevices.mouse;
    const targets = orderedTargets(runtime).map(target => targetSnapshot(target, state));
    return {
        frame,
        targets,
        timer: normalizeNumber(runtime.ioDevices.clock.projectTimer()),
        answer: state.lastAnswer,
        mouse: {
            x: normalizeNumber(mouse.getScratchX()),
            y: normalizeNumber(mouse.getScratchY()),
            down: !!mouse.getIsDown()
        },
        clones: runtime.targets.filter(target => !target.isOriginal).length
    };
}

module.exports = {
    globMatch,
    matchesFilter,
    targetSnapshot,
    orderedTargets,
    snapshot
};
