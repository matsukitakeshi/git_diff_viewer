-- diffview の画面から Claude Code (claude -p) に質問するためのチャットパネル
-- 回答中の `path:line` を読むと、その箇所へ差分画面が移動してハイライトされる

local M = {}

local ns = vim.api.nvim_create_namespace("git_diff_ask")
local chat_buf, chat_win
local job
local session_id
local refs, ref_idx = {}, 0
local last_ref_key

local SYSTEM_PROMPT = [[
あなたはブランチ差分のコードレビューを手伝うアシスタントです。ユーザーはエディタで差分を見ながら質問しています。
- 日本語で、簡潔に答えてください。
- ファイルに触れるときはリポジトリルートからの相対パスで書き、特定の箇所なら `相対パス:行番号` または `相対パス:開始行-終了行` の形式で書いてください (行番号は比較先 (target) 側)。エディタがそのファイル・箇所へ自動で移動します。
- 差分は git diff / git log / git show で確認し、必要なら周辺のコードも読んでください。
- ファイルの編集はしないでください。
]]

-- 起動時に git_diff から渡される比較情報
local function diff_info()
  return {
    base = vim.env.GIT_DIFF_BASE or "?",
    target = vim.env.GIT_DIFF_TARGET or "HEAD",
    mb = vim.env.GIT_DIFF_MB or "",
    worktree = vim.env.GIT_DIFF_WT == "1",
  }
end

local root_cache
local function repo_root()
  if not root_cache then
    local out = vim.fn.systemlist({ "git", "rev-parse", "--show-toplevel" })
    root_cache = vim.v.shell_error == 0 and out[1] or vim.fn.getcwd()
  end
  return root_cache
end

----------------------------------------------------------------------
-- チャットパネル
----------------------------------------------------------------------

local function set_status(text)
  if chat_win and vim.api.nvim_win_is_valid(chat_win) then
    vim.wo[chat_win].winbar = " %#Title#Claude%* " .. text
  end
end

local function idle_status()
  set_status("%#Comment# i:質問 ⏎:移動 ]r:次の参照 q:閉じる%*")
end

local function ensure_buf()
  if chat_buf and vim.api.nvim_buf_is_valid(chat_buf) then
    return chat_buf
  end
  chat_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[chat_buf].filetype = "markdown"
  vim.bo[chat_buf].bufhidden = "hide"
  vim.api.nvim_buf_set_name(chat_buf, "Claude")
  local map = function(lhs, rhs, desc)
    vim.keymap.set("n", lhs, rhs, { buffer = chat_buf, desc = desc, nowait = true })
  end
  map("q", function() M.close() end, "パネルを閉じる")
  map("<CR>", function() M.jump_cursor_ref(true) end, "該当箇所へ移動")
  map("i", function() M.ask_prompt(nil) end, "続けて質問")
  map("a", function() M.ask_prompt(nil) end, "続けて質問")
  map("<C-c>", function() M.cancel() end, "生成を中止")
  -- 回答を読み進めるだけで差分画面が追従する
  vim.api.nvim_create_autocmd("CursorMoved", {
    buffer = chat_buf,
    callback = function() M.jump_cursor_ref(false) end,
  })
  return chat_buf
end

function M.open()
  ensure_buf()
  if chat_win and vim.api.nvim_win_is_valid(chat_win) then
    return chat_win
  end
  local prev = vim.api.nvim_get_current_win()
  vim.cmd("botright vsplit")
  chat_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(chat_win, chat_buf)
  vim.api.nvim_win_set_width(chat_win, math.max(60, math.floor(vim.o.columns * 0.33)))
  local wo = vim.wo[chat_win]
  wo.wrap = true
  wo.linebreak = true
  wo.number = false
  wo.relativenumber = false
  wo.signcolumn = "no"
  wo.foldenable = false
  wo.conceallevel = 2
  wo.winfixwidth = true
  wo.diff = false
  vim.cmd("wincmd =")
  idle_status()
  vim.api.nvim_set_current_win(prev)
  return chat_win
end

function M.close()
  if chat_win and vim.api.nvim_win_is_valid(chat_win) then
    vim.api.nvim_win_close(chat_win, true)
  end
  chat_win = nil
end

function M.toggle()
  if chat_win and vim.api.nvim_win_is_valid(chat_win) then
    M.close()
  else
    M.open()
  end
end

local function append(text)
  local buf = ensure_buf()
  local last = vim.api.nvim_buf_line_count(buf)
  local last_line = vim.api.nvim_buf_get_lines(buf, last - 1, last, false)[1] or ""
  local parts = vim.split(text, "\n", { plain = true })
  parts[1] = last_line .. parts[1]
  vim.api.nvim_buf_set_lines(buf, last - 1, last, false, parts)
  if chat_win and vim.api.nvim_win_is_valid(chat_win) and vim.api.nvim_get_current_win() ~= chat_win then
    vim.api.nvim_win_set_cursor(chat_win, { vim.api.nvim_buf_line_count(buf), 0 })
  end
end

function M.new_chat()
  M.cancel()
  session_id = nil
  refs, ref_idx = {}, 0
  if chat_buf and vim.api.nvim_buf_is_valid(chat_buf) then
    vim.api.nvim_buf_set_lines(chat_buf, 0, -1, false, { "" })
  end
  vim.notify("新しい会話を始めます", vim.log.levels.INFO)
end

----------------------------------------------------------------------
-- 参照 (path:line) への移動とハイライト
----------------------------------------------------------------------

-- 差分に含まれるファイル / リポジトリ内のファイル (参照の解決用、起動中はキャッシュ)
local file_cache = {}
local function file_list(kind)
  if file_cache[kind] then
    return file_cache[kind]
  end
  local cmd
  if kind == "diff" then
    local d = diff_info()
    cmd = { "git", "diff", "--name-only", d.worktree and d.mb or (d.mb .. ".." .. d.target) }
  else
    cmd = { "git", "ls-files" }
  end
  local out = vim.fn.systemlist(cmd)
  local set, list = {}, {}
  if vim.v.shell_error == 0 then
    for _, f in ipairs(out) do
      set[f] = true
      table.insert(list, f)
    end
  end
  file_cache[kind] = { set = set, list = list }
  return file_cache[kind]
end

-- Claude が書いたパス (ファイル名だけ / 途中から / 絶対パス) を実在するファイルに解決する
-- 差分に含まれるファイルを優先し、見つからなければ nil
local function resolve_one(p)
  p = p:gsub("^%./", "")
  local root = repo_root()
  if p:sub(1, #root + 1) == root .. "/" then
    p = p:sub(#root + 2)
  end
  for _, kind in ipairs({ "diff", "repo" }) do
    local files = file_list(kind)
    if files.set[p] then
      return p
    end
    local suffix = "/" .. p
    for _, f in ipairs(files.list) do
      if f:sub(-#suffix) == suffix then
        return f
      end
    end
  end
  return nil
end

local function resolve_path(p)
  -- Markdown の強調 (_path_ / __path__) で先頭に付いた _ は外す (__init__.py などはそのまま優先)
  local stripped = p:gsub("^_+", "")
  return resolve_one(p) or (stripped ~= p and stripped ~= "" and resolve_one(stripped)) or nil
end

-- 行内のファイル参照を全部拾う
--   `path:10` / `path:10-20` / `path#L10-L20` / 行番号なしの `path` や `file.ts`
local function parse_refs(line)
  local found = {}
  local init = 1
  while true do
    local s, e, path = line:find("([%w_%-%./]*[%w_%-]%.%w+)", init)
    if not s then
      break
    end
    local rest = line:sub(e + 1)
    local a, b, x, y = rest:find("^:(%d+)%-?(%d*)")
    if not a then
      a, b, x, y = rest:find("^#L(%d+)%-?L?(%d*)")
    end
    if a then
      e = e + b
    end
    local resolved = resolve_path(path)
    if resolved then
      local l1 = tonumber(x)
      table.insert(found, { path = resolved, l1 = l1, l2 = tonumber(y) or l1, s = s, e = e + 1 })
    end
    init = e + 1
  end
  return found
end

local function ref_key(ref)
  return ref.path .. ":" .. (ref.l1 or "") .. "-" .. (ref.l2 or "")
end

local function ref_label(ref)
  return ref.l1 and (ref.path .. ":" .. ref.l1) or ref.path
end

-- 行番号の無い参照は最初の変更箇所へ
local function first_change(winid)
  return vim.api.nvim_win_call(winid, function()
    for l = 1, vim.api.nvim_buf_line_count(0) do
      if vim.fn.diff_hlID(l, 1) ~= 0 then
        return l
      end
    end
    return 1
  end)
end

local function highlight(buf, l1, l2)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and b ~= chat_buf then
      vim.api.nvim_buf_clear_namespace(b, ns, 0, -1)
    end
  end
  local n = vim.api.nvim_buf_line_count(buf)
  l1 = math.max(1, math.min(l1, n))
  l2 = math.max(l1, math.min(l2, n))
  for l = l1, l2 do
    vim.api.nvim_buf_set_extmark(buf, ns, l - 1, 0, {
      line_hl_group = "GitDiffAskRef",
      sign_text = l == l1 and "▶" or nil,
      priority = 200,
    })
  end
  vim.api.nvim_buf_set_extmark(buf, ns, l1 - 1, 0, {
    virt_text = { { " ◀ Claude ", "GitDiffAskTag" } },
    virt_text_pos = "eol",
  })
end

local function place_in_view(view, ref, focus)
  local layout = view.cur_layout
  local w = layout.b
  -- 削除されたファイルなどで target 側が空なら base 側を使う
  if not (w and w.id and vim.api.nvim_win_is_valid(w.id)) or (w.file and w.file.nulled) then
    w = layout.a
  end
  if not (w and w.id and vim.api.nvim_win_is_valid(w.id)) then
    return
  end
  local buf = vim.api.nvim_win_get_buf(w.id)
  local n = vim.api.nvim_buf_line_count(buf)
  local l1 = ref.l1 or first_change(w.id)
  local l2 = ref.l1 and ref.l2 or l1
  vim.api.nvim_win_set_cursor(w.id, { math.max(1, math.min(l1, n)), 0 })
  vim.api.nvim_win_call(w.id, function() vim.cmd("normal! zz") end)
  highlight(buf, l1, l2)
  if focus then
    vim.api.nvim_set_current_win(w.id)
  end
end

-- 差分に含まれないファイルは、差分画面の上にプレビュー窓で表示する (比較先 (target) 側の内容)
local preview_win

local function close_preview()
  if preview_win and vim.api.nvim_win_is_valid(preview_win) then
    vim.api.nvim_win_close(preview_win, true)
  end
  preview_win = nil
end

local function file_lines(path)
  local d = diff_info()
  if not d.worktree then
    local out = vim.fn.systemlist({ "git", "-C", repo_root(), "show", d.target .. ":" .. path })
    if vim.v.shell_error == 0 then
      return out
    end
  end
  local file = repo_root() .. "/" .. path
  if vim.fn.filereadable(file) == 1 then
    return vim.fn.readfile(file)
  end
end

local function open_outside(ref, focus)
  local lines = file_lines(ref.path)
  if not lines then
    vim.notify("ファイルが見つかりません: " .. ref.path, vim.log.levels.WARN)
    return
  end
  close_preview()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].bufhidden = "wipe"
  local ft = vim.filetype.match({ filename = ref.path, buf = buf })
  if ft then
    vim.bo[buf].filetype = ft
  end
  vim.keymap.set("n", "q", close_preview, { buffer = buf, nowait = true, desc = "プレビューを閉じる" })
  vim.keymap.set("n", "<Esc>", close_preview, { buffer = buf, nowait = true, desc = "プレビューを閉じる" })

  -- ファイルツリーと Claude パネルの間 (差分の領域) に重ねる
  local left, right = 0, vim.o.columns
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local cfg = vim.api.nvim_win_get_config(w)
    if cfg.relative == "" then
      local pos = vim.api.nvim_win_get_position(w)
      local b = vim.api.nvim_win_get_buf(w)
      if w == chat_win then
        right = math.min(right, pos[2] - 1)
      elseif vim.bo[b].filetype == "DiffviewFiles" then
        left = math.max(left, pos[2] + vim.api.nvim_win_get_width(w) + 1)
      end
    end
  end
  preview_win = vim.api.nvim_open_win(buf, focus, {
    relative = "editor",
    row = 1,
    col = left,
    width = math.max(30, right - left - 2),
    height = math.max(5, vim.o.lines - 5),
    border = "rounded",
    title = (" %s (差分外のファイル)  q:閉じる "):format(ref.path),
    title_pos = "center",
    zindex = 40,
  })
  vim.wo[preview_win].number = true
  vim.wo[preview_win].cursorline = true
  vim.wo[preview_win].wrap = false
  vim.wo[preview_win].foldenable = false
  local l1 = math.min(ref.l1 or 1, #lines)
  vim.api.nvim_win_set_cursor(preview_win, { math.max(1, l1), 0 })
  vim.api.nvim_win_call(preview_win, function() vim.cmd("normal! zz") end)
  highlight(buf, l1, ref.l1 and ref.l2 or l1)
end

function M.jump(ref, focus)
  local ok, lib = pcall(require, "diffview.lib")
  local view = ok and lib.get_current_view() or nil
  if not view then
    return open_outside(ref, focus)
  end
  close_preview()
  if view.cur_entry and view.cur_entry.path == ref.path then
    return place_in_view(view, ref, focus)
  end
  local in_diff = false
  for _, f in view.files:iter() do
    if f.path == ref.path then
      in_diff = true
      break
    end
  end
  if not in_diff then
    return open_outside(ref, focus)
  end
  local cur = vim.api.nvim_get_current_win()
  view:set_file_by_path(ref.path, false, false)
  local tries = 0
  local function wait()
    tries = tries + 1
    if view.cur_entry and view.cur_entry.path == ref.path and view.cur_layout:is_files_loaded() then
      vim.defer_fn(function()
        place_in_view(view, ref, focus)
        if not focus and vim.api.nvim_win_is_valid(cur) then
          vim.api.nvim_set_current_win(cur)
        end
      end, 30)
    elseif tries < 60 then
      vim.defer_fn(wait, 50)
    end
  end
  wait()
end

-- チャット内のカーソル位置にある参照へ移動
function M.jump_cursor_ref(focus)
  local line = vim.api.nvim_get_current_line()
  local found = parse_refs(line)
  if #found == 0 then
    last_ref_key = nil
    if focus then
      vim.notify("この行にファイルへの参照がありません", vim.log.levels.INFO)
    end
    return
  end
  local col = vim.api.nvim_win_get_cursor(0)[2] + 1
  local ref = found[1]
  for _, r in ipairs(found) do
    if col >= r.s and col < r.e then
      ref = r
    end
  end
  local key = vim.api.nvim_win_get_cursor(0)[1] .. ":" .. ref_key(ref)
  if not focus and key == last_ref_key then
    return
  end
  last_ref_key = key
  M.jump(ref, focus)
end

-- 最新の回答に出てきた参照を順に巡る
function M.next_ref(step)
  if #refs == 0 then
    vim.notify("参照はまだありません", vim.log.levels.INFO)
    return
  end
  ref_idx = (ref_idx + step - 1) % #refs + 1
  local ref = refs[ref_idx]
  vim.api.nvim_echo({ { ("[%d/%d] %s"):format(ref_idx, #refs, ref_label(ref)), "Comment" } }, false, {})
  M.jump(ref, true)
end

-- 回答中の参照を集め、ジャンプできる箇所に下線を引く
local function collect_refs(start_line)
  refs, ref_idx = {}, 0
  local seen = {}
  local lines = vim.api.nvim_buf_get_lines(chat_buf, start_line, -1, false)
  for i, line in ipairs(lines) do
    for _, r in ipairs(parse_refs(line)) do
      vim.api.nvim_buf_set_extmark(chat_buf, ns, start_line + i - 1, r.s - 1, {
        end_col = r.e - 1,
        hl_group = "GitDiffAskLink",
      })
      local key = ref_key(r)
      if not seen[key] then
        seen[key] = true
        table.insert(refs, r)
      end
    end
  end
end

----------------------------------------------------------------------
-- Claude 呼び出し
----------------------------------------------------------------------

-- 現在のカーソル位置 / 選択範囲を文脈として集める
local function current_context(range)
  local ctx = {}
  local win = vim.api.nvim_get_current_win()
  if win == chat_win then
    return ctx
  end
  local ok, lib = pcall(require, "diffview.lib")
  local view = ok and lib.get_current_view() or nil
  if view and view.cur_layout then
    for _, w in ipairs({ view.cur_layout.a, view.cur_layout.b }) do
      if w and w.id == win and w.file then
        ctx.path = w.file.path
        ctx.side = w.file.symbol == "a" and "比較元 (base) 側" or "比較先 (target) 側"
      end
    end
    -- ファイルツリーなど差分以外の窓にいるときはファイル名だけ渡す
    if not ctx.path then
      ctx.path = view.cur_entry and view.cur_entry.path or nil
      return ctx
    end
  end
  if not ctx.path then
    local name = vim.api.nvim_buf_get_name(0)
    if name ~= "" and not name:match("^%a+://") then
      ctx.path = vim.fn.fnamemodify(name, ":.")
    end
  end
  if ctx.path then
    local l1, l2
    if range then
      l1, l2 = range[1], range[2]
      ctx.code = table.concat(vim.api.nvim_buf_get_lines(0, l1 - 1, l2, false), "\n")
    else
      l1 = vim.api.nvim_win_get_cursor(0)[1]
      l2 = l1
    end
    ctx.l1, ctx.l2 = l1, l2
  end
  return ctx
end

local function loc_label(ctx)
  if not ctx.path then
    return nil
  end
  if not ctx.l1 then
    return ctx.path
  end
  return ctx.path .. ":" .. (ctx.l1 == ctx.l2 and ctx.l1 or (ctx.l1 .. "-" .. ctx.l2))
end

local function build_prompt(question, ctx)
  local d = diff_info()
  local lines = {}
  if not session_id then
    local range = d.worktree and d.mb or (d.mb .. ".." .. d.target)
    vim.list_extend(lines, {
      ("[レビュー中の差分] %s...%s (merge-base: %s%s)"):format(d.base, d.target, d.mb:sub(1, 10), d.worktree and ", 未コミット含む" or ""),
      ("差分の確認コマンド: `git diff %s`"):format(range),
      "",
    })
  end
  if ctx.path then
    local loc = ""
    if ctx.l1 then
      loc = ":" .. (ctx.l1 == ctx.l2 and tostring(ctx.l1) or (ctx.l1 .. "-" .. ctx.l2))
    end
    table.insert(lines, ("[見ている場所] %s%s%s"):format(ctx.path, loc, ctx.side and (" (" .. ctx.side .. ")") or ""))
    if ctx.code then
      vim.list_extend(lines, { "```", ctx.code, "```" })
    end
    table.insert(lines, "")
  end
  table.insert(lines, "[質問] " .. question)
  return table.concat(lines, "\n")
end

-- claude が Claude Code の中から起動された場合でも独立して動くよう、関連する環境変数を外す
local function clean_env()
  local env = vim.fn.environ()
  for k in pairs(env) do
    if k == "CLAUDECODE" or k:match("^CLAUDE_CODE_") or k == "CLAUDE_PID" then
      env[k] = nil
    end
  end
  return env
end

local function tool_summary(block)
  local input = block.input or {}
  local detail = input.command or input.file_path or input.pattern or input.path or ""
  return ("> ⚙ %s %s"):format(block.name or "tool", detail):gsub("\n", " ")
end

function M.ask(question, ctx, title)
  if job then
    vim.notify("回答の生成中です (<C-c> で中止)", vim.log.levels.WARN)
    return
  end
  if vim.fn.executable("claude") == 0 then
    vim.notify("claude コマンドが見つかりません", vim.log.levels.ERROR)
    return
  end
  ctx = ctx or {}
  M.open()
  local buf = ensure_buf()
  local header = { "", "## ❯ " .. (title or question) }
  if ctx.path then
    table.insert(header, "_" .. loc_label(ctx) .. "_")
  end
  vim.list_extend(header, { "", "" })
  if vim.api.nvim_buf_line_count(buf) == 1 and vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == "" then
    table.remove(header, 1)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, header)
  else
    vim.api.nvim_buf_set_lines(buf, -1, -1, false, header)
  end
  local answer_start = vim.api.nvim_buf_line_count(buf) - 1
  vim.api.nvim_win_set_cursor(chat_win, { vim.api.nvim_buf_line_count(buf), 0 })

  local cmd = {
    "claude", "-p", build_prompt(question, ctx),
    "--output-format", "stream-json", "--verbose", "--include-partial-messages",
    "--append-system-prompt", SYSTEM_PROMPT,
    "--allowedTools", "Read", "Grep", "Glob", "Bash(git diff:*)", "Bash(git log:*)", "Bash(git show:*)", "Bash(git blame:*)",
    "--disallowedTools", "Edit", "Write", "NotebookEdit",
  }
  if session_id then
    vim.list_extend(cmd, { "--resume", session_id })
  end
  if vim.env.GIT_DIFF_CLAUDE_MODEL then
    vim.list_extend(cmd, { "--model", vim.env.GIT_DIFF_CLAUDE_MODEL })
  end

  local pending = ""
  local streamed = false -- テキストを delta で受け取ったか
  local need_newline = false
  local spinner = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
  local tick = 0
  local timer = vim.uv.new_timer()
  timer:start(0, 100, vim.schedule_wrap(function()
    tick = tick + 1
    set_status(("%%#DiagnosticInfo#%s 考え中…%%*  %%#Comment#<C-c>:中止%%*"):format(spinner[tick % #spinner + 1]))
  end))

  local function handle(ev)
    if ev.session_id then
      session_id = ev.session_id
    end
    if ev.type == "stream_event" and ev.event then
      local e = ev.event
      if e.type == "content_block_delta" and e.delta and e.delta.type == "text_delta" then
        if need_newline then
          append("\n\n")
          need_newline = false
        end
        streamed = true
        append(e.delta.text)
      end
    elseif ev.type == "assistant" and ev.message then
      for _, block in ipairs(ev.message.content or {}) do
        if block.type == "tool_use" then
          append("\n" .. tool_summary(block) .. "\n")
          need_newline = true
        elseif block.type == "text" and not streamed then
          append(block.text)
        end
      end
      streamed = false
    elseif ev.type == "result" then
      if ev.is_error then
        append("\n\n**エラー:** " .. tostring(ev.result or ev.subtype) .. "\n")
      end
    end
  end

  local function on_stdout(_, data)
    if not data then
      return
    end
    pending = pending .. data
    while true do
      local nl = pending:find("\n", 1, true)
      if not nl then
        break
      end
      local line = pending:sub(1, nl - 1)
      pending = pending:sub(nl + 1)
      if line ~= "" then
        vim.schedule(function()
          local ok, ev = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
          if ok and type(ev) == "table" then
            handle(ev)
          end
        end)
      end
    end
  end

  local stderr = {}
  job = vim.system(cmd, {
    cwd = repo_root(),
    env = clean_env(),
    clear_env = true,
    text = true,
    stdout = on_stdout,
    stderr = function(_, data)
      if data then
        table.insert(stderr, data)
      end
    end,
  }, function(res)
    vim.schedule(function()
      timer:stop()
      timer:close()
      job = nil
      if res.code ~= 0 and res.signal ~= 15 and #stderr > 0 then
        append("\n\n**エラー:** " .. table.concat(stderr):gsub("%s+$", "") .. "\n")
      elseif res.signal == 15 then
        append("\n\n_(中止しました)_\n")
      end
      append("\n")
      idle_status()
      collect_refs(answer_start)
      -- 最初の参照箇所へ自動で移動 (フォーカスはそのまま)
      if #refs > 0 then
        ref_idx = 1
        M.jump(refs[1], false)
      end
    end)
  end)
end

function M.cancel()
  if job then
    job:kill(15)
  end
end

-- 質問を入力してもらって送る。range があれば選択範囲をコードとして添付
function M.ask_prompt(range)
  local ctx = current_context(range)
  local label = ctx.path and ("Claude (%s)> "):format(vim.fn.fnamemodify(loc_label(ctx), ":t")) or "Claude> "
  vim.ui.input({ prompt = label }, function(q)
    if q and vim.trim(q) ~= "" then
      M.ask(q, ctx)
    end
  end)
end

function M.review()
  M.ask("この差分をレビューしてください。バグ・考慮漏れ・既存コードとの不整合を重要な順に挙げ、各指摘には必ず該当箇所を `path:line` で付けてください。", {}, "差分全体をレビュー")
end

function M.setup()
  vim.api.nvim_set_hl(0, "GitDiffAskRef", { bg = "#3d3a1e", default = true })
  vim.api.nvim_set_hl(0, "GitDiffAskLink", { fg = "#7dcfff", underline = true, default = true })
  vim.api.nvim_set_hl(0, "GitDiffAskTag", { fg = "#1a1b26", bg = "#e0af68", bold = true, default = true })

  vim.keymap.set("n", "<leader>a", function() M.ask_prompt(nil) end, { desc = "Claude に質問 (カーソル行)" })
  vim.keymap.set("x", "<leader>a", function()
    local l1, l2 = vim.fn.line("v"), vim.fn.line(".")
    if l1 > l2 then
      l1, l2 = l2, l1
    end
    vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
    M.ask_prompt({ l1, l2 })
  end, { desc = "Claude に質問 (選択範囲)" })
  vim.keymap.set("n", "<leader>r", M.review, { desc = "Claude に差分全体をレビューさせる" })
  vim.keymap.set("n", "<leader>p", M.toggle, { desc = "Claude パネルの表示切替" })
  vim.keymap.set("n", "<leader>n", M.new_chat, { desc = "Claude と新しい会話" })
  vim.keymap.set("n", "]r", function() M.next_ref(1) end, { desc = "次の Claude 参照箇所" })
  vim.keymap.set("n", "[r", function() M.next_ref(-1) end, { desc = "前の Claude 参照箇所" })
end

return M
