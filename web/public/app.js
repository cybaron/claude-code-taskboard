// 携帯版タスクボードの画面。
// 画面に出す文字は、すべて textContent で入れる（指示や結果の文に何が入っているか分からないため。innerHTML は使わない）。
import { config } from './config.js';
import * as core from './core.js';
import * as dbx from './dropbox.js';

const REFRESH_SEC = 15;
const LS_CONFIRMED = 'tb.confirmed';
const LS_SORT = 'tb.sort';

const state = {
    files: new Map(),   // path -> { rev, data }
    snaps: [],
    requests: [],
    items: [],
    sortKey: 'state',
    open: new Set(),    // 詳しく開いている行の session_id
    busy: false,
    lastOk: null,
    error: '',
    reviving: new Set(),
    pendingConfirm: new Map(), // 開いている完了の行 session_id -> finished（閉じたら確認済みにする）
};

const $ = (id) => document.getElementById(id);
const ownName = () => 'revive-' + config.requesterName + '.json';

function lsGet(k) { try { return window.localStorage.getItem(k); } catch { return null; } }
function lsSet(k, v) { try { window.localStorage.setItem(k, v); } catch { /* 覚えられなくても動く */ } }

function loadConfirmed() {
    try { const o = JSON.parse(lsGet(LS_CONFIRMED) || '{}'); return o && typeof o === 'object' ? o : {}; } catch { return {}; }
}
function saveConfirmed(o) {
    // 増えすぎないよう、新しい 300 件だけ残す
    const keys = Object.keys(o);
    if (keys.length > 300) for (const k of keys.slice(0, keys.length - 300)) delete o[k];
    lsSet(LS_CONFIRMED, JSON.stringify(o));
}

function el(tag, cls, text) {
    const e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text !== undefined && text !== null) e.textContent = text;
    return e;
}

// ---------- 画面の切り替え ----------
function showScreen(name, message) {
    $('screen-login').hidden = name !== 'login';
    $('screen-board').hidden = name !== 'board';
    // ログインの画面では、読み直すボタンと集計を出さない
    $('btn-refresh').hidden = name !== 'board';
    $('summary').hidden = name !== 'board';
    if (name !== 'board') document.body.dataset.alert = 'idle';
    if (name === 'login') {
        $('login-message').textContent = message || '';
        $('btn-login').disabled = !config.appKey;
        if (!config.appKey) $('login-message').textContent = 'config.js に Dropbox の App key がまだ入っていません。';
    }
}

// ---------- 読み込み ----------
async function refresh() {
    if (state.busy) return;
    state.busy = true;
    $('btn-refresh').disabled = true;
    try {
        const now = new Date();
        const files = await dbx.listFiles();
        const seen = new Set();
        for (const f of files) {
            const isSnap = core.snapshotPcFromName(f.name) !== null;
            const isOwn = f.name.toLowerCase() === ownName().toLowerCase();
            if (!isSnap && !isOwn) continue;
            seen.add(f.path);
            const cached = state.files.get(f.path);
            if (cached && cached.rev === f.rev) continue;
            try {
                const text = await dbx.download(f.path);
                state.files.set(f.path, { rev: f.rev, name: f.name, data: core.parseJsonText(text) });
            } catch (e) {
                // 同期の途中で読めなかったときは、前に読めた中身を使う
                if (e instanceof dbx.DropboxError && e.isAuth) throw e;
            }
        }
        for (const p of [...state.files.keys()]) if (!seen.has(p)) state.files.delete(p);

        const snaps = [];
        let own = null;
        for (const f of state.files.values()) {
            const pc = core.snapshotPcFromName(f.name);
            if (pc) {
                const s = core.normalizeSnapshot(pc, f.data, now);
                if (s) snaps.push(s);
            } else {
                own = f.data;
            }
        }
        state.snaps = snaps;
        state.requests = own && Array.isArray(own.requests) ? own.requests : [];
        state.lastOk = now;
        state.error = '';
    } catch (e) {
        if (e instanceof dbx.DropboxError && e.isAuth && !dbx.isLoggedIn()) {
            showScreen('login', 'ログインの期限が切れました。もう一度ログインしてください。');
            return;
        }
        state.error = e && e.message ? e.message : String(e);
    } finally {
        state.busy = false;
        $('btn-refresh').disabled = false;
        renderIfChanged();
    }
}

// 中身が変わったときだけ一覧を作り直す（15 秒ごとに作り直すと、読んでいる文の選択などが消えるため）
let lastSig = '';
function renderIfChanged() {
    const now = new Date();
    const sig = JSON.stringify([
        [...state.files.entries()].map(([p, f]) => p + '@' + f.rev),
        state.snaps.map((s) => s.pc + (s.stale ? '!' : '')),
        state.requests.map((r) => r.id),
        // 頼みの返事なしの判定は時間で変わる
        state.requests.map((r) => (core.reviveStatus({ session_id: r.session_id, pc: r.target }, state.requests, state.snaps, now) || {}).code),
        state.error,
    ]);
    if (sig !== lastSig) {
        lastSig = sig;
        render();
    } else {
        let st = core.shareStatusText(state.snaps);
        if (state.lastOk) st = '読み込み ' + core.formatHM(state.lastOk, null) + ' ／ ' + st;
        $('share-status').textContent = st;
    }
}

// ---------- 表示 ----------
function render() {
    const now = new Date();
    state.items = core.sortItems(core.buildItems(state.snaps, loadConfirmed()), state.sortKey);
    const c = core.countItems(state.items);
    $('summary').textContent = `実行中 ${c.running} / 裏で作業中 ${c.background} / 許可待ち ${c.permission} / 未確認の完了 ${c.done}`;
    document.body.dataset.alert = c.permission > 0 ? 'permission' : c.done > 0 ? 'done' : (c.running + c.background) > 0 ? 'running' : 'idle';
    $('btn-confirm-all').disabled = c.done === 0;
    for (const b of document.querySelectorAll('[data-sort]')) b.setAttribute('aria-pressed', String(b.dataset.sort === state.sortKey));

    const list = $('list');
    const frag = document.createDocumentFragment();
    if (!state.items.length) frag.appendChild(el('p', 'empty', state.lastOk ? 'セッションはありません' : '読み込んでいます…'));
    for (const o of state.items) frag.appendChild(renderCard(o, now));
    list.replaceChildren(frag);

    let st = core.shareStatusText(state.snaps);
    if (state.lastOk) st = '読み込み ' + core.formatHM(state.lastOk, null) + ' ／ ' + st;
    $('share-status').textContent = st;
    $('error').textContent = state.error ? '※' + state.error : '';
    $('error').hidden = !state.error;
}

function renderCard(o, now) {
    const card = el('article', 'card eff-' + o.eff);
    const open = state.open.has(o.session_id);
    const head = el('button', 'card-head');
    head.type = 'button';
    head.setAttribute('aria-expanded', String(open));
    const line1 = el('span', 'line1');
    const time = el('span', 'time', core.formatTime(o, now));
    time.dataset.sid = o.session_id;
    line1.append(el('span', 'badge', core.stateLabel(o)), time);
    const app = core.appLabel(o.app);
    if (app) line1.append(el('span', 'app', app));
    line1.append(el('span', 'pc', o.pc));
    const line2 = el('span', 'line2');
    line2.append(el('span', 'proj', o.project || '（プロジェクトなし）'));
    if (o.title) line2.append(el('span', 'title', o.title));
    head.append(line1, line2);
    const prompt = core.oneLine(o.prompt, 80);
    if (prompt) head.append(el('span', 'prompt', prompt));
    head.addEventListener('click', () => toggleCard(o));
    card.append(head);
    if (open) card.append(renderDetail(o, now));
    return card;
}

function renderDetail(o, now) {
    const body = el('div', 'card-body');
    const dl = el('dl');
    const row = (k, v) => { if (!v) return; dl.append(el('dt', null, k), el('dd', null, v)); };
    row('状態', core.stateLabel(o) + '　' + core.formatTime(o, now));
    row('セッション名', o.title);
    row('アプリ', core.appLabel(o.app));
    row('PC', o.pc);
    row('フォルダ', o.cwd);
    if (o.eff === 'permission') row('通知', o.message);
    body.append(dl);
    if (o.rcOff) body.append(el('p', 'note', core.rcOffText(o)));
    if (o.eff === 'stale') body.append(el('p', 'note', '※この PC からの連絡が途絶えています。実際の状態は分かりません。'));

    const rs = core.reviveStatus(o, state.requests, state.snaps, now);
    if (rs) body.append(el('p', 'revive revive-' + rs.code, rs.text));

    if (o.eff === 'background' && o.background) { body.append(el('h3', null, '裏で動いている作業'), el('pre', null, o.background)); }
    if (o.bgIdle === true) {
        body.append(el('p', 'note', '※裏の作業が残っていましたが、30 分以上何も書かれていないので完了にしました（終わらずに残った待ちのコマンドなど）。'));
        if (o.background) body.append(el('p', 'note', '残っていた作業：' + String(o.background).replace(/\r?\n/g, ' ／ ')));
    }
    body.append(el('h3', null, '指示'), el('pre', null, o.prompt || ''));
    if (o.result) body.append(el('h3', null, '結果（最後の返答）'), el('pre', null, o.result));

    const actions = el('div', 'actions');
    const link = core.sessionLink(o);
    if (link) {
        const a = el('a', 'btn', 'Claude で開く');
        a.href = link;
        a.target = '_blank';
        a.rel = 'noopener noreferrer';
        actions.append(a);
    }
    const rb = el('button', 'btn btn-revive', '回復');
    rb.type = 'button';
    if (!core.reviveAllowed(o)) {
        rb.disabled = true;
        rb.textContent = core.ACTIVE_EFFS.includes(o.eff) ? '回復（動いている間は使えません）' : '回復（セッション名が分からないので使えません）';
    } else if (state.reviving.has(o.session_id)) {
        rb.disabled = true;
        rb.textContent = '回復を頼んでいます…';
    }
    rb.addEventListener('click', () => requestRevive(o));
    actions.append(rb);
    body.append(actions);
    return body;
}

function tickTimes() {
    const now = new Date();
    const byId = new Map(state.items.map((o) => [String(o.session_id), o]));
    for (const t of document.querySelectorAll('#list .time[data-sid]')) {
        const o = byId.get(t.dataset.sid);
        if (!o) continue;
        const text = core.formatTime(o, now);
        if (t.textContent !== text) t.textContent = text;
    }
}

// 完了の行は、開いて読んだら確認済みにする（この携帯だけに覚える）。
// 開いたその場で確認済みにすると、行が下へ移って開いた欄が画面の外へ行くので、閉じたとき（か、ページを離れたとき）にする
function confirmPending() {
    if (!state.pendingConfirm.size) return;
    const conf = loadConfirmed();
    for (const [id, finished] of state.pendingConfirm) conf[id] = finished;
    state.pendingConfirm.clear();
    saveConfirmed(conf);
}

function toggleCard(o) {
    if (state.open.has(o.session_id)) {
        state.open.delete(o.session_id);
        if (state.pendingConfirm.has(o.session_id)) {
            const conf = loadConfirmed();
            conf[o.session_id] = state.pendingConfirm.get(o.session_id);
            state.pendingConfirm.delete(o.session_id);
            saveConfirmed(conf);
        }
    } else {
        state.open.add(o.session_id);
        if (o.eff === 'done') state.pendingConfirm.set(o.session_id, String(o.finished || ''));
    }
    render();
}

// 未確認の完了をまとめて確認済みにする（この携帯だけに覚える）
function confirmAll() {
    const conf = loadConfirmed();
    if (!core.confirmAllDone(state.items, conf)) return;
    for (const o of state.items) if (o.eff === 'done') state.pendingConfirm.delete(o.session_id);
    saveConfirmed(conf);
    render();
}

// ---------- 回復 ----------
async function requestRevive(o) {
    if (!core.reviveAllowed(o) || state.reviving.has(o.session_id)) return;
    if (state.snaps.some((s) => s.pc.toLowerCase() === config.requesterName.toLowerCase())) {
        alert('config.js の requesterName が PC の名前と同じです。別の名前にしてください。');
        return;
    }
    const msg = `「${o.title}」（${o.pc}）に、確認の文を送ります。\n\n送る文：${core.REVIVE_TEXT}\n\n` +
        'セッションのある PC の常駐アプリが、Claude のアプリでこのセッションを開いて送ります。会話に確認のやりとりが残り、利用量も少し使います。';
    if (!confirm(msg)) return;
    state.reviving.add(o.session_id);
    render();
    try {
        const path = '/' + ownName();
        // 最新の自分のファイルを読み直してから足す（ほかのタブで頼んだ分を消さないため）
        let existing = null;
        try { existing = core.parseJsonText(await dbx.download(path)); } catch (e) { if (!(e instanceof SyntaxError)) throw e; }
        const req = core.newReviveRequest(o, new Date(), crypto.randomUUID());
        const file = core.mergeRequestFile(existing, req, config.requesterName, new Date());
        await dbx.upload(path, JSON.stringify(file, null, 2));
        state.requests = file.requests;
        state.files.delete(path.toLowerCase());
    } catch (e) {
        alert('回復を頼めませんでした：' + (e && e.message ? e.message : e));
    } finally {
        state.reviving.delete(o.session_id);
        render();
    }
    // 3 秒のうちにログアウトしていたら読まない
    setTimeout(() => { if (!$('screen-board').hidden) refresh(); }, 3000);
}

// ---------- 始め ----------
function setSort(key) {
    state.sortKey = key === 'project' ? 'project' : 'state';
    lsSet(LS_SORT, state.sortKey);
    render();
}

async function start() {
    $('btn-login').addEventListener('click', async () => {
        try { await dbx.startLogin(); } catch (e) { showScreen('login', e.message); }
    });
    $('btn-refresh').addEventListener('click', () => refresh());
    $('btn-confirm-all').addEventListener('click', confirmAll);
    $('btn-logout').addEventListener('click', async () => {
        if (!confirm('この携帯から Dropbox のログインを外します。')) return;
        confirmPending();
        await dbx.logout();
        state.files.clear();
        state.snaps = [];
        state.requests = [];
        state.items = [];
        state.open.clear();
        state.lastOk = null;
        state.error = '';
        lastSig = '';
        $('list').replaceChildren();
        $('summary').textContent = '';
        showScreen('login', 'ログアウトしました。');
    });
    for (const b of document.querySelectorAll('[data-sort]')) b.addEventListener('click', () => setSort(b.dataset.sort));
    state.sortKey = lsGet(LS_SORT) === 'project' ? 'project' : 'state';

    try {
        await dbx.handleRedirect();
    } catch (e) {
        showScreen('login', e.message);
        return;
    }
    if (!config.appKey || !dbx.isLoggedIn()) { showScreen('login'); return; }
    if (!core.isValidRequesterName(config.requesterName)) {
        showScreen('login', 'config.js の requesterName は英数字と - だけにしてください。');
        return;
    }
    showScreen('board');
    render();
    await refresh();
    // 開いている間だけ読み直す。裏に回ったら止め、戻ったらすぐ読む
    setInterval(() => { if (document.visibilityState === 'visible' && !$('screen-board').hidden) refresh(); }, REFRESH_SEC * 1000);
    // 経過時間は時間の欄だけ書き直す（全部を作り直すと、読んでいる文の選択などが消えるため）
    setInterval(() => { if (document.visibilityState === 'visible' && !$('screen-board').hidden) tickTimes(); }, 1000);
    document.addEventListener('visibilitychange', () => {
        if (document.visibilityState === 'hidden') confirmPending();
        else if (!$('screen-board').hidden) refresh();
    });
    window.addEventListener('pagehide', confirmPending);
}

start();
