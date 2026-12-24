#!/usr/bin/env node
// Regression test for ref-capture teardown: a browser whose close() never
// settles must be killed after the deadline instead of hanging the capture.

import assert from 'node:assert/strict';
import { pathToFileURL } from 'node:url';
import { closeBrowser, closeServer } from '../../src/host/tools/ref-capture/teardown.mjs';

function fakeBrowser ({ close } = {}) {
    return { close: close || (() => Promise.resolve()) };
}

function fakeServer ({ exitCode = null, close } = {}) {
    const proc = {
        exitCode,
        signals: [],
        kill (signal) {
            this.signals.push(signal);
            this.exitCode = 0;
        }
    };
    const defaultClose = () => {
        proc.exitCode = 0;
        return Promise.resolve();
    };
    return { proc, process: () => proc, close: close || defaultClose };
}

export async function runTeardownSelfTest () {
    let checks = 0;

    {
        const server = fakeServer({ close: () => new Promise(() => {}) });
        const started = Date.now();
        await closeBrowser(fakeBrowser(), server, 40);
        const elapsed = Date.now() - started;
        assert.deepEqual(server.proc.signals, ['SIGKILL']);
        assert.ok(elapsed < 2000, `closeBrowser took ${elapsed}ms`);
        checks++;
    }

    {
        const server = fakeServer();
        await closeBrowser(fakeBrowser(), server, 40);
        assert.deepEqual(server.proc.signals, []);
        checks++;
    }

    {
        const server = fakeServer({ close: () => Promise.reject(new Error('close failed')) });
        await closeBrowser(fakeBrowser(), server, 40);
        assert.deepEqual(server.proc.signals, ['SIGKILL']);
        checks++;
    }

    {
        const server = fakeServer({ exitCode: 0 });
        await closeBrowser(fakeBrowser(), server, 40);
        assert.deepEqual(server.proc.signals, []);
        checks++;
    }

    {
        const browser = fakeBrowser({ close: () => new Promise(() => {}) });
        const started = Date.now();
        await closeBrowser(browser, null, 40);
        assert.ok(Date.now() - started < 2000);
        checks++;
    }

    {
        await closeBrowser(null, null, 40);
        checks++;
    }

    {
        const calls = [];
        const server = {
            closeAllConnections: () => calls.push('closeAllConnections'),
            close: () => calls.push('close')
        };
        closeServer(server);
        assert.deepEqual(calls, ['closeAllConnections', 'close']);
        checks++;
    }

    {
        const calls = [];
        closeServer({ close: () => calls.push('close') });
        assert.deepEqual(calls, ['close']);
        checks++;
    }

    return checks;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
    const checks = await runTeardownSelfTest();
    process.stdout.write(`teardown: ${checks} checks passed\n`);
}
