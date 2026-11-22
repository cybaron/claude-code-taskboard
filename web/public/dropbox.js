// Dropbox とのやりとり（ログインとファイルの読み書き）。
// ログインは PKCE（App secret を使わない形）。Dropbox のアプリは「App folder」の許可で作るので、
// このページが触れるのは、そのアプリ専用のフォルダの中だけ。
// ログインを続けるための鍵（refresh token）は、この携帯のブラウザの localStorage にだけ置く。
import { config } from './config.js';

const LS_REFRESH = 'tb.dropbox.refresh';
const SS_VERIFIER = 'tb.dropbox.verifier';
const SS_STATE = 'tb.dropbox.state';

let access = null; // { token, exp }

function store(kind) {
    try { return kind === 'local' ? window.localStorage : window.sessionStorage; } catch { return null; }
}
function sGet(kind, k) { try { const s = store(kind); return s ? s.getItem(k) : null; } catch { return null; } }
function sSet(kind, k, v) { try { const s = store(kind); if (s) s.setItem(k, v); return true; } catch { return false; } }
function sDel(kind, k) { try { const s = store(kind); if (s) s.removeItem(k); } catch { /* 何もしない */ } }

export class DropboxError extends Error {
    constructor(message, status, summary) {
        super(message);
        this.status = status;
        this.summary = summary || '';
    }
    get isAuth() { return this.status === 401 || this.summary.startsWith('invalid_grant') || this.summary.startsWith('expired_access_token'); }
    get isNotFound() { return this.status === 409 && /(^|\/)not_found/.test(this.summary); }
}

export function isLoggedIn() { return !!sGet('local', LS_REFRESH); }
export function redirectUri() { return location.origin + location.pathname; }

function base64url(bytes) {
    let s = '';
    for (const b of bytes) s += String.fromCharCode(b);
    return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}
function randomString(n) {
    const a = new Uint8Array(n);
    crypto.getRandomValues(a);
    return base64url(a);
}

export async function startLogin() {
    const verifier = randomString(48);
    const state = randomString(24);
    const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(verifier)));
    if (!sSet('session', SS_VERIFIER, verifier) || !sSet('session', SS_STATE, state)) {
        throw new Error('このブラウザでは一時的な記録が使えないので、ログインできません（プライベートモードを外してください）');
    }
    const u = new URL(config.authorizeUrl);
    u.searchParams.set('client_id', config.appKey);
    u.searchParams.set('response_type', 'code');
    u.searchParams.set('code_challenge', base64url(digest));
    u.searchParams.set('code_challenge_method', 'S256');
    u.searchParams.set('redirect_uri', redirectUri());
    u.searchParams.set('token_access_type', 'offline');
    u.searchParams.set('state', state);
    location.assign(u.toString());
}

async function tokenRequest(params) {
    const res = await fetch(config.apiBase + '/oauth2/token', {
        method: 'POST',
        headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
        body: new URLSearchParams(params),
    });
    const text = await res.text();
    let data = null;
    try { data = JSON.parse(text); } catch { /* 下で扱う */ }
    if (!res.ok || !data || !data.access_token) {
        const summary = (data && (data.error || data.error_summary)) || '';
        throw new DropboxError('Dropbox のログインに失敗しました（' + (summary || res.status) + '）', res.status === 400 ? 401 : res.status, String(summary));
    }
    access = { token: data.access_token, exp: Date.now() + (Number(data.expires_in) || 3600) * 1000 - 60000 };
    return data;
}

// Dropbox のログイン画面から戻ってきたとき。戻ってきたのでなければ false
export async function handleRedirect() {
    const u = new URL(location.href);
    const code = u.searchParams.get('code');
    const err = u.searchParams.get('error');
    const state = u.searchParams.get('state');
    if (!code && !err) return false;
    // アドレス欄から code を消す（履歴やほかのページに残さない）
    history.replaceState(null, '', u.pathname);
    const want = sGet('session', SS_STATE);
    const verifier = sGet('session', SS_VERIFIER);
    sDel('session', SS_STATE);
    sDel('session', SS_VERIFIER);
    if (err) throw new Error('Dropbox のログインが取り消されました（' + err + '）');
    if (!want || !verifier || state !== want) throw new Error('ログインの確認が合いませんでした。もう一度ログインしてください');
    const data = await tokenRequest({
        grant_type: 'authorization_code', code, code_verifier: verifier, client_id: config.appKey, redirect_uri: redirectUri(),
    });
    if (!data.refresh_token || !sSet('local', LS_REFRESH, data.refresh_token)) {
        throw new Error('ログインを覚えておけませんでした（このブラウザの保存の設定を確かめてください）');
    }
    return true;
}

async function getToken() {
    if (access && access.exp > Date.now()) return access.token;
    const rt = sGet('local', LS_REFRESH);
    if (!rt) throw new DropboxError('ログインしていません', 401, 'not_logged_in');
    try {
        await tokenRequest({ grant_type: 'refresh_token', refresh_token: rt, client_id: config.appKey });
    } catch (e) {
        if (e instanceof DropboxError && e.isAuth) sDel('local', LS_REFRESH);
        throw e;
    }
    return access.token;
}

// Dropbox-API-Arg の見出しは ASCII だけしか送れないので、それ以外の字は \uXXXX にする
function apiArg(obj) {
    return JSON.stringify(obj).replace(/[\u007f-￿]/g, (c) => '\\u' + c.charCodeAt(0).toString(16).padStart(4, '0'));
}

async function call(url, init, retry = true) {
    const token = await getToken();
    const res = await fetch(url, { ...init, headers: { ...(init.headers || {}), Authorization: 'Bearer ' + token } });
    if (res.status === 401 && retry) {
        access = null;
        return call(url, init, false);
    }
    if (!res.ok) {
        let summary = '';
        try { const j = JSON.parse(await res.text()); summary = String(j.error_summary || ''); } catch { /* 何もしない */ }
        throw new DropboxError('Dropbox とのやりとりに失敗しました（' + (summary || res.status) + '）', res.status, summary);
    }
    return res;
}

async function rpc(path, body) {
    const res = await call(config.apiBase + path, {
        method: 'POST', headers: { 'Content-Type': 'application/json' }, body: body === null ? 'null' : JSON.stringify(body),
    });
    const t = await res.text();
    return t ? JSON.parse(t) : null;
}

// アプリのフォルダの中のファイルの一覧 [{ name, path, rev }]
export async function listFiles() {
    const out = [];
    let r = await rpc('/2/files/list_folder', { path: '', limit: 500 });
    for (;;) {
        for (const e of r.entries || []) {
            if (e['.tag'] === 'file') out.push({ name: String(e.name), path: String(e.path_lower || e.path_display), rev: String(e.rev || '') });
        }
        if (!r.has_more) break;
        r = await rpc('/2/files/list_folder/continue', { cursor: r.cursor });
    }
    return out;
}

// ファイルの中身（文字）。無ければ null
export async function download(path) {
    try {
        const res = await call(config.contentBase + '/2/files/download', { method: 'POST', headers: { 'Dropbox-API-Arg': apiArg({ path }) } });
        return await res.text();
    } catch (e) {
        if (e instanceof DropboxError && e.isNotFound) return null;
        throw e;
    }
}

export async function upload(path, text) {
    await call(config.contentBase + '/2/files/upload', {
        method: 'POST',
        headers: { 'Content-Type': 'application/octet-stream', 'Dropbox-API-Arg': apiArg({ path, mode: 'overwrite', mute: true }) },
        body: new TextEncoder().encode(text),
    });
}

export async function logout() {
    try { if (isLoggedIn()) await rpc('/2/auth/token/revoke', null); } catch { /* 取り消せなくても、この携帯からは消す */ }
    access = null;
    sDel('local', LS_REFRESH);
}
