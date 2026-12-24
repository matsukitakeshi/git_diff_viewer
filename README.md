# git_diff_viewer

ブランチ間の差分を、GitHub のように折りたたまず、前後の文脈付きでターミナルから見るためのコマンド。

- 比較範囲は GitHub の PR と同じ `merge-base(base, target)..target`
  - 比較前に origin から fetch し、ローカルと `origin/` の新しい方を使うので、ローカルの develop が古くても関係ない差分が混ざらない
  - base を省略すると、今のブランチに PR があればその base ブランチを使う (gh が必要)
- 端末では専用設定の Neovim + [diffview.nvim](https://github.com/sindrets/diffview.nvim) で、ファイルツリー + 左右比較を表示 (折りたたみ無し)
  - 普段の nvim 設定には一切依存しない / 影響しない (`NVIM_APPNAME=git_diff` で分離)
  - プラグインは初回起動時に `~/.local/share/git_diff/` へ自動インストール
- パイプや Claude Code などから実行したときは色なしのプレーンテキストを出力するので、AI にそのまま読ませられる

## 必要なもの

- git, bash
- Neovim 0.10 以上 (無ければ less 表示にフォールバック)
- 任意: [fzf](https://github.com/junegunn/fzf) (`-f`), [delta](https://github.com/dandavison/delta) (`-p` 時に使用), [Claude Code](https://claude.com/claude-code) (`-r`)

## インストール

```bash
git clone https://github.com/matsukitakeshi/git_diff_viewer.git
ln -s "$PWD/git_diff_viewer/git_diff" ~/.local/bin/git_diff
```

## 使い方

```bash
git_diff                              # develop (無ければ main / master) との差分
git_diff main                         # main との差分
git_diff develop feature/xxx          # 今のブランチに関係なく develop...feature/xxx
git_diff feature/xxx                  # develop 上で実行した場合は develop...feature/xxx として扱う
git_diff --pr 123                     # PR #123 を GitHub と同じ base / head で (gh が必要)
git_diff develop -- src/api           # パスで絞り込み
git_diff develop -s                   # 変更ファイル一覧
git_diff develop -p                   # less / delta でテキスト表示
git_diff develop -f                   # fzf でファイルを選びながらプレビュー
git_diff develop -o                   # プレーンな差分をファイルに保存
git_diff develop -r                   # Claude Code に差分をレビューさせる
git_diff develop -n                   # fetch しない (オフライン時など)
```

オプションの一覧は `git_diff -h`。

### nvim 画面の操作

| キー | 動作 |
|---|---|
| `Tab` / `Shift-Tab` | 次 / 前のファイル |
| `]c` / `[c` | 次 / 前の変更箇所 |
| `Enter` | ファイルツリーで選択したファイルを開く |
| `Ctrl-←` / `Ctrl-→` (`Alt-h` / `Alt-l`) | カーソルのある窓の境界線を左右に動かす (`3` を前に付けると 3 倍動く)。マウスでドラッグしても動かせる |
| `g?` | キー一覧 |
| `q` | 終了 |

### Claude に質問する

差分画面のまま、右側のパネルで Claude Code に質問できる (`claude -p` を使うので Claude Code のサブスクで動作し、API キーは不要)。
回答中の `path:line` やファイル名を読み進めると、差分画面がその箇所へ移動してハイライトされる。
差分に含まれないファイル (Claude が確認のために参照したファイルなど) は、差分画面の上にプレビュー窓で表示される (`<CR>` でプレビューに入ってスクロール、`q` で閉じる)。

| キー | 動作 |
|---|---|
| `<Space>a` | カーソル行 / ビジュアル選択範囲について質問 |
| `<Space>r` | 差分全体をレビュー (`git_diff -r` で起動時に実行) |
| `<Space>p` | パネルの表示切替 |
| `<Space>n` | 新しい会話を始める |
| `]r` / `[r` | 回答に出てきた参照箇所を順に移動 |
| パネル内 `<CR>` / `i` / `<C-c>` / `q` | 該当箇所へ移動 / 続けて質問 / 中止 / 閉じる |

Claude はファイルの読み取りと `git diff` / `git log` / `git show` / `git blame` だけを許可されており、ファイルの編集はしない。
モデルを指定したい場合は `GIT_DIFF_CLAUDE_MODEL=sonnet git_diff` のように環境変数で指定する。

Nerd Font を使っていない端末では `GIT_DIFF_NO_ICONS=1` でアイコンを無効化できる。
