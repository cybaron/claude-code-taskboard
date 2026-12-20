// 携帯版タスクボードの中身（画面を持たない部分）。
// PC の常駐アプリ（ClaudeTaskBoard\TaskBoardCore.ps1・TaskBoard.ps1）と同じ決まりで、
// 共有フォルダの snapshot-<PC名>.json を一覧に直し、回復の頼み（revive-<名前>.json）を作る。
// 決まりを変えるときは、PC 側と両方そろえる。

// 一覧の並び順（TaskBoardCore.ps1 の $script:Order と同じ）
export const ORDER = { permission: 0, running: 1, background: 2, chat: 3, stale: 4, done: 5, stopped: 6, idle: 7, chatdone: 8, confirmed: 9, ended: 10 };
export const LABEL = {
    running: '実行中', background: '裏で作業中', permission: '許可待ち', done: '完了', stopped: '中断', idle: '待機中',
    ended: '終了', chat: 'チャット待ち', chatdone: 'チャット完了', stale: '連絡なし', confirmed: '確認済み',
};
export const ACTIVE_EFFS = ['running', 'permission', 'background'];
export const SYNC_MARGIN_SEC = 120;
export const SNAPSHOT_MAX_AGE_DAYS = 7;
export const REVIVE_EXPIRE_MIN = 15;
export const REVIVE_RESULT_HOURS = 1;
export const REVIVE_TEXT = '接続の確認です。作業はせず、「確認しました」とだけ返事してください。';
export const REVIVE_MESSAGES = {
    requested: '頼みました。セッションのある PC からの返事を待っています',
    working: 'セッションのある PC で、確認の文を打ち込んでいます',
    sent: '確認の文を送りました。少し待ってから開いてみてください',
    busy: '動いているか許可待ちなので、送りませんでした',
    not_found: 'セッションのある PC で、このセッションが見つかりませんでした',
    no_title: 'セッション名が分からないので、送りませんでした',
    too_soon: '少し前に送ったばかりなので、送りませんでした（同じセッションには5分に1回まで）',
    window: 'Claude のアプリでセッションを開けませんでした',
    mismatch: '開いたセッションの名前が違ったので、送りませんでした',
    locked: 'セッションのある PC の画面が見えない状態なので、打ち込めませんでした。ロックを外す（リモートデスクトップでつなぐ）と回復できます',
    draft: '入力欄に書きかけの文があったので、送りませんでした',
    nosend: '送信できませんでした',
    error: 'うまくいきませんでした',
    timeout: '返事がありませんでした（セッションのある PC か Dropbox が止まっているかもしれません）',
};

// ---------- 時刻 ----------
// PC は「2026-11-07T09:35:29.8230104+09:00」の形で書く。iPhone の Safari は小数点以下が 4 桁以上だと読めないので 3 桁にそろえる
export function parseTime(s) {
    if (!s || typeof s !== 'string') return null;
    const t = s.trim().replace(/(\.\d{3})\d+/, '$1');
    const d = new Date(t);
    return isNaN(d.getTime()) ? null : d;
}

const pad2 = (n) => String(n).padStart(2, '0');

// 時:分。今日でなければ月/日を前に付ける（携帯では前の日の行も見るため）
export function formatHM(d, now) {
    if (!d) return '';
    const hm = pad2(d.getHours()) + ':' + pad2(d.getMinutes());
    if (now && (d.getFullYear() !== now.getFullYear() || d.getMonth() !== now.getMonth() || d.getDate() !== now.getDate())) {
        return (d.getMonth() + 1) + '/' + d.getDate() + ' ' + hm;
    }
    return hm;
}

export function formatSpan(ms) {
    const sec = Math.max(0, ms) / 1000;
    if (sec >= 3600) return Math.floor(sec / 3600) + '時間' + Math.floor((sec % 3600) / 60) + '分';
    if (sec >= 60) return Math.floor(sec / 60) + '分' + pad2(Math.floor(sec % 60)) + '秒';
    return Math.round(sec) + '秒';
}

// 一覧の「時間」の列（TaskBoard.ps1 の Format-Time と同じ）
export function formatTime(o, now) {
    const t = (k) => parseTime(o[k]);
    switch (o.eff) {
        case 'running':
        case 'chat': {
            const s = t('started');
            return s ? '経過 ' + formatSpan(now - s) : '';
        }
        case 'permission': {
            const s = t('notified') || t('updated');
            return s ? formatHM(s, now) + ' から待機' : '';
        }
        case 'background': {
            const s = t('updated');
            return s ? formatHM(s, now) + ' から' : '';
        }
        case 'stopped': {
            const s = t('finished') || t('updated');
            return s ? formatHM(s, now) + ' 中断' : '';
        }
        case 'done':
        case 'chatdone':
        case 'ended':
        case 'confirmed': {
            const fin = t('finished');
            if (!fin) return '';
            let s = formatHM(fin, now) + ' 完了';
            const st = t('started');
            if (st && o.eff !== 'ended') s += '（' + formatSpan(fin - st) + '）';
            return s;
        }
        case 'stale': {
            const s = o.lastContact instanceof Date ? o.lastContact : null;
            return s ? formatHM(s, now) + ' から連絡なし' : '';
        }
        default: {
            const s = t('updated');
            return s ? formatHM(s, now) : '';
        }
    }
}

export function oneLine(s, max) {
    if (!s) return '';
    let t = String(s).replace(/\s+/g, ' ').trim();
    if (t.length > max) t = t.substring(0, max) + '…';
    return t;
}

// ---------- 共有フォルダのファイル ----------
// 「(… conflicted copy …)」「（競合コピー）」のような名前は読まない
export function snapshotPcFromName(name) {
    const m = /^snapshot-([^\s()（）]+)\.json$/.exec(name || '');
    return m ? m[1] : null;
}

export function parseJsonText(text) {
    if (typeof text !== 'string') return null;
    const t = text.replace(/^﻿/, '').trim();
    if (!t) return null;
    return JSON.parse(t);
}

const asArray = (v) => (Array.isArray(v) ? v : v ? [v] : []);

// snapshot の中身を、一覧に使う形に直す。古すぎる・読めないものは null
export function normalizeSnapshot(pc, data, now) {
    if (!data || typeof data !== 'object') return null;
    const published = parseTime(data.publishedAt);
    if (!published) return null;
    const ageSec = (now - published) / 1000;
    if (ageSec > SNAPSHOT_MAX_AGE_DAYS * 86400) return null;
    const next = Number(data.nextHeartbeatSec) > 0 ? Number(data.nextHeartbeatSec) : 300;
    const sessions = asArray(data.sessions).filter((s) => s && typeof s === 'object');
    return {
        pc,
        publishedAt: published,
        ageSec,
        stale: ageSec > next * 2 + SYNC_MARGIN_SEC,
        active: sessions.some((s) => ACTIVE_EFFS.includes(String(s.eff))),
        sessions,
        revive: asArray(data.revive).filter((r) => r && typeof r === 'object'),
    };
}

// ---------- 一覧の行 ----------
// confirmed：この携帯で確認済みにした完了 { session_id: finished }
export function buildItems(snaps, confirmed) {
    const items = [];
    for (const snap of snaps) {
        for (const s of snap.sessions) {
            if (String(s.kind) === 'chat') continue;
            const o = { ...s, pc: snap.pc, remote: true, lastContact: snap.publishedAt };
            o.eff = String(s.eff || '');
            // 連絡が途絶えた PC の「実行中」「許可待ち」「裏で作業中」は当てにならない
            if (snap.stale && ACTIVE_EFFS.includes(o.eff)) o.eff = 'stale';
            // 確認済みのセッションを開き直して待機中になっても、確認済みのまま（TaskBoardCore.ps1 の Test-Confirmed と同じ）
            if ((o.eff === 'done' || o.eff === 'idle') && o.finished && confirmed && Object.prototype.hasOwnProperty.call(confirmed, o.session_id) && confirmed[o.session_id] === String(o.finished || '')) {
                o.eff = 'confirmed';
            }
            items.push(o);
        }
    }
    const rank = (o) => (Object.prototype.hasOwnProperty.call(ORDER, o.eff) ? ORDER[o.eff] : 11);
    const upd = (o) => { const d = parseTime(o.updated); return d ? d.getTime() : 0; };
    return items.sort((a, b) => rank(a) - rank(b) || upd(b) - upd(a));
}

// ---------- リモート操作が切れた会話（TaskBoardCore.ps1 の Update-RcOff・Format-RcOff と同じ） ----------
// rcOff：記録する側の PC が、Claude のアプリが起動し直したあとに会話ログが書かれていない会話に付ける（アプリの起動の時刻。動いていなければ 'noapp'）
// アプリの種類（entrypoint の値）を、一覧に出す名前にする（TaskBoardCore.ps1 の Get-AppLabel と同じ）。
// 知らない値はそのまま出す。決まった形でない値は出さない
const APP_LABEL = { 'claude-desktop': 'Claude アプリ', orca: 'Orca', 't3-code': 'T3 Code' };
export function appLabel(app) {
    const v = typeof app === 'string' ? app : '';
    if (!/^[A-Za-z0-9._-]{1,40}$/.test(v)) return '';
    return Object.prototype.hasOwnProperty.call(APP_LABEL, v) ? APP_LABEL[v] : v;
}

export function stateLabel(o) {
    const label = LABEL[o.eff] || String(o.eff || '');
    return o.rcOff ? label + '・切断' : label;
}

export function rcOffText(o) {
    if (!o.rcOff) return '';
    if (o.rcOff === 'noapp') return '※リモート操作が切れています（Claude のアプリが動いていません）。';
    const d = parseTime(o.rcOff);
    const pad = (n) => String(n).padStart(2, '0');
    const t = d ? `${d.getMonth() + 1}/${d.getDate()} ${pad(d.getHours())}:${pad(d.getMinutes())} に` : '';
    return `※リモート操作が切れています（Claude のアプリが ${t}起動し直したあと、この会話は動いていません）。下の「回復」でつなぎ直せます。`;
}

// 並び替え（TaskBoardCore.ps1 の Sort-Items と同じ）。
// project：プロジェクト名の順。名前の中の数字は数の大きさで比べる。名前の無い行は最後。同じプロジェクトの中は渡した順
export function sortItems(items, key) {
    const list = [...items];
    if (key !== 'project') return list;
    const norm = (p) => String(p || '').replace(/\d+/g, (d) => d.padStart(12, '0'));
    return list
        .map((o, i) => ({ o, i, p: String(o.project || '') }))
        .sort((a, b) => (!a.p - !b.p) || norm(a.p).localeCompare(norm(b.p), 'ja') || a.i - b.i)
        .map((x) => x.o);
}

// 未確認の完了をまとめて確認済みにする（TaskBoardCore.ps1 の Confirm-AllDone と同じ）。
// confirmed（{ session_id: finished }）に書き足し、確認済みにした件数を返す
export function confirmAllDone(items, confirmed) {
    let n = 0;
    for (const o of items) {
        if (o && o.eff === 'done' && o.finished) { confirmed[o.session_id] = String(o.finished); n++; }
    }
    return n;
}

export function countItems(items) {
    const n = (f) => items.filter(f).length;
    return {
        running: n((o) => o.eff === 'running' || o.eff === 'chat'),
        background: n((o) => o.eff === 'background'),
        permission: n((o) => o.eff === 'permission'),
        done: n((o) => o.eff === 'done'),
    };
}

// Windows アプリ・ブラウザでセッションを開くリンク。決まった形のときだけ作る（共有フォルダから来た値なので）
export function sessionLink(o) {
    const m = /^cse_([A-Za-z0-9]+)$/.exec(String(o.bridge || ''));
    return m ? 'https://claude.ai/code/session_' + m[1] : '';
}

// ---------- 切れたセッションの回復 ----------
export function isValidRequesterName(name) {
    return /^[A-Za-z0-9-]{1,40}$/.test(String(name || ''));
}

// 回復してよい行か（TaskBoardCore.ps1 の Test-ReviveAllowed と同じ）。動いている・許可待ちには送らない
export function reviveAllowed(o) {
    if (!o || String(o.kind) === 'chat') return false;
    if (ACTIVE_EFFS.includes(String(o.eff))) return false;
    if (!o.title || !o.pc) return false;
    return true;
}

export function newReviveRequest(o, now, id) {
    return { id, target: String(o.pc), session_id: String(o.session_id), title: String(o.title || ''), at: now.toISOString() };
}

// 自分の頼みのファイルに足す。1時間より古いものは捨て、最後の20件だけ残す（PC の Save-ReviveSent と同じ）
export function mergeRequestFile(existing, req, from, now) {
    const limit = now.getTime() - REVIVE_RESULT_HOURS * 3600 * 1000;
    const old = asArray(existing && existing.requests).filter((r) => {
        if (!r || typeof r !== 'object') return false;
        const at = parseTime(r.at);
        return at && at.getTime() >= limit;
    });
    const requests = [...old, req].slice(-20).map((r) => ({
        id: String(r.id), target: String(r.target), session_id: String(r.session_id), title: String(r.title || ''), at: String(r.at),
    }));
    return { version: 1, from, requests };
}

function findReviveResult(req, snaps) {
    for (const snap of snaps) {
        if (String(snap.pc).toLowerCase() !== String(req.target).toLowerCase()) continue;
        for (const r of snap.revive) {
            if (String(r.id) === String(req.id)) return r;
        }
    }
    return null;
}

// この行に出した最後の頼みと、その結果。頼んでいなければ null（TaskBoardCore.ps1 の Get-ReviveStatus と同じ）
export function reviveStatus(o, requests, snaps, now) {
    let req = null;
    for (let i = requests.length - 1; i >= 0; i--) {
        const r = requests[i];
        if (r && String(r.session_id) === String(o.session_id) && String(r.target).toLowerCase() === String(o.pc).toLowerCase()) { req = r; break; }
    }
    if (!req) return null;
    const res = findReviveResult(req, snaps);
    let code = '';
    let detail = '';
    if (res) {
        code = String(res.code || '');
        detail = String(res.detail || '');
        if (!Object.prototype.hasOwnProperty.call(REVIVE_MESSAGES, code) || code === 'requested' || code === 'timeout') code = 'error';
    } else {
        code = 'requested';
        const at = parseTime(req.at);
        // 同期の遅れの分だけ余裕を見てから、返事なしとする
        if (!at || at.getTime() < now.getTime() - REVIVE_EXPIRE_MIN * 60000 - SYNC_MARGIN_SEC * 1000) code = 'timeout';
    }
    let text = '回復（' + formatHM(parseTime(req.at), now) + ' に頼んだもの）：' + REVIVE_MESSAGES[code];
    if (detail) text += '（' + detail + '）';
    return { req, code, detail, text };
}

export function shareStatusText(snaps) {
    if (!snaps.length) return 'PC の情報がありません';
    return [...snaps]
        .sort((a, b) => String(a.pc).localeCompare(String(b.pc)))
        .map((s) => {
            const d = s.publishedAt;
            let t = s.pc + '：' + pad2(d.getHours()) + ':' + pad2(d.getMinutes()) + ':' + pad2(d.getSeconds()) + ' 更新';
            if (s.stale) t += '（連絡なし）';
            return t;
        })
        .join(' ／ ');
}
