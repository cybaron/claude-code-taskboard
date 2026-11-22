// 携帯版タスクボードの設定。
// appKey：Dropbox に登録したアプリの App key。秘密の値ではない（PKCE で入るので App secret は使わない）。
// requesterName：回復の頼みのファイルの名前（revive-<この名前>.json）。英数字と - だけ。PC の名前と同じにしない。
export const config = {
    appKey: '', // 自分で登録した Dropbox のアプリの App key を入れる（docs/mobile.md）
    requesterName: 'MOBILE',
    authorizeUrl: 'https://www.dropbox.com/oauth2/authorize',
    apiBase: 'https://api.dropboxapi.com',
    contentBase: 'https://content.dropboxapi.com',
};
