# 携帯版の使い始め

携帯のブラウザで各 PC のセッションの一覧を見て、切れたセッションの「回復」を頼むための Web ページです。
サーバーは持ちません。ページ（`web/public/`）は静的なファイルだけで、データは自分の Dropbox の中にしか置きません。

```
メインの PC の常駐アプリ ──書く──▶ Dropbox のアプリ専用フォルダ ◀──読む／頼みを書く── 携帯のページ
   snapshot-<PC名>.json                                            revive-MOBILE.json
```

- 携帯のページはブラウザから Dropbox の API を直接呼びます（ログインは PKCE。App secret は使いません）。
- 回復の頼みは `revive-MOBILE.json` に書きます。送る文と開くセッションは、メインの PC が自分の記録から決めます。
- 「確認済み」はその携帯のブラウザだけに覚えます。

## 1. Dropbox にアプリを登録する

1. https://www.dropbox.com/developers/apps を開き、「Create app」を押します。
2. 「Scoped access」→「App folder」（アプリ専用のフォルダだけに触れる）を選び、名前を付けます（世界で 1 つの名前）。
3. 「Permissions」のタブで `files.metadata.read`・`files.content.read`・`files.content.write` に印を付けて「Submit」を押します。
4. 「Settings」のタブで、次の 2 つを設定します。
   - 「OAuth 2」→「Redirect URIs」に、ページを置く URL（例：`https://<あなたのプロジェクト>.pages.dev/`）を足します。最後の `/` まで同じにします。
   - 「Allow public clients (Implicit Grant & PKCE)」を「Allow」にします。
5. 「App key」を `web/public/config.js` の `appKey` に入れます（秘密の値ではありません）。

## 2. ページを置く

`web/public` の中身を静的なファイルを置ける場所に置きます。Cloudflare Pages なら、次のように置けます（プロジェクト名は `web/package.json` の `deploy` を自分のものに変えてください）。

```powershell
npm --prefix web run deploy
```

`web/public/_headers` に、セキュリティのための HTTP ヘッダー（CSP など）が書いてあります。Cloudflare Pages 以外に置くときは、同じヘッダーを付けてください。

## 3. 共有フォルダをアプリ専用のフォルダに移す

1. 携帯のページで一度ログインすると、Dropbox に「アプリ／<アプリの名前>」のフォルダができます。
2. 各 PC の `%USERPROFILE%\.claude-taskboard\config.json` に、そのフォルダを書きます。

   ```json
   {"shareDir": "C:\\Users\\<名前>\\Dropbox\\アプリ\\<アプリの名前>"}
   ```

3. 各 PC の常駐アプリを起動し直します（トレイの「終了」→ スタートアップから起動、または `install.bat`）。

## 試し方

- 中身の試験：`npm --prefix web test`
- 画面の試験：本物の Dropbox につながず、にせの Dropbox で試せます。
  `node web/tools/serve-test.mjs --data <共有フォルダの代わりのフォルダ>` → http://localhost:8787/
  `--data` のフォルダに `snapshot-*.json` を置くと、それを読みます。

## セキュリティ

| 項目 | どうしたか |
|---|---|
| ログイン | パスワードは持たない。Dropbox のログイン（OAuth の PKCE）だけ。`state` で戻り先の取り違えを防ぐ |
| 触れる範囲 | Dropbox のアプリは「App folder」の許可で作るので、アプリ専用のフォルダの外は読めない・書けない |
| 秘密の値 | App secret は使わない。ログインを続ける鍵（refresh token）は、その携帯のブラウザの localStorage にだけ置く。「ログアウト」で Dropbox 側でも取り消す |
| XSS | 画面の文字はすべて `textContent` で入れる。CSP でスクリプトは自分のファイルだけ、通信先は Dropbox の API だけにする |
| 回復の頼み | 携帯が決められるのは「どのセッションか」だけ。動いている・許可待ちには送らない、同じセッションへは 5 分に 1 回まで、15 分より古い頼みは捨てる |

## できないこと

- 携帯への通知は出ません。ページを開いている間だけ、15 秒ごとに読み直します。
- メインの PC がスリープ中、または Claude のアプリが止まっているときは、回復できません。
