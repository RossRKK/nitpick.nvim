-- The review queue's marks per PR, kept on this machine: a PR marked as
-- replied to without a comment, and a muted PR. GitHub has nowhere to keep
-- either (a PR you were never subscribed to looks the same as one you
-- unsubscribed from), so they live in a JSON file.

local M = {}

---@class nitpick.queue.Mark
---@field replied { at: integer, commit: string }? marked as replied to at `commit`, at time `at`
---@field muted integer? when the PR was muted

---@class nitpick.queue.Marks
---@field get fun(key: string): nitpick.queue.Mark
---@field set_replied fun(key: string, commit: string, at: integer)
---@field set_muted fun(key: string, at: integer)

--- The marks kept in the file at `path`, keyed by queue.ref_key(); read afresh on every call.
---@param path string
---@return nitpick.queue.Marks
function M.new(path)
  local function load()
    local read, lines = pcall(vim.fn.readfile, path)
    if not read then
      return {}
    end
    local parsed, decoded = pcall(vim.json.decode, table.concat(lines, "\n"))
    return parsed and type(decoded) == "table" and decoded or {}
  end
  local function update(key, field, value)
    local all = load()
    all[key] = all[key] or {}
    all[key][field] = value
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    vim.fn.writefile({ vim.json.encode(all) }, path)
  end
  return {
    get = function(key)
      return load()[key] or {}
    end,
    set_replied = function(key, commit, at)
      update(key, "replied", { at = at, commit = commit })
    end,
    set_muted = function(key, at)
      update(key, "muted", at)
    end,
  }
end

return M
