# git_diff_viewer

ブランチ間の差分を、GitHub のように折りたたまず、前後の文脈付きでターミナルから見るためのコマンド。

- 比較範囲は GitHub の PR と同じ `merge-base(base, target)..target`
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
git_diff develop -- src/api           # パスで絞り込み
git_diff develop -s                   # 変更ファイル一覧
git_diff develop -p                   # less / delta でテキスト表示
git_diff develop -f                   # fzf でファイルを選びながらプレビュー
git_diff develop -o                   # プレーンな差分をファイルに保存
git_diff develop -r                   # Claude Code に差分をレビューさせる
```

オプションの一覧は `git_diff -h`。

### nvim 画面の操作

| キー | 動作 |
|---|---|
| `Tab` / `Shift-Tab` | 次 / 前のファイル |
| `]c` / `[c` | 次 / 前の変更箇所 |
| `Enter` | ファイルツリーで選択したファイルを開く |
| `g?` | キー一覧 |
| `q` | 終了 |

Nerd Font を使っていない端末では `GIT_DIFF_NO_ICONS=1` でアイコンを無効化できる。
