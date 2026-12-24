// Bounded teardown for ref-capture.
//
// Playwright's browser.close() waits for the browser process to answer and
// exit; a wedged GPU or renderer process can leave it pending forever, and
// Playwright's fallback kill runs `taskkill /T /F`, which can hang on Windows.
// The capture launches the browser with launchServer() so it holds the browser
// process handle and can terminate it directly.

export const CLOSE_TIMEOUT_MS = 15000;

export async function closeBrowser (browser, browserServer, timeoutMs = CLOSE_TIMEOUT_MS) {
    const proc = browserServer && typeof browserServer.process === 'function' ? browserServer.process() : null;
    let timer;
    try {
        if (browser) {
            const closing = Promise.resolve().then(() => browser.close()).catch(() => {});
            await Promise.race([
                closing,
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
