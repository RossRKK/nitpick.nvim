-- The review queue as a read-only buffer (nitpick://queue<repo root>): the
-- PRs that need my review and my own PRs, each list by tier, most pressing
-- first, redrawn whenever the queue changes. <CR> opens a PR (setup's open),
-- gx opens it in the browser, <M-c> marks it replied to and <M-x> mutes it.

local queue = require("nitpick.queue")

local M = {}

local URI_PREFIX = "nitpick://queue"

---@alias nitpick.queue.List "items"|"mine"
---@alias nitpick.Chunk { [1]: string, [2]: string? } text and its highlight group

---@class nitpick.QueueRow a row the layout drew a PR on
---@field pr nitpick.queue.PR
---@field verdict nitpick.queue.Verdict
---@field list nitpick.queue.List

---@class nitpick.QueueLayout
---@field lines string[]
---@field highlights { [1]: integer, [2]: integer, [3]: integer, [4]: string }[] row (1-based), start and end byte, group
---@field rows table<integer, nitpick.QueueRow> row (1-based) -> the PR drawn there

local LISTS = {
  { list = "items", title = "Review queue", empty = "nothing needs your review", tiers = queue.TIERS, by_author = true },
  { list = "mine", title = "My PRs", empty = "you have no open PRs here", tiers = queue.MINE_TIERS, by_author = false },
}

---@type fun(pr: nitpick.queue.PR, dir: string, list: nitpick.queue.List, verdict: nitpick.queue.Verdict)
local function default_open(pr)
  vim.ui.open(pr.url)
end

---@type fun(pr: nitpick.queue.PR): nitpick.Chunk[]
local function no_columns()
  return {}
end

-- Setup's hooks: what <CR> does with a PR, and the columns drawn before its title.
local open, columns = default_open, no_columns

local states = {} ---@type table<integer, { dir: string, rows: table<integer, nitpick.QueueRow> }>

local ns = vim.api.nvim_create_namespace("nitpick_queue")

local width -- defined below its caller

--- The buffer showing `dir`'s queue, made and drawn on first ask; nil outside a repo.
---@param dir string
---@return integer?
function M.buffer(dir)
  local key = queue.key(dir)
  if not key then
    return nil
  end
  local name = URI_PREFIX .. key
  for buf, _ in pairs(states) do
    if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_get_name(buf) == name then
      return buf
    end
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, name)
  vim.bo[buf].filetype = "nitpick_queue"
  states[buf] = { dir = dir, rows = {} }
  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    callback = function()
      states[buf] = nil
    end,
  })
  local function map(lhs, action, desc)
    vim.keymap.set("n", lhs, function()
      local row = states[buf].rows[vim.fn.line(".")]
      if row then
        action(row, states[buf].dir)
      end
    end, { buffer = buf, desc = desc })
  end
  map("<CR>", function(row, d)
    open(row.pr, d, row.list, row.verdict)
  end, "Open the PR under the cursor")
  map("gx", function(row)
    vim.ui.open(row.pr.url)
  end, "Open the PR under the cursor in the browser")
  map("<M-c>", function(row, d)
    if row.list == "items" then
      queue.mark_replied(d, row.pr)
    end
  end, "Mark the PR under the cursor as replied to (its author's turn)")
  map("<M-x>", function(row, d)
    if row.list == "items" then
      queue.mute(d, row.pr)
    end
  end, "Mute the PR under the cursor until requested by name again")
  M.redraw(buf)
  if not queue.cache[key] then
    queue.refresh(dir)
  end
  return buf
end

--- Draw `buf` from its repo's cached queue.
---@param buf integer
function M.redraw(buf)
  local state = states[buf]
  local layout = M.layout(queue.cache[queue.key(state.dir) or ""], vim.uv.now(), columns)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, layout.lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, h in ipairs(layout.highlights) do
    vim.api.nvim_buf_set_extmark(buf, ns, h[1] - 1, h[2], { end_col = h[3], hl_group = h[4] })
  end
  state.rows = layout.rows
end

--- `entry` (a queue cache entry, nil before the first fetch) laid out as the
--- buffer shows it, as of `now` (vim.uv.now()), `columns_of` giving each PR's
--- columns before its title.
---@param entry nitpick.queue.Entry?
---@param now integer
---@param columns_of fun(pr: nitpick.queue.PR): nitpick.Chunk[]
---@return nitpick.QueueLayout
function M.layout(entry, now, columns_of)
  local lines, highlights, rows = {}, {}, {}
  local function row(chunks)
    local text = ""
    for _, chunk in ipairs(chunks) do
      if chunk[2] then
        highlights[#highlights + 1] = { #lines + 1, #text, #text + #chunk[1], chunk[2] }
      end
      text = text .. chunk[1]
    end
    lines[#lines + 1] = text
  end

  if not entry then
    row({ { "Fetching the review queue\u{2026}", "Comment" } })
    return { lines = lines, highlights = highlights, rows = rows }
  end
  if entry.err then
    row({ { "Couldn't fetch the review queue: " .. entry.err, "DiagnosticError" } })
  end
  for _, spec in ipairs(LISTS) do
    local items = entry[spec.list]
    if items then
      if #lines > 0 then
        row({})
      end
      local title = { { spec.title, "Title" } }
      if spec.list == "items" and entry.repo then
        title[2] = { ("  %s/%s \u{b7} %s"):format(entry.repo.owner, entry.repo.name, M.ago(now - entry.at)), "Comment" }
      end
      row(title)
      if #items == 0 then
        row({ { "  " .. spec.empty, "Comment" } })
      end
      -- Numbers and columns padded to the widest, so the titles line up.
      local number_w, cols, cols_w = 0, {}, 0
      for i, it in ipairs(items) do
        number_w = math.max(number_w, #tostring(it.pr.number))
        cols[i] = columns_of(it.pr)
        cols_w = math.max(cols_w, width(cols[i]))
      end
      local tier
      for i, it in ipairs(items) do
        if it.verdict.tier ~= tier then
          tier = it.verdict.tier
          row({ { spec.tiers[tier].label, spec.tiers[tier].hl } })
        end
        local chunks = { { ("  #%-" .. number_w .. "d  "):format(it.pr.number), "Special" } }
        vim.list_extend(chunks, cols[i])
        if cols_w > 0 then
          chunks[#chunks + 1] = { (" "):rep(cols_w - width(cols[i]) + 2) }
        end
        chunks[#chunks + 1] = { it.pr.title }
        if spec.by_author then
          chunks[#chunks + 1] = { "  @" .. it.pr.author, "Comment" }
        end
        chunks[#chunks + 1] = { "  " .. it.verdict.reason, "Comment" }
        row(chunks)
        rows[#lines] = { pr = it.pr, verdict = it.verdict, list = spec.list }
      end
    end
  end
  return { lines = lines, highlights = highlights, rows = rows }
end

--- How long ago `ms` milliseconds is, roughly.
---@param ms integer
---@return string
function M.ago(ms)
  local min = math.floor(ms / 60000)
  return min < 1 and "just now" or ("%dm ago"):format(min)
end

--- The display width of `chunks`.
---@param chunks nitpick.Chunk[]
---@return integer
function width(chunks)
  local w = 0
  for _, c in ipairs(chunks) do
    w = w + vim.fn.strdisplaywidth(c[1])
  end
  return w
end

--- Set the hooks and keep every queue buffer drawn as the queue changes.
---@param opts { open: (fun(pr: nitpick.queue.PR, dir: string, list: nitpick.queue.List, verdict: nitpick.queue.Verdict))?, columns: (fun(pr: nitpick.queue.PR): nitpick.Chunk[])? }
---   open     what <CR> does with a PR; defaults to opening it in the browser
---   columns  chunks drawn before each PR's title
function M.setup(opts)
  open = opts.open or default_open
  columns = opts.columns or no_columns
  vim.api.nvim_create_autocmd("User", {
    group = vim.api.nvim_create_augroup("nitpick_queue_buffer", { clear = true }),
    pattern = "NitpickQueueChanged",
    callback = function()
      for buf, _ in pairs(states) do
        if vim.api.nvim_buf_is_valid(buf) then
          M.redraw(buf)
        end
      end
    end,
  })
end

return M
