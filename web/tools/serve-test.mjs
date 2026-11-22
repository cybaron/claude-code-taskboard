// 試験用のサーバー：web/public のページを出し、Dropbox の代わり（にせの Dropbox）も受け持つ。
// 本物の Dropbox につながずに、ログインから回復の頼みまでを試すためのもの。本番では使わない。
//   node tools/serve-test.mjs --data <共有フォルダの代わりのフォルダ> [--port 8787]
// --data のフォルダの snapshot-*.json などを、アプリのフォルダの中身として見せる。頼みのファイルはそこに書く。
// localhost でだけ待つ。
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const args = process.argv.slice(2);
const opt = (k, d) => { const i = args.indexOf(k); return i >= 0 ? args[i + 1] : d; };
const dataDir = opt('--data');
const port = Number(opt('--port', '8787'));
if (!dataDir || !fs.existsSync(dataDir)) {
    console.error('--data に、ある フォルダを指定してください');
    process.exit(1);
}
const here = path.dirname(fileURLToPath(import.meta.url));
const pub = path.resolve(here, '..', 'public');
const TOKEN = 'test-access-token';
const REFRESH = 'test-refresh-token';
const log = [];

// 本番の _headers の CSP を使い、Dropbox の宛先だけ自分（'self'）に置き換える
const headersText = fs.readFileSync(path.join(pub, '_headers'), 'utf8');
const csp = (/Content-Security-Policy:\s*(.+)/.exec(headersText) || [])[1]
    .replace(/connect-src[^;]*/, "connect-src 'self'");

const types = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript; charset=utf-8', '.css': 'text/css; charset=utf-8', '.svg': 'image/svg+xml', '.png': 'image/png', '.webmanifest': 'application/manifest+json' };

function send(res, status, body, type = 'application/json') {
    res.writeHead(status, { 'Content-Type': type, 'Cache-Control': 'no-store' });
    res.end(typeof body === 'string' || Buffer.isBuffer(body) ? body : JSON.stringify(body));
}
function readBody(req) {
    return new Promise((ok) => { const c = []; req.on('data', (d) => c.push(d)); req.on('end', () => ok(Buffer.concat(c))); });
}
function authed(req) { return req.headers.authorization === 'Bearer ' + TOKEN; }
function fileMeta(name) {
    const st = fs.statSync(path.join(dataDir, name));
    return { '.tag': 'file', name, path_lower: '/' + name.toLowerCase(), path_display: '/' + name, rev: String(Math.floor(st.mtimeMs)) + 'x' + st.size, server_modified: st.mtime.toISOString(), size: st.size };
}
function safeName(p) {
    const name = String(p || '').replace(/^\//, '');
    if (!name || name.includes('/') || name.includes('\\') || name.includes('..')) return null;
    // 大文字小文字を区別しない（Dropbox と同じ）
    const hit = fs.readdirSync(dataDir).find((n) => n.toLowerCase() === name.toLowerCase());
    return hit || name;
}

const server = http.createServer(async (req, res) => {
    const u = new URL(req.url, 'http://localhost');
    log.push(req.method + ' ' + u.pathname);
    try {
        // ---- 試験用：ページの設定（App key と宛先を、にせの Dropbox に向ける） ----
        if (u.pathname === '/config.js') {
            const body = 'export const config = ' + JSON.stringify({
                appKey: 'test-app-key', requesterName: 'MOBILE',
                authorizeUrl: `http://localhost:${port}/fake/oauth2/authorize`,
                apiBase: `http://localhost:${port}/fake`, contentBase: `http://localhost:${port}/fake`,
            }) + ';\n';
            res.writeHead(200, { 'Content-Type': types['.js'], 'Cache-Control': 'no-store', 'Content-Security-Policy': csp });
            return res.end(body);
        }
        // ---- にせの Dropbox ----
        if (u.pathname === '/fake/oauth2/authorize') {
            const ru = u.searchParams.get('redirect_uri');
            if (!ru || !ru.startsWith(`http://localhost:${port}/`) || u.searchParams.get('code_challenge_method') !== 'S256' || !u.searchParams.get('code_challenge')) return send(res, 400, 'bad authorize request', 'text/plain');
            const back = new URL(ru);
            back.searchParams.set('code', 'test-code');
            back.searchParams.set('state', u.searchParams.get('state') || '');
            res.writeHead(302, { Location: back.toString() });
            return res.end();
        }
        if (u.pathname === '/fake/oauth2/token' && req.method === 'POST') {
            const p = new URLSearchParams((await readBody(req)).toString('utf8'));
            const okCode = p.get('grant_type') === 'authorization_code' && p.get('code') === 'test-code' && p.get('code_verifier');
            const okRefresh = p.get('grant_type') === 'refresh_token' && p.get('refresh_token') === REFRESH;
            if (!okCode && !okRefresh) return send(res, 400, { error: 'invalid_grant' });
            return send(res, 200, { access_token: TOKEN, token_type: 'bearer', expires_in: 14400, ...(okCode ? { refresh_token: REFRESH } : {}) });
        }
        if (u.pathname.startsWith('/fake/2/')) {
            if (!authed(req)) return send(res, 401, { error_summary: 'invalid_access_token/' });
            const body = await readBody(req);
            if (u.pathname === '/fake/2/files/list_folder') {
                const entries = fs.readdirSync(dataDir).filter((n) => fs.statSync(path.join(dataDir, n)).isFile()).map(fileMeta);
                return send(res, 200, { entries, cursor: 'c', has_more: false });
            }
            if (u.pathname === '/fake/2/files/download') {
                const arg = JSON.parse(req.headers['dropbox-api-arg'] || '{}');
                const name = safeName(arg.path);
                if (!name || !fs.existsSync(path.join(dataDir, name))) return send(res, 409, { error_summary: 'path/not_found/..', error: { '.tag': 'path', path: { '.tag': 'not_found' } } });
                res.writeHead(200, { 'Content-Type': 'application/octet-stream', 'Dropbox-API-Result': JSON.stringify(fileMeta(name)) });
                return res.end(fs.readFileSync(path.join(dataDir, name)));
            }
            if (u.pathname === '/fake/2/files/upload') {
                const arg = JSON.parse(req.headers['dropbox-api-arg'] || '{}');
                const name = safeName(arg.path);
                if (!name || arg.mode !== 'overwrite') return send(res, 400, { error_summary: 'bad upload' });
                fs.writeFileSync(path.join(dataDir, name), body);
                return send(res, 200, fileMeta(name));
            }
            if (u.pathname === '/fake/2/auth/token/revoke') return send(res, 200, 'null');
            return send(res, 404, { error_summary: 'unknown' });
        }
        // ---- 試験用：受け取った要求の記録 ----
        if (u.pathname === '/__log') return send(res, 200, log);
        // ---- ページ ----
        let rel = decodeURIComponent(u.pathname);
        if (rel === '/') rel = '/index.html';
        const file = path.normalize(path.join(pub, rel));
        if (!file.startsWith(pub) || !fs.existsSync(file) || !fs.statSync(file).isFile() || path.basename(file) === '_headers') return send(res, 404, 'not found', 'text/plain');
        res.writeHead(200, {
            'Content-Type': types[path.extname(file)] || 'application/octet-stream', 'Cache-Control': 'no-store',
            'Content-Security-Policy': csp, 'X-Content-Type-Options': 'nosniff', 'Referrer-Policy': 'no-referrer',
        });
        return res.end(fs.readFileSync(file));
    } catch (e) {
        return send(res, 500, String(e && e.stack || e), 'text/plain');
    }
});
server.listen(port, '127.0.0.1', () => console.log(`http://localhost:${port}/  data=${dataDir}`));
