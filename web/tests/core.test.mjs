// 携帯版の中身（web/public/core.js）の試験。  cd web; node --test tests/
// PC 側（TaskBoardCore.ps1・TaskBoard.ps1）と同じ決まりになっているかを確かめる。
import test from 'node:test';
import assert from 'node:assert/strict';
import * as core from '../public/core.js';

const now = new Date('2026-11-07T10:00:00+09:00');
const iso = (s) => s; // 読みやすさのため

function snap(pc, sessions, extra = {}) {
    return core.normalizeSnapshot(pc, { version: 1, pc, publishedAt: '2026-11-07T09:59:30.1234567+09:00', nextHeartbeatSec: 60, sessions, revive: [], ...extra }, now);
}
function s(id, eff, extra = {}) {
    return { session_id: id, kind: 'code', project: '案件', eff, prompt: '指示 ' + id, result: '', started: '', updated: '2026-11-07T09:00:00+09:00', finished: '', notified: '', bridge: '', title: 'セッション ' + id, ...extra };
}

test('時刻：PC が書く 7 桁の小数を読める（iPhone の Safari 向けに 3 桁にする）', () => {
    const d = core.parseTime('2026-11-07T09:35:29.8230104+09:00');
    assert.equal(d.toISOString(), '2026-11-07T00:35:29.823Z');
    assert.equal(core.parseTime(''), null);
    assert.equal(core.parseTime('だめ'), null);
    assert.equal(core.parseTime(null), null);
});

test('時間の欄：PC と同じ書き方', () => {
    const t = (o) => core.formatTime(o, now);
    assert.equal(t({ eff: 'running', started: '2026-11-07T09:58:31+09:00' }), '経過 1分29秒');
    assert.equal(t({ eff: 'running', started: '2026-11-07T08:30:00+09:00' }), '経過 1時間30分');
    assert.equal(t({ eff: 'running', started: '2026-11-07T09:59:50+09:00' }), '経過 10秒');
    assert.equal(t({ eff: 'permission', notified: '2026-11-07T09:12:00+09:00', updated: '2026-11-07T09:00:00+09:00' }), '09:12 から待機');
    assert.equal(t({ eff: 'done', started: '2026-11-07T06:52:00+09:00', finished: '2026-11-07T06:52:42+09:00' }), '06:52 完了（42秒）');
    assert.equal(t({ eff: 'confirmed', started: '2026-11-07T06:52:00+09:00', finished: '2026-11-07T06:52:42+09:00' }), '06:52 完了（42秒）');
    assert.equal(t({ eff: 'ended', started: '2026-11-07T06:52:00+09:00', finished: '2026-11-07T06:52:42+09:00' }), '06:52 完了');
    assert.equal(t({ eff: 'done', finished: '' }), '');
    assert.equal(t({ eff: 'stopped', finished: '2026-11-07T09:40:00+09:00' }), '09:40 中断');
    assert.equal(t({ eff: 'background', updated: '2026-11-07T09:41:00+09:00' }), '09:41 から');
    assert.equal(t({ eff: 'stale', lastContact: new Date('2026-11-07T09:20:00+09:00') }), '09:20 から連絡なし');
    assert.equal(t({ eff: 'idle', updated: '2026-11-07T09:05:00+09:00' }), '09:05');
    // 今日でなければ月/日を付ける
    assert.equal(t({ eff: 'idle', updated: '2026-11-06T21:04:00+09:00' }), '11/6 21:04');
});

test('snapshot のファイル名：競合コピーは読まない', () => {
    assert.equal(core.snapshotPcFromName('snapshot-MAIN-PC.json'), 'MAIN-PC');
    assert.equal(core.snapshotPcFromName('snapshot-MAIN-PC (conflicted copy).json'), null);
    assert.equal(core.snapshotPcFromName('snapshot-MAIN-PC（競合コピー）.json'), null);
    assert.equal(core.snapshotPcFromName('revive-MOBILE.json'), null);
});

test('snapshot：連絡なしの判定と古すぎるもの', () => {
    const fresh = snap('A', [s('1', 'running')]);
    assert.equal(fresh.stale, false);
    assert.equal(fresh.active, true);
    // 60 秒ごとの約束で 2 回分＋同期の余裕 120 秒 = 240 秒を超えたら連絡なし
    const old = core.normalizeSnapshot('A', { publishedAt: '2026-11-07T09:55:59+09:00', nextHeartbeatSec: 60, sessions: [] }, now);
    assert.equal(old.stale, true);
    const ok = core.normalizeSnapshot('A', { publishedAt: '2026-11-07T09:56:01+09:00', nextHeartbeatSec: 60, sessions: [] }, now);
    assert.equal(ok.stale, false);
    assert.equal(core.normalizeSnapshot('A', { publishedAt: '2026-10-30T09:00:00+09:00', sessions: [] }, now), null);
    assert.equal(core.normalizeSnapshot('A', null, now), null);
    assert.equal(core.normalizeSnapshot('A', { sessions: [] }, now), null);
    // PowerShell が 1 件だけの配列を配列にしなかったときも読む
    const one = core.normalizeSnapshot('A', { publishedAt: '2026-11-07T09:59:00+09:00', sessions: s('x', 'idle'), revive: { id: 'r' } }, now);
    assert.equal(one.sessions.length, 1);
    assert.equal(one.revive.length, 1);
});

test('一覧：状態の順、連絡なし、確認済み', () => {
    const a = snap('A', [
        s('idle1', 'idle'), s('done1', 'done', { finished: '2026-11-07T08:00:00+09:00', updated: '2026-11-07T08:00:00+09:00' }),
        s('done2', 'done', { finished: '2026-11-07T09:30:00+09:00', updated: '2026-11-07T09:30:00+09:00' }),
        s('perm', 'permission'), s('ended', 'ended'), s('chat', 'running', { kind: 'chat' }),
    ]);
    const b = core.normalizeSnapshot('B', { publishedAt: '2026-11-07T09:00:00+09:00', nextHeartbeatSec: 60, sessions: [s('b-run', 'running'), s('b-done', 'done')] }, now);
    const items = core.buildItems([a, b], { done1: '2026-11-07T08:00:00+09:00' });
    assert.deepEqual(items.map((o) => o.session_id + ':' + o.eff), [
        'perm:permission', 'b-run:stale', 'done2:done', 'b-done:done', 'idle1:idle', 'done1:confirmed', 'ended:ended',
    ]);
    assert.equal(items.find((o) => o.session_id === 'b-run').pc, 'B');
    // 確認したあとにまた完了したら（finished が変わったら）未確認に戻る
    const again = core.buildItems([a], { done1: '2026-11-07T07:00:00+09:00' });
    assert.equal(again.find((o) => o.session_id === 'done1').eff, 'done');
    assert.deepEqual(core.countItems(items), { running: 0, background: 0, permission: 1, done: 2 });
});

test('一覧：確認済みのセッションを開き直して待機中になっても確認済みのまま', () => {
    const fin = '2026-11-07T08:00:00+09:00';
    const a = snap('A', [
        s('reopened', 'idle', { finished: fin }), s('other-fin', 'idle', { finished: '2026-11-07T07:00:00+09:00' }), s('fresh', 'idle'),
    ]);
    const items = core.buildItems([a], { reopened: fin, fresh: '' });
    const eff = Object.fromEntries(items.map((o) => [o.session_id, o.eff]));
    assert.deepEqual(eff, { reopened: 'confirmed', 'other-fin': 'idle', fresh: 'idle' });
    assert.equal(items[items.length - 1].session_id, 'reopened');
});

test('完了をすべて確認済みにする（PC の Confirm-AllDone と同じ）', () => {
    const f1 = '2026-11-07T08:00:00+09:00';
    const f2 = '2026-11-07T09:30:00+09:00';
    const a = snap('A', [
        s('d1', 'done', { finished: f1 }), s('run', 'running'), s('perm', 'permission'), s('stop', 'stopped', { finished: f1 }),
        s('bg', 'background'), s('idle', 'idle'), s('nofin', 'done'),
    ]);
    const b = snap('B', [s('d2', 'done', { finished: f2 })]);
    const conf = { old: 'x' };
    const n = core.confirmAllDone(core.buildItems([a, b], conf), conf);
    assert.equal(n, 2);
    assert.deepEqual(conf, { old: 'x', d1: f1, d2: f2 });
    const eff = Object.fromEntries(core.buildItems([a, b], conf).map((o) => [o.session_id, o.eff]));
    assert.deepEqual(eff, { d1: 'confirmed', d2: 'confirmed', run: 'running', perm: 'permission', stop: 'stopped', bg: 'background', idle: 'idle', nofin: 'done' });
    // 2 回目は 0 件
    assert.equal(core.confirmAllDone(core.buildItems([a, b], conf), conf), 0);
    assert.equal(core.confirmAllDone([], {}), 0);
    // 確認したあとにまた完了したら未確認
    const a2 = snap('A', [s('d1', 'done', { finished: '2026-11-07T09:50:00+09:00' })]);
    assert.equal(core.buildItems([a2], conf)[0].eff, 'done');
});

test('並び替え：プロジェクト名の順（PC の Sort-Items と同じ）', () => {
    const list = [
        { session_id: 'd', project: '' }, { session_id: 'f', project: '101 アプリ開発' }, { session_id: 'b', project: 'utility-app' },
        { session_id: 'h', project: '101 アプリ開発' }, { session_id: 'c', project: '90 資料づくり' }, { session_id: 'e', project: '10 見積' },
        { session_id: 'a', project: '101 アプリ開発' }, { session_id: 'g', project: 'Claude練習' },
    ];
    const ids = (l) => l.map((o) => o.session_id).join('');
    assert.equal(ids(core.sortItems(list, 'state')), 'dfbhceag');
    assert.equal(ids(core.sortItems(list, 'project')), 'ecfhagbd');
    assert.equal(ids(list), 'dfbhceag', '元の並びは変えない');
    assert.deepEqual(core.sortItems([], 'project'), []);
});

test('開くリンク：決まった形のときだけ', () => {
    assert.equal(core.sessionLink({ bridge: 'cse_01AbC9' }), 'https://claude.ai/code/session_01AbC9');
    assert.equal(core.sessionLink({ bridge: '' }), '');
    assert.equal(core.sessionLink({ bridge: 'cse_x/../evil' }), '');
    assert.equal(core.sessionLink({ bridge: 'javascript:alert(1)' }), '');
});

test('回復してよい行', () => {
    assert.equal(core.reviveAllowed({ kind: 'code', eff: 'ended', title: 't', pc: 'A' }), true);
    assert.equal(core.reviveAllowed({ kind: 'code', eff: 'stale', title: 't', pc: 'A' }), true);
    for (const eff of ['running', 'permission', 'background']) assert.equal(core.reviveAllowed({ kind: 'code', eff, title: 't', pc: 'A' }), false, eff);
    assert.equal(core.reviveAllowed({ kind: 'code', eff: 'idle', title: '', pc: 'A' }), false);
    assert.equal(core.reviveAllowed({ kind: 'chat', eff: 'idle', title: 't', pc: 'A' }), false);
    assert.equal(core.isValidRequesterName('MOBILE'), true);
    assert.equal(core.isValidRequesterName('my phone'), false);
    assert.equal(core.isValidRequesterName('a(1)'), false);
});

test('回復の頼みのファイル：PC が読む形、1時間より古いものは捨て、20件まで', () => {
    const o = { pc: 'MAIN-PC', session_id: 'sid-1', title: '月末 請求書作成' };
    const req = core.newReviveRequest(o, now, '11111111-2222-3333-4444-555555555555');
    assert.deepEqual(req, { id: '11111111-2222-3333-4444-555555555555', target: 'MAIN-PC', session_id: 'sid-1', title: '月末 請求書作成', at: '2026-11-07T01:00:00.000Z' });
    const existing = {
        requests: [
            { id: 'old', target: 'X', session_id: 's', title: 't', at: '2026-11-07T08:59:00+09:00' },
            { id: 'keep', target: 'X', session_id: 's', title: 't', at: '2026-11-07T09:30:00+09:00' },
            null, 'ごみ',
        ],
    };
    const f = core.mergeRequestFile(existing, req, 'MOBILE', now);
    assert.equal(f.version, 1);
    assert.equal(f.from, 'MOBILE');
    assert.deepEqual(f.requests.map((r) => r.id), ['keep', req.id]);
    const many = { requests: Array.from({ length: 25 }, (_, i) => ({ id: 'r' + i, target: 'X', session_id: 's', title: 't', at: '2026-11-07T09:50:00+09:00' })) };
    const g = core.mergeRequestFile(many, req, 'MOBILE', now);
    assert.equal(g.requests.length, 20);
    assert.equal(g.requests[19].id, req.id);
    assert.equal(core.mergeRequestFile(null, req, 'MOBILE', now).requests.length, 1);
});

test('回復の結果：PC の snapshot から読む', () => {
    const o = { session_id: 'sid-1', pc: 'MAIN-PC' };
    const req = { id: 'R1', target: 'MAIN-PC', session_id: 'sid-1', title: 't', at: '2026-11-07T09:55:00+09:00' };
    const snapWith = (revive) => core.normalizeSnapshot('MAIN-PC', { publishedAt: '2026-11-07T09:59:00+09:00', sessions: [], revive }, now);
    assert.equal(core.reviveStatus(o, [], [], now), null);
    let st = core.reviveStatus(o, [req], [snapWith([])], now);
    assert.equal(st.code, 'requested');
    assert.equal(st.text, '回復（09:55 に頼んだもの）：' + core.REVIVE_MESSAGES.requested);
    st = core.reviveStatus(o, [req], [snapWith([{ id: 'R1', code: 'working' }])], now);
    assert.equal(st.code, 'working');
    st = core.reviveStatus(o, [req], [snapWith([{ id: 'R1', code: 'busy', detail: 'アプリでは返事の途中の表示でした' }])], now);
    assert.equal(st.code, 'busy');
    assert.match(st.text, /（アプリでは返事の途中の表示でした）$/);
    // 画面のロック中（2026-11-12）
    st = core.reviveStatus(o, [req], [snapWith([{ id: 'R1', code: 'locked', detail: '画面がロック中です' }])], now);
    assert.equal(st.code, 'locked');
    assert.equal(st.text, '回復（09:55 に頼んだもの）：' + core.REVIVE_MESSAGES.locked + '（画面がロック中です）');
    st = core.reviveStatus(o, [req], [snapWith([{ id: 'R1', code: 'へんな値' }])], now);
    assert.equal(st.code, 'error');
    // 別の PC の結果は見ない
    st = core.reviveStatus(o, [req], [core.normalizeSnapshot('OTHER', { publishedAt: '2026-11-07T09:59:00+09:00', sessions: [], revive: [{ id: 'R1', code: 'sent' }] }, now)], now);
    assert.equal(st.code, 'requested');
    // 15 分＋同期の余裕 2 分を過ぎても返事が無ければ timeout
    const late = { ...req, at: '2026-11-07T09:42:30+09:00' };
    assert.equal(core.reviveStatus(o, [late], [], now).code, 'timeout');
    const notYet = { ...req, at: '2026-11-07T09:43:30+09:00' };
    assert.equal(core.reviveStatus(o, [notYet], [], now).code, 'requested');
    // 同じ行に2回頼んだら、新しいほう
    const req2 = { ...req, id: 'R2', at: '2026-11-07T09:58:00+09:00' };
    st = core.reviveStatus(o, [req, req2], [snapWith([{ id: 'R1', code: 'sent' }])], now);
    assert.equal(st.req.id, 'R2');
    assert.equal(st.code, 'requested');
});

test('JSON の読み込み：BOM 付き・空', () => {
    assert.deepEqual(core.parseJsonText('﻿{"a":1}'), { a: 1 });
    assert.equal(core.parseJsonText(''), null);
    assert.equal(core.parseJsonText(null), null);
    assert.throws(() => core.parseJsonText('{'));
});

test('PC の最終更新の表示', () => {
    const a = snap('MAIN-PC', []);
    assert.equal(core.shareStatusText([a]), 'MAIN-PC：09:59:30 更新');
    assert.equal(core.shareStatusText([]), 'PC の情報がありません');
    void iso;
});

test('リモート操作が切れた会話：状態に「・切断」、詳細の文（PC の Format-RcOff と同じ）', () => {
    const items = core.buildItems([snap('MAIN-PC', [s('a', 'done', { rcOff: '2026-11-20T09:19:30.0000000+09:00' }), s('b', 'done')])], {});
    const a = items.find((o) => o.session_id === 'a');
    const b = items.find((o) => o.session_id === 'b');
    assert.equal(core.stateLabel(a), '完了・切断');
    assert.equal(core.stateLabel(b), '完了');
    assert.match(core.rcOffText(a), /11\/20 09:19 に起動し直した/);
    assert.match(core.rcOffText(a), /回復/);
    assert.equal(core.rcOffText(b), '');
    assert.match(core.rcOffText({ rcOff: 'noapp' }), /アプリが動いていません/);
});

test('アプリの名前（PC の Get-AppLabel と同じ）', () => {
    assert.equal(core.appLabel('claude-desktop'), 'Claude アプリ');
    assert.equal(core.appLabel('orca'), 'Orca');
    assert.equal(core.appLabel('t3-code'), 'T3 Code');
    assert.equal(core.appLabel('cli'), 'cli');
    assert.equal(core.appLabel(''), '');
    assert.equal(core.appLabel(undefined), '');
    assert.equal(core.appLabel(123), '');
    assert.equal(core.appLabel('<b>x</b>'), '');
    assert.equal(core.appLabel('a'.repeat(41)), '');
    assert.equal(core.appLabel('constructor'), 'constructor');
    const items = core.buildItems([snap('MAIN-PC', [s('a', 'done', { app: 'orca' })])], {});
    assert.equal(items[0].app, 'orca');
});
