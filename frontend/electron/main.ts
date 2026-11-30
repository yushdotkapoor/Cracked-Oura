import { app, BrowserWindow, Menu, Tray, nativeImage, net, protocol, session, shell } from 'electron';
import { spawn, ChildProcess } from 'child_process';
import crypto from 'crypto';
import fs from 'fs';
import path from 'path';
import { pathToFileURL } from 'url';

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
const DIST_DIR = path.join(__dirname, '../dist');

const CONTENT_SECURITY_POLICY =
    "default-src 'self'; img-src 'self' data: blob:; style-src 'self' 'unsafe-inline'; script-src 'self'; " +
    "connect-src 'self'; frame-ancestors 'none'; base-uri 'self'; form-action 'self'";

// Random per launch. The backend accepts it as `Authorization: Bearer <token>`; it is added by the
// main process (protocol handler in prod, webRequest in dev) and never exposed to the renderer.
const launchToken = crypto.randomBytes(32).toString('base64url');

let mainWindow: BrowserWindow | null = null;
let pythonProcess: ChildProcess | null = null;
let tray: Tray | null = null;
let isQuitting = false;

// --- Logging -------------------------------------------------------------------------------------

const MAX_LOG_BYTES = 5 * 1024 * 1024;
// The backend prints its one-time setup code to stderr; keep it (and our token) out of log files.
const SETUP_CODE_PATTERN = /\b[A-HJ-NP-Z2-9]{4}-[A-HJ-NP-Z2-9]{4}-[A-HJ-NP-Z2-9]{4}\b/g;
let logFilePath: string | null = null;

function redact(message: string): string {
    return message.split(launchToken).join('[redacted]').replace(SETUP_CODE_PATTERN, '[redacted]');
}

function log(message: string) {
    const line = `[${new Date().toISOString()}] ${redact(message)}\n`;
    if (isDev) process.stdout.write(line);
    try {
        if (!logFilePath) {
            const dir = app.getPath('logs');
            fs.mkdirSync(dir, { recursive: true });
            logFilePath = path.join(dir, 'main.log');
        }
        try {
            if (fs.statSync(logFilePath).size > MAX_LOG_BYTES) {
                fs.renameSync(logFilePath, `${logFilePath}.old`);
            }
        } catch {
            // No log file yet.
        }
        fs.appendFileSync(logFilePath, line, { mode: 0o600 });
    } catch (err) {
        console.error('Failed to write to log file', err);
    }
}

// --- URL helpers ---------------------------------------------------------------------------------

function isAppUrl(url: string): boolean {
    try {
        const u = new URL(url);
        if (isDev) return u.origin === DEV_ORIGIN;
        // Node's URL reports origin "null" for custom schemes, so compare the parts.
        return u.protocol === `${APP_SCHEME}:` && u.host === APP_HOST;
    } catch {
        return false;
    }
}

function isAppOrigin(origin: string): boolean {
    return origin.replace(/\/$/, '') === (isDev ? DEV_ORIGIN : APP_ORIGIN);
}

function openExternalIfSafe(url: string) {
    try {
        if (new URL(url).protocol === 'https:') {
            shell.openExternal(url).catch((err) => log(`openExternal failed: ${err}`));
        }
    } catch {
        // Not a URL; ignore.
    }
}

// --- app:// protocol (production) ----------------------------------------------------------------

// Must run before the app is ready.
protocol.registerSchemesAsPrivileged([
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

function jsonResponse(status: number, detail: string): Response {
    return new Response(JSON.stringify({ detail }), {
        status,
        headers: { 'content-type': 'application/json', 'cache-control': 'no-store' },
    });
}

function backendIsRunning(): boolean {
    return pythonProcess !== null && pythonProcess.exitCode === null && pythonProcess.signalCode === null;
}

async function proxyToBackend(request: Request, url: URL): Promise<Response> {
    const origin = request.headers.get('origin');
    if (origin !== null && origin !== APP_ORIGIN) {
        return jsonResponse(403, 'Cross-origin request rejected');
    }

    const headers = new Headers(request.headers);
    for (const name of DROPPED_REQUEST_HEADERS) headers.delete(name);
    headers.set('Authorization', `Bearer ${launchToken}`);

    const hasBody = request.method !== 'GET' && request.method !== 'HEAD' && request.body !== null;
    const init: RequestInit & { duplex?: 'half' } = {
        method: request.method,
        headers,
        credentials: 'omit',
        // Stream uploads (zip exports can be large) instead of buffering them in memory.
        ...(hasBody ? { body: request.body, duplex: 'half' as const } : {}),
    };
    const target = `${BACKEND_URL}${url.pathname}${url.search}`;

    // The backend takes a few seconds to start; retry body-less requests while it boots.
    const retryUntil = Date.now() + 20_000;
    let upstream: Response;
    for (;;) {
        try {
            upstream = await net.fetch(target, init);
            break;
        } catch (err) {
            if (hasBody || Date.now() > retryUntil || !backendIsRunning()) {
                log(`Backend request failed: ${request.method} ${url.pathname}: ${err}`);
                return jsonResponse(502, 'Backend unavailable');
            }
            await new Promise((resolve) => setTimeout(resolve, 250));
        }
    }

    const responseHeaders = new Headers(upstream.headers);
    for (const name of STRIPPED_RESPONSE_HEADERS) responseHeaders.delete(name);
    return new Response(upstream.body, {
        status: upstream.status,
        statusText: upstream.statusText,
        headers: responseHeaders,
    });
}

async function serveStatic(url: URL): Promise<Response> {
    let relative: string;
    try {
        relative = decodeURIComponent(url.pathname);
    } catch {
        return new Response('Bad request', { status: 400 });
    }
    if (relative === '/' || relative === '') relative = '/index.html';

    const filePath = path.resolve(DIST_DIR, `.${relative}`);
    const fromRoot = path.relative(DIST_DIR, filePath);
    if (relative.includes('\0') || fromRoot === '..' || fromRoot.startsWith(`..${path.sep}`) || path.isAbsolute(fromRoot)) {
        return new Response('Not found', { status: 404 });
    }
    try {
        if (!(await fs.promises.stat(filePath)).isFile()) throw new Error('not a file');
    } catch {
        return new Response('Not found', { status: 404 });
    }

    const file = await net.fetch(pathToFileURL(filePath).toString());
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
    protocol.handle(APP_SCHEME, async (request) => {
        try {
            const url = new URL(request.url);
            if (url.host !== APP_HOST) return new Response('Not found', { status: 404 });
            if (url.pathname === '/api' || url.pathname.startsWith('/api/')) {
                return await proxyToBackend(request, url);
            }
            return await serveStatic(url);
        } catch (err) {
            log(`app:// handler error: ${err}`);
            return new Response('Internal error', { status: 500 });
        }
    });
}

// Dev: the renderer talks to the Vite dev server, which proxies /api to the backend.
function injectDevAuthHeader() {
    const urls = ['http://localhost:5173/api/*', 'http://127.0.0.1:5173/api/*'];
    session.defaultSession.webRequest.onBeforeSendHeaders({ urls }, (details, callback) => {
        const u = new URL(details.url);
        if ((u.host === 'localhost:5173' || u.host === '127.0.0.1:5173') && u.pathname.startsWith('/api/')) {
            details.requestHeaders['Authorization'] = `Bearer ${launchToken}`;
        }
        callback({ requestHeaders: details.requestHeaders });
    });
}

// --- Hardening -----------------------------------------------------------------------------------

function applySessionPolicies() {
    const ses = session.defaultSession;
    // Deny everything except clipboard writes from our own UI (the settings panel copies the layout JSON).
    ses.setPermissionRequestHandler((_wc, permission, callback, details) => {
        callback(permission === 'clipboard-sanitized-write' && isAppUrl(details.requestingUrl));
    });
    ses.setPermissionCheckHandler((_wc, permission, requestingOrigin) => {
        return permission === 'clipboard-sanitized-write' && isAppOrigin(requestingOrigin);
    });
    ses.setDevicePermissionHandler(() => false);
}

app.on('web-contents-created', (_event, contents) => {
    contents.setWindowOpenHandler(({ url }) => {
        openExternalIfSafe(url);
        return { action: 'deny' };
    });
    const blockNavigation = (event: Electron.Event<{ url: string }>) => {
        if (isAppUrl(event.url)) return;
        event.preventDefault();
        openExternalIfSafe(event.url);
    };
    contents.on('will-navigate', blockNavigation);
    contents.on('will-redirect', blockNavigation);
    contents.on('will-attach-webview', (event) => event.preventDefault());
});

// --- Windows and tray ----------------------------------------------------------------------------

function createWindow() {
    const win = new BrowserWindow({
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
        if (mainWindow === win) mainWindow = null;
    });
}

function showMainWindow() {
    if (!app.isReady()) return;
    if (!mainWindow || mainWindow.isDestroyed()) {
        createWindow(); // shown once ready-to-show fires
        return;
    }
    if (mainWindow.isMinimized()) mainWindow.restore();
    mainWindow.show();
    mainWindow.focus();
}

function createTray() {
    // __dirname is frontend/dist-electron (inside app.asar in production).
    const iconPath = isDev ? path.join(__dirname, '../public/icon.png') : path.join(DIST_DIR, 'icon.png');
    let icon = nativeImage.createFromPath(iconPath);
    if (icon.isEmpty()) {
        log(`Tray icon missing at ${iconPath}`);
    } else {
        icon = icon.resize({ width: 22, height: 22 }); // macOS tray size
    }

    tray = new Tray(icon);
    tray.setToolTip('Cracked Oura');
    tray.setContextMenu(Menu.buildFromTemplate([
        { label: 'Open Dashboard', click: showMainWindow },
        { type: 'separator' },
        {
            label: 'Quit',
            click: () => {
                isQuitting = true;
                app.quit();
            },
        },
    ]));
    tray.on('double-click', showMainWindow);
}

// --- Backend process -----------------------------------------------------------------------------

function getBackendPath(): string {
    if (!isDev) {
        // Bundled by electron-builder into resources/backend/backend(.exe)
        const exe = process.platform === 'win32' ? 'backend.exe' : 'backend';
        return path.join(process.resourcesPath, 'backend', exe);
    }
    const venvRoot = path.join(__dirname, '../../backend/venv');
    return process.platform === 'win32'
        ? path.join(venvRoot, 'Scripts', 'python.exe')
        : path.join(venvRoot, 'bin', 'python');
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
            pythonProcess = spawn(exePath, [
                '-m', 'uvicorn', 'backend.src.api.main:app',
                '--host', BACKEND_HOST,
                '--port', BACKEND_PORT,
                '--reload', '--reload-dir', 'backend',
            ], {
                cwd: path.join(__dirname, '../../'),
                env,
                stdio: 'inherit',
            });
        } else {
            if (!fs.existsSync(exePath)) log(`Backend executable not found at ${exePath}`);
            pythonProcess = spawn(exePath, [], {
                cwd: path.dirname(exePath), // so the bundle finds its relative files
                env,
                stdio: ['ignore', 'pipe', 'pipe'],
            });
        }
    } catch (err) {
        log(`Failed to spawn backend: ${err}`);
        return;
    }

    const child = pythonProcess;
    log(`Backend spawned with PID ${child.pid ?? 'unknown'}`);
    child.stdout?.on('data', (data: Buffer) => log(`[backend] ${data.toString().trim()}`));
    child.stderr?.on('data', (data: Buffer) => log(`[backend] ${data.toString().trim()}`));
    child.on('error', (err) => log(`Backend process error: ${err.message}`));
    child.on('close', (code) => {
        log(`Backend exited with code ${code}${code ? ` (is port ${BACKEND_PORT} already in use?)` : ''}`);
    });
}

// --- App lifecycle -------------------------------------------------------------------------------

if (!app.requestSingleInstanceLock()) {
    app.quit();
} else {
    app.enableSandbox();

    app.on('second-instance', showMainWindow);

    app.whenReady().then(() => {
        applySessionPolicies();
        if (isDev) {
            injectDevAuthHeader();
        } else {
            registerAppProtocol();
        }
        startPythonBackend();
        createWindow();
        createTray();
    }).catch((err) => log(`Startup failed: ${err}`));

    app.on('window-all-closed', () => {
        // Stay alive in the tray on every platform.
    });

    app.on('activate', showMainWindow);

    app.on('before-quit', () => {
        isQuitting = true;
    });

    app.on('will-quit', () => {
        if (pythonProcess && pythonProcess.exitCode === null) {
            pythonProcess.kill();
        }
    });
}
