"use strict";
var __importDefault = (this && this.__importDefault) || function (mod) {
    return (mod && mod.__esModule) ? mod : { "default": mod };
};
Object.defineProperty(exports, "__esModule", { value: true });
const electron_1 = require("electron");
const child_process_1 = require("child_process");
const crypto_1 = __importDefault(require("crypto"));
const fs_1 = __importDefault(require("fs"));
const path_1 = __importDefault(require("path"));
const url_1 = require("url");
const isDev = process.env.NODE_ENV === 'development';
const BACKEND_HOST = '127.0.0.1';
const BACKEND_PORT = '8000';
const BACKEND_URL = `http://${BACKEND_HOST}:${BACKEND_PORT}`;
// Production UI origin. A privileged standard scheme gives the renderer a real origin
// (localStorage, fetch, relative /api URLs) instead of file://.
const APP_SCHEME = 'app';
const APP_HOST = 'cracked-oura';
const APP_ORIGIN = `${APP_SCHEME}://${APP_HOST}`;
const DEV_ORIGIN = 'http://localhost:5173';
const DIST_DIR = path_1.default.join(__dirname, '../dist');
const CONTENT_SECURITY_POLICY = "default-src 'self'; img-src 'self' data: blob:; style-src 'self' 'unsafe-inline'; script-src 'self'; " +
    "connect-src 'self'; frame-ancestors 'none'; base-uri 'self'; form-action 'self'";
// Random per launch. The backend accepts it as `Authorization: Bearer <token>`; it is added by the
// main process (protocol handler in prod, webRequest in dev) and never exposed to the renderer.
const launchToken = crypto_1.default.randomBytes(32).toString('base64url');
let mainWindow = null;
let pythonProcess = null;
let tray = null;
let isQuitting = false;
// --- Logging -------------------------------------------------------------------------------------
const MAX_LOG_BYTES = 5 * 1024 * 1024;
// The backend prints its one-time setup code to stderr; keep it (and our token) out of log files.
const SETUP_CODE_PATTERN = /\b[A-HJ-NP-Z2-9]{4}-[A-HJ-NP-Z2-9]{4}-[A-HJ-NP-Z2-9]{4}\b/g;
let logFilePath = null;
function redact(message) {
    return message.split(launchToken).join('[redacted]').replace(SETUP_CODE_PATTERN, '[redacted]');
}
function log(message) {
    const line = `[${new Date().toISOString()}] ${redact(message)}\n`;
    if (isDev)
        process.stdout.write(line);
    try {
        if (!logFilePath) {
            const dir = electron_1.app.getPath('logs');
            fs_1.default.mkdirSync(dir, { recursive: true });
            logFilePath = path_1.default.join(dir, 'main.log');
        }
        try {
            if (fs_1.default.statSync(logFilePath).size > MAX_LOG_BYTES) {
                fs_1.default.renameSync(logFilePath, `${logFilePath}.old`);
            }
        }
        catch {
            // No log file yet.
        }
        fs_1.default.appendFileSync(logFilePath, line, { mode: 0o600 });
    }
    catch (err) {
        console.error('Failed to write to log file', err);
    }
}
// --- URL helpers ---------------------------------------------------------------------------------
function isAppUrl(url) {
    try {
        const u = new URL(url);
        if (isDev)
            return u.origin === DEV_ORIGIN;
        // Node's URL reports origin "null" for custom schemes, so compare the parts.
        return u.protocol === `${APP_SCHEME}:` && u.host === APP_HOST;
    }
    catch {
        return false;
    }
}
function isAppOrigin(origin) {
    return origin.replace(/\/$/, '') === (isDev ? DEV_ORIGIN : APP_ORIGIN);
}
function openExternalIfSafe(url) {
    try {
        if (new URL(url).protocol === 'https:') {
            electron_1.shell.openExternal(url).catch((err) => log(`openExternal failed: ${err}`));
        }
    }
    catch {
        // Not a URL; ignore.
    }
}
// --- app:// protocol (production) ----------------------------------------------------------------
// Must run before the app is ready.
electron_1.protocol.registerSchemesAsPrivileged([
    { scheme: APP_SCHEME, privileges: { standard: true, secure: true, supportFetchAPI: true, stream: true } },
]);
// Hop-by-hop headers (Chromium refuses to forward some of them) plus credentials and origin
// details, which the main process replaces with the launch token.
const DROPPED_REQUEST_HEADERS = [
    'host', 'connection', 'keep-alive', 'proxy-connection', 'transfer-encoding', 'te', 'trailer', 'upgrade',
    'content-length', 'cookie', 'cookie2', 'authorization', 'origin', 'referer',
];
// The network stack has already decoded the body, so the length/encoding no longer apply.
const STRIPPED_RESPONSE_HEADERS = ['content-encoding', 'content-length', 'transfer-encoding', 'connection', 'set-cookie'];
function jsonResponse(status, detail) {
    return new Response(JSON.stringify({ detail }), {
        status,
        headers: { 'content-type': 'application/json', 'cache-control': 'no-store' },
    });
}
function backendIsRunning() {
    return pythonProcess !== null && pythonProcess.exitCode === null && pythonProcess.signalCode === null;
}
async function proxyToBackend(request, url) {
    const origin = request.headers.get('origin');
    if (origin !== null && origin !== APP_ORIGIN) {
        return jsonResponse(403, 'Cross-origin request rejected');
    }
    const headers = new Headers(request.headers);
    for (const name of DROPPED_REQUEST_HEADERS)
        headers.delete(name);
    headers.set('Authorization', `Bearer ${launchToken}`);
    const hasBody = request.method !== 'GET' && request.method !== 'HEAD' && request.body !== null;
    const init = {
        method: request.method,
        headers,
        credentials: 'omit',
        // Stream uploads (zip exports can be large) instead of buffering them in memory.
        ...(hasBody ? { body: request.body, duplex: 'half' } : {}),
    };
    const target = `${BACKEND_URL}${url.pathname}${url.search}`;
    // The backend takes a few seconds to start; retry body-less requests while it boots.
    const retryUntil = Date.now() + 20_000;
    let upstream;
    for (;;) {
        try {
            upstream = await electron_1.net.fetch(target, init);
            break;
        }
        catch (err) {
            if (hasBody || Date.now() > retryUntil || !backendIsRunning()) {
                log(`Backend request failed: ${request.method} ${url.pathname}: ${err}`);
                return jsonResponse(502, 'Backend unavailable');
            }
            await new Promise((resolve) => setTimeout(resolve, 250));
        }
    }
    const responseHeaders = new Headers(upstream.headers);
    for (const name of STRIPPED_RESPONSE_HEADERS)
        responseHeaders.delete(name);
    return new Response(upstream.body, {
        status: upstream.status,
        statusText: upstream.statusText,
        headers: responseHeaders,
    });
}
async function serveStatic(url) {
    let relative;
    try {
        relative = decodeURIComponent(url.pathname);
    }
    catch {
        return new Response('Bad request', { status: 400 });
    }
    if (relative === '/' || relative === '')
        relative = '/index.html';
    const filePath = path_1.default.resolve(DIST_DIR, `.${relative}`);
    const fromRoot = path_1.default.relative(DIST_DIR, filePath);
    if (relative.includes('\0') || fromRoot === '..' || fromRoot.startsWith(`..${path_1.default.sep}`) || path_1.default.isAbsolute(fromRoot)) {
        return new Response('Not found', { status: 404 });
    }
    try {
        if (!(await fs_1.default.promises.stat(filePath)).isFile())
            throw new Error('not a file');
    }
    catch {
        return new Response('Not found', { status: 404 });
    }
    const file = await electron_1.net.fetch((0, url_1.pathToFileURL)(filePath).toString());
    const headers = new Headers(file.headers);
    headers.set('X-Content-Type-Options', 'nosniff');
    if (filePath.endsWith('.html')) {
        headers.set('Content-Security-Policy', CONTENT_SECURITY_POLICY);
        headers.set('X-Frame-Options', 'DENY');
        headers.set('Referrer-Policy', 'no-referrer');
    }
    return new Response(file.body, { status: file.status, headers });
}
function registerAppProtocol() {
    electron_1.protocol.handle(APP_SCHEME, async (request) => {
        try {
            const url = new URL(request.url);
            if (url.host !== APP_HOST)
                return new Response('Not found', { status: 404 });
            if (url.pathname === '/api' || url.pathname.startsWith('/api/')) {
                return await proxyToBackend(request, url);
            }
            return await serveStatic(url);
        }
        catch (err) {
            log(`app:// handler error: ${err}`);
            return new Response('Internal error', { status: 500 });
        }
    });
}
// Dev: the renderer talks to the Vite dev server, which proxies /api to the backend.
function injectDevAuthHeader() {
    const urls = ['http://localhost:5173/api/*', 'http://127.0.0.1:5173/api/*'];
    electron_1.session.defaultSession.webRequest.onBeforeSendHeaders({ urls }, (details, callback) => {
        const u = new URL(details.url);
        if ((u.host === 'localhost:5173' || u.host === '127.0.0.1:5173') && u.pathname.startsWith('/api/')) {
            details.requestHeaders['Authorization'] = `Bearer ${launchToken}`;
        }
        callback({ requestHeaders: details.requestHeaders });
    });
}
// --- Hardening -----------------------------------------------------------------------------------
function applySessionPolicies() {
    const ses = electron_1.session.defaultSession;
    // Deny everything except clipboard writes from our own UI (the settings panel copies the layout JSON).
    ses.setPermissionRequestHandler((_wc, permission, callback, details) => {
        callback(permission === 'clipboard-sanitized-write' && isAppUrl(details.requestingUrl));
    });
    ses.setPermissionCheckHandler((_wc, permission, requestingOrigin) => {
        return permission === 'clipboard-sanitized-write' && isAppOrigin(requestingOrigin);
    });
    ses.setDevicePermissionHandler(() => false);
}
electron_1.app.on('web-contents-created', (_event, contents) => {
    contents.setWindowOpenHandler(({ url }) => {
        openExternalIfSafe(url);
        return { action: 'deny' };
    });
    const blockNavigation = (event) => {
        if (isAppUrl(event.url))
            return;
        event.preventDefault();
        openExternalIfSafe(event.url);
    };
    contents.on('will-navigate', blockNavigation);
    contents.on('will-redirect', blockNavigation);
    contents.on('will-attach-webview', (event) => event.preventDefault());
});
// --- Windows and tray ----------------------------------------------------------------------------
function createWindow() {
    const win = new electron_1.BrowserWindow({
        width: 1280,
        height: 800,
        webPreferences: {
            contextIsolation: true,
            nodeIntegration: false,
            sandbox: true,
            webSecurity: true,
        },
        backgroundColor: '#0f1115', // Match our dark theme
        show: false, // Don't show until ready
        title: 'Cracked Oura',
    });
    mainWindow = win;
    const startUrl = isDev ? DEV_ORIGIN : `${APP_ORIGIN}/index.html`;
    log(`Loading ${startUrl}`);
    win.loadURL(startUrl).catch((err) => log(`Failed to load ${startUrl}: ${err.message}`));
    win.once('ready-to-show', () => win.show());
    win.webContents.on('did-fail-load', (_event, errorCode, errorDescription) => {
        log(`Page load failed: ${errorCode} - ${errorDescription}`);
    });
    win.webContents.on('render-process-gone', (_event, details) => {
        log(`Renderer process gone. Reason: ${details.reason}`);
    });
    // Hide instead of close; the app keeps running in the tray.
    win.on('close', (event) => {
        if (!isQuitting) {
            event.preventDefault();
            win.hide();
        }
    });
    win.on('closed', () => {
        if (mainWindow === win)
            mainWindow = null;
    });
}
function showMainWindow() {
    if (!electron_1.app.isReady())
        return;
    if (!mainWindow || mainWindow.isDestroyed()) {
        createWindow(); // shown once ready-to-show fires
        return;
    }
    if (mainWindow.isMinimized())
        mainWindow.restore();
    mainWindow.show();
    mainWindow.focus();
}
function createTray() {
    // __dirname is frontend/dist-electron (inside app.asar in production).
    const iconPath = isDev ? path_1.default.join(__dirname, '../public/icon.png') : path_1.default.join(DIST_DIR, 'icon.png');
    let icon = electron_1.nativeImage.createFromPath(iconPath);
    if (icon.isEmpty()) {
        log(`Tray icon missing at ${iconPath}`);
    }
    else {
        icon = icon.resize({ width: 22, height: 22 }); // macOS tray size
    }
    tray = new electron_1.Tray(icon);
    tray.setToolTip('Cracked Oura');
    tray.setContextMenu(electron_1.Menu.buildFromTemplate([
        { label: 'Open Dashboard', click: showMainWindow },
        { type: 'separator' },
        {
            label: 'Quit',
            click: () => {
                isQuitting = true;
                electron_1.app.quit();
            },
        },
    ]));
    tray.on('double-click', showMainWindow);
}
// --- Backend process -----------------------------------------------------------------------------
function getBackendPath() {
    if (!isDev) {
        // Bundled by electron-builder into resources/backend/backend(.exe)
        const exe = process.platform === 'win32' ? 'backend.exe' : 'backend';
        return path_1.default.join(process.resourcesPath, 'backend', exe);
    }
    const venvRoot = path_1.default.join(__dirname, '../../backend/venv');
    return process.platform === 'win32'
        ? path_1.default.join(venvRoot, 'Scripts', 'python.exe')
        : path_1.default.join(venvRoot, 'bin', 'python');
}
function startPythonBackend() {
    const exePath = getBackendPath();
    const env = {
        ...process.env,
        CRACKED_OURA_API_TOKEN: launchToken,
        CRACKED_OURA_HOST: BACKEND_HOST,
        CRACKED_OURA_PORT: BACKEND_PORT,
    };
    log(`Starting backend (${isDev ? 'dev' : 'prod'}) from ${exePath}`);
    try {
        if (isDev) {
            pythonProcess = (0, child_process_1.spawn)(exePath, [
                '-m', 'uvicorn', 'backend.src.api.main:app',
                '--host', BACKEND_HOST,
                '--port', BACKEND_PORT,
                '--reload', '--reload-dir', 'backend',
            ], {
                cwd: path_1.default.join(__dirname, '../../'),
                env,
                stdio: 'inherit',
            });
        }
        else {
            if (!fs_1.default.existsSync(exePath))
                log(`Backend executable not found at ${exePath}`);
            pythonProcess = (0, child_process_1.spawn)(exePath, [], {
                cwd: path_1.default.dirname(exePath), // so the bundle finds its relative files
                env,
                stdio: ['ignore', 'pipe', 'pipe'],
            });
        }
    }
    catch (err) {
        log(`Failed to spawn backend: ${err}`);
        return;
    }
    const child = pythonProcess;
    log(`Backend spawned with PID ${child.pid ?? 'unknown'}`);
    child.stdout?.on('data', (data) => log(`[backend] ${data.toString().trim()}`));
    child.stderr?.on('data', (data) => log(`[backend] ${data.toString().trim()}`));
    child.on('error', (err) => log(`Backend process error: ${err.message}`));
    child.on('close', (code) => {
        log(`Backend exited with code ${code}${code ? ` (is port ${BACKEND_PORT} already in use?)` : ''}`);
    });
}
// --- App lifecycle -------------------------------------------------------------------------------
if (!electron_1.app.requestSingleInstanceLock()) {
    electron_1.app.quit();
}
else {
    electron_1.app.enableSandbox();
    electron_1.app.on('second-instance', showMainWindow);
    electron_1.app.whenReady().then(() => {
        applySessionPolicies();
        if (isDev) {
            injectDevAuthHeader();
        }
        else {
            registerAppProtocol();
        }
        startPythonBackend();
        createWindow();
        createTray();
    }).catch((err) => log(`Startup failed: ${err}`));
    electron_1.app.on('window-all-closed', () => {
        // Stay alive in the tray on every platform.
    });
    electron_1.app.on('activate', showMainWindow);
    electron_1.app.on('before-quit', () => {
        isQuitting = true;
    });
    electron_1.app.on('will-quit', () => {
        if (pythonProcess && pythonProcess.exitCode === null) {
            pythonProcess.kill();
        }
    });
}
