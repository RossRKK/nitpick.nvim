-- What push and watch made of each issue on my PRs, kept on this machine in a
-- JSON file so a restart neither re-runs a resolver nor forgets what it did.

local M = {}

--- The records kept in the file at `path`; an unreadable file, or record, is none.
---@param path string
---@return nitpick.watch.Store
function M.new(path)
  return {
    load = function()
      local read, lines = pcall(vim.fn.readfile, path)
      if not read then
        return {}
      end
      local parsed, decoded = pcall(vim.json.decode, table.concat(lines, "\n"))
      local all = {}
      for key, rec in pairs(parsed and type(decoded) == "table" and decoded or {}) do
        if type(rec) == "table" and type(rec.attempted) == "table" and type(rec.issues) == "table" then
          all[key] = rec
        end
      end
      return all
    end,
    save = function(all)
      vim.fn.mkdir(vim.fs.dirname(path), "p")
      vim.fn.writefile({ vim.json.encode(all) }, path)
    end,
  }
end

return M
