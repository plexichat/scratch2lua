// Bounded teardown for ref-capture.
//
// Playwright's browser.close() waits for the browser process to answer and
// exit; a wedged GPU or renderer process can leave it pending forever, and
// Playwright's fallback kill runs `taskkill /T /F`, which can hang on Windows.
// The capture launches the browser with launchServer() so it holds the browser
// process handle: ask the browser to close, wait a bounded time for it to exit
// so its children shut down cleanly, then terminate the process directly.

export const CLOSE_TIMEOUT_MS = 15000;

export async function closeBrowser (browser, browserServer, timeoutMs = CLOSE_TIMEOUT_MS) {
    const proc = browserServer && typeof browserServer.process === 'function' ? browserServer.process() : null;
    let timer;
    try {
        if (browserServer && typeof browserServer.close === 'function') {
            await Promise.race([
                Promise.resolve().then(() => browserServer.close()).catch(() => {}),
                new Promise(resolve => { timer = setTimeout(resolve, timeoutMs); })
            ]);
        } else if (browser) {
            await Promise.race([
                Promise.resolve().then(() => browser.close()).catch(() => {}),
                new Promise(resolve => { timer = setTimeout(resolve, timeoutMs); })
            ]);
        }
    } finally {
        clearTimeout(timer);
        if (proc && proc.exitCode === null) {
            try {
                proc.kill('SIGKILL');
            } catch {
                // already gone
            }
        }
    }
}

export function closeServer (server) {
    if (!server) return;
    if (typeof server.closeAllConnections === 'function') server.closeAllConnections();
    server.close();
}
