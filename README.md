# Claude Code タスクボード

Claude Code のセッションを何本も同時に動かす人のための、Windows のタスクトレイ常駐アプリです。
どのセッションが「実行中」「完了」「許可待ち」なのかを一覧で見せ、リモート操作が切れたセッションを、出先の PC や携帯から立ち上げ直せます。

![Claude Code タスクボード](docs/images/hero.png)

## 2 つの大きな機能

### 1. 頼みっぱなしを防ぐ

メインの PC 1 台でも使えます。Claude Code に作業をいくつも頼んでいると、「どれが終わったのか」「どれが許可を待って止まっているのか」が分からなくなります。頼んだまま忘れてしまうこともあります。

タスクボードは全部のセッションを 1 つの一覧に並べます。

- 並びは「許可待ち → 実行中 → 裏で作業中 → 完了 → … → 確認済み」。手を止めて見るべきものが一番上に来ます。
- 終わった作業は行をクリックして見るまで「未確認の完了」として残ります。トレイのアイコンも緑のままです。見たものは「確認済み」になって下に移ります。
- 完了と許可待ちは、Windows の通知でも知らせます（通知は止められます）。
- 行をクリックすると、Claude のアプリでそのセッションが開きます。
- ほかに、途中で止めた「中断」とサブエージェントなどが動いている「裏で作業中」の状態があり、定期実行の回をまとめて消すボタンもあります。

### 2. 切れたセッションを、出先の PC や携帯から立ち上げ直す

2 台以上で使うときの機能です。自宅や事務所のメインの PC で Claude Code を動かし、出先の PC や携帯から claude.ai のリモート操作で指示を出す使い方では、メインの PC の Claude のアプリが起動し直すなどで、セッションのリモート操作が切れることがあります。切れると、出先からはそのセッションを開けません。

タスクボードはメインの PC の一覧を Dropbox を通して出先の PC と携帯にも見せます。

- 切れたと見られるセッションには「・切断」の印が付きます（Claude のアプリが起動し直したあと、動いていないもの）。
- 行を右クリックして「回復」を押すと、メインの PC の常駐アプリが Claude のアプリでそのセッションを開き、決まった確認の文を送ります。発言するとリモート操作がつながり直し、出先からまた開けるようになります。
- 携帯からはブラウザで開く Web ページ（携帯版）で一覧を見て、「回復」を頼めます。
- 送る文と開くセッションは、メインの PC が自分の記録から決めます。出先から送られてくるのは「どのセッションを回復したいか」だけです。動いている・許可待ちのセッションや、入力欄に書きかけがあるときは送りません。

## 必要なもの

- Windows 10 / 11（Windows PowerShell 5.1。最初から入っています）
- Claude のデスクトップアプリ（Claude Code を使う）
- 2 台以上で使うとき・携帯で見るとき：両方の PC に Dropbox（共有フォルダとして使います）
- 携帯版を使うとき：Dropbox に自分でアプリを登録し、Web ページを置く場所（Cloudflare Pages など。静的なファイルだけで動きます）

## 入れ方

1. このリポジトリを ZIP でダウンロードして展開します（または `git clone`）。
2. `ClaudeTaskBoard\install.bat` をダブルクリックします。
   - 本体を `D:\bin\ClaudeTaskBoard`（D ドライブが無い PC では `C:\bin\ClaudeTaskBoard`）に写します。
   - Claude Code の設定（`%USERPROFILE%\.claude\settings.json`）に、状態を記録するフックを足します。今ある設定は残します。
   - Windows にログインしたときに起動するよう、スタートアップに登録します。
3. タスクトレイにアイコンが出たら完了です。開いている Claude Code のセッションは、一度閉じて開き直してください。

やめるときは `ClaudeTaskBoard\uninstall.bat` を動かします（フックとスタートアップの登録を外します）。

### 2 台以上で使うとき

両方の PC に同じように入れます。共有フォルダは Dropbox の自分のフォルダの下の `claude-taskboard-share` に自動で決まります。
別の場所にするときは、`%USERPROFILE%\.claude-taskboard\config.json` に次のように書きます。

```json
{"shareDir": "D:\\Dropbox\\どこか\\claude-taskboard-share"}
```

共有フォルダには指示と結果の文が入ります。ほかの人と共有していないフォルダにしてください。

### 携帯版

`web/public` が携帯版の Web ページです。Dropbox へのアプリの登録と、ページの置き方は [docs/mobile.md](docs/mobile.md) にあります。

## 使い方の詳細

画面の見方、「回復」の決まり、画面がロックされているときの回復などは、[ClaudeTaskBoard/README.txt](ClaudeTaskBoard/README.txt) にあります。

## しくみ

```
各 PC の Claude Code ──フック──▶ その PC の状態ファイル
                                    │
                         常駐アプリが 1 つにまとめる
                                    ▼
                  Dropbox の共有フォルダ（snapshot-<PC名>.json）
                     ▲                         ▲
            ほかの PC の常駐アプリ        携帯版の Web ページ
            （一覧・通知・回復の頼み）   （一覧・回復の頼み）
```

- フックは Dropbox に直接書きません。常駐アプリが状態をまとめて書きます。
- 読む側は回復の頼み（`revive-<PC名>.json`、PC ごとに別のファイル）のほかは書き戻しません。2 台で同じファイルに書いて競合コピーができるのを防ぐためです。
- 相手の PC や Dropbox が止まったときは、「連絡なし」と出して知らせます。

## 試験

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests\core-test.ps1
```

```powershell
npm --prefix web test
```

1 つ目の試験はコマンド プロンプトか Windows PowerShell から動かしてください。PowerShell 7（pwsh）の中から動かすと、5.1 が 7 のモジュールの場所を引き継ぐので失敗します。

## 気をつけること

- 個人で作って使っているお試し版です。Claude のアプリの画面の作りが変わると、「回復」の打ち込みが動かなくなることがあります。
- 「・切断」は、Claude のアプリが起動し直したことから見分けています。ほかの理由で切れたセッションは見分けられません。
- 「回復」は確認の文を 1 つ送るので、会話にそのやりとりが残り、利用量も少し使います。
- Anthropic の公式のツールではありません。

## 作った人

[ワンスリー企画](https://onethree-p.com/)（建設業向けの AI 活用の支援）が、自分の仕事のために Claude Code といっしょに作りました。

## ライセンス

[MIT License](LICENSE)

---

**English summary:** A Windows tray app for people who run many Claude Code sessions at once. It lists every session as running / done / waiting for permission so nothing gets forgotten, and — when you drive a home PC from another PC or your phone via Remote Control — it marks sessions whose Remote Control link has dropped and lets you "revive" them remotely (the home PC reopens the session in the Claude app and sends a short check-in message). Sync between PCs goes through a Dropbox folder; the mobile page is a static web page using the Dropbox API (PKCE). UI is in Japanese.
