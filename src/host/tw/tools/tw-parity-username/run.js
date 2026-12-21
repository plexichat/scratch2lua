#!/usr/bin/env node
/*
 * Parity harness for the username resolver.
 *
 * Loads TurboWarp's real scratch-vm, posts a username the way the packager
 * does, runs a real `sensing_username` block, and compares what the VM reports
 * with what src/host/tw/tw_username.c resolves for the same template.
 *
 * The packager's own expansion (packager.js:1492) is applied first:
 *
 *   template.replace(/#/g, () => Math.floor(Math.random() * 10))
 *
 * so the VM sees the expanded string and the C resolver sees the template.
 *
 * Usage:
 *   node run.js [--fixtures PATH] [--c-binary PATH] [--write-fixtures]
 *
 * Environment:
 *   TW_SCRATCH_VM   path to TurboWarp's scratch-vm checkout
 *                   (default: ~/.capy/work/ref/tw-scratch-vm)
 */

'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');
const { execFileSync } = require('child_process');

const here = __dirname;
const repoRoot = path.resolve(here, '..', '..', '..', '..', '..');

const args = process.argv.slice(2);
const option = (name, fallback) => {
    const at = args.indexOf(name);
    return at >= 0 && at + 1 < args.length ? args[at + 1] : fallback;
};

const fixturesPath = option('--fixtures', path.join(here, 'fixtures.json'));
const cBinary = option('--c-binary', path.join(repoRoot, 'build', 'host', 'test_username.exe'));
const writeFixtures = args.includes('--write-fixtures');
const vmRoot = process.env.TW_SCRATCH_VM || path.join(os.homedir(), '.capy', 'work', 'ref', 'tw-scratch-vm');

if (!fs.existsSync(path.join(vmRoot, 'src', 'virtual-machine.js'))) {
    console.error(`cannot find TurboWarp's scratch-vm at ${vmRoot}`);
    console.error('set TW_SCRATCH_VM to the checkout');
    process.exit(2);
}
if (!fs.existsSync(cBinary)) {
    console.error(`cannot find the C test binary at ${cBinary}`);
    console.error('build it first: cmake --build build/host');
    process.exit(2);
}

const VM = require(path.join(vmRoot, 'src', 'virtual-machine.js'));

/* A stage whose only script sets a variable to `sensing_username`. */
const project = {
    targets: [{
        isStage: true,
        name: 'Stage',
        variables: { v1: ['got', ''] },
        lists: {},
        broadcasts: {},
        blocks: {
            hat: {
                opcode: 'event_whenflagclicked', next: 'set', parent: null,
                inputs: {}, fields: {}, shadow: false, topLevel: true, x: 0, y: 0
            },
            set: {
                opcode: 'data_setvariableto', next: null, parent: 'hat',
                inputs: { VALUE: [3, 'uname', [10, '']] },
                fields: { VARIABLE: ['got', 'v1'] }, shadow: false, topLevel: false
            },
            uname: {
                opcode: 'sensing_username', next: null, parent: 'set',
                inputs: {}, fields: {}, shadow: false, topLevel: false
            }
        },
        comments: {}, currentCostume: 0, costumes: [], sounds: [], volume: 100, layerOrder: 0,
        tempo: 60, videoTransparency: 50, videoState: 'on', textToSpeechLanguage: null
    }],
    monitors: [], extensions: [], meta: { semver: '3.0.0', vm: '0.2.0', agent: '' }
};

const packagerExpand = template => template.replace(/#/g, () => Math.floor(Math.random() * 10));

/* '#' in a shape matches any decimal digit. */
const matchesShape = (value, shape) => {
    if (value.length !== shape.length) {
        return false;
    }
    for (let i = 0; i < shape.length; i++) {
        if (shape[i] === '#') {
            if (value[i] < '0' || value[i] > '9') {
                return false;
            }
        } else if (value[i] !== shape[i]) {
            return false;
        }
    }
    return true;
};

const runC = () => {
    const out = execFileSync(cBinary, ['--emit', fixturesPath], { encoding: 'utf8' });
    const values = new Map();
    for (const line of out.split(/\r?\n/)) {
        if (line === '') {
            continue;
        }
        const tab = line.indexOf('\t');
        if (tab < 0) {
            throw new Error(`unexpected --emit line: ${line}`);
        }
        values.set(line.slice(0, tab), line.slice(tab + 1));
    }
    return values;
};

const main = async () => {
    const fixtures = JSON.parse(fs.readFileSync(fixturesPath, 'utf8'));
    const vm = new VM();
    await vm.loadProject(JSON.stringify(project));
    const stage = vm.runtime.getTargetForStage();

    const runVm = (username, compiled) => {
        vm.setCompilerOptions({ enabled: compiled });
        vm.postIOData('userData', { username });
        stage.variables.v1.value = '';
        vm.greenFlag();
        vm.runtime._step();
        return String(stage.variables.v1.value);
    };

    let failures = 0;
    const fail = message => {
        console.log(`FAIL ${message}`);
        failures++;
    };
    const rows = [];
    const cValues = runC();

    for (const testCase of fixtures.cases) {
        const { name, template, kind } = testCase;
        const expanded = packagerExpand(template);
        const interpreted = runVm(expanded, false);
        const compiled = runVm(expanded, true);
        const cValue = cValues.get(name);

        if (cValue === undefined) {
            fail(`${name}: the C resolver emitted no value`);
            continue;
        }
        if (interpreted !== compiled) {
            fail(`${name}: the interpreter and the compiler disagree (${JSON.stringify(interpreted)} vs ${JSON.stringify(compiled)})`);
        }

        if (kind === 'fixed') {
            if (interpreted !== testCase.expected) {
                fail(`${name}: VM returned ${JSON.stringify(interpreted)}, expected ${JSON.stringify(testCase.expected)}`);
            }
            if (cValue !== interpreted) {
                fail(`${name}: C returned ${JSON.stringify(cValue)}, VM returned ${JSON.stringify(interpreted)}`);
            }
        } else if (kind === 'digits') {
            if (!matchesShape(interpreted, testCase.shape)) {
                fail(`${name}: VM returned ${JSON.stringify(interpreted)}, shape ${testCase.shape}`);
            }
            if (!matchesShape(cValue, testCase.shape)) {
                fail(`${name}: C returned ${JSON.stringify(cValue)}, shape ${testCase.shape}`);
            }
        } else if (kind === 'default') {
            /* TurboWarp keeps an explicitly empty name; our host substitutes
             * the packager default. Both sides are asserted, and the
             * divergence is the point of the case. */
            if (interpreted !== testCase.vm_expected) {
                fail(`${name}: VM returned ${JSON.stringify(interpreted)}, expected ${JSON.stringify(testCase.vm_expected)}`);
            }
            if (!matchesShape(cValue, testCase.shape)) {
                fail(`${name}: C returned ${JSON.stringify(cValue)}, shape ${testCase.shape}`);
            }
        } else if (kind === 'too_long') {
            if (interpreted !== expanded) {
                fail(`${name}: VM did not pass the long name through`);
            }
            if (cValue.length !== 63) {
                fail(`${name}: C returned ${cValue.length} bytes, expected the 63-byte field limit`);
            }
        } else {
            fail(`${name}: unknown kind ${kind}`);
        }

        if (writeFixtures) {
            testCase.vm_observed = interpreted;
        }
        rows.push({
            name,
            kind,
            template: template.length > 24 ? `${template.slice(0, 21)}...` : template,
            vm: interpreted.length > 24 ? `${interpreted.slice(0, 21)}...` : interpreted,
            c: cValue.length > 24 ? `${cValue.slice(0, 21)}...` : cValue,
            vmBytes: Buffer.byteLength(interpreted, 'utf8'),
            cBytes: Buffer.byteLength(cValue, 'utf8')
        });
    }

    if (writeFixtures) {
        fs.writeFileSync(fixturesPath, `${JSON.stringify(fixtures, null, 2)}\n`);
        console.log(`wrote ${fixturesPath}`);
    }

    const width = Math.max(...rows.map(row => row.name.length));
    console.log(`${'case'.padEnd(width)}  ${'kind'.padEnd(8)}  ${'vm'.padEnd(24)}  ${'c'.padEnd(24)}  bytes`);
    for (const row of rows) {
        console.log(`${row.name.padEnd(width)}  ${row.kind.padEnd(8)}  ${row.vm.padEnd(24)}  ${row.c.padEnd(24)}  ${row.vmBytes}/${row.cBytes}`);
    }

    if (failures !== 0) {
        console.log(`\n${failures} failure(s)`);
        process.exit(1);
    }
    console.log(`\nOK ${rows.length} cases: TurboWarp ${fixtures.reference.vm} and the C resolver agree`);
};

main().catch(error => {
    console.error(error);
    process.exit(1);
});
