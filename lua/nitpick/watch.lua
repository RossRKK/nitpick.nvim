-- Push and watch: my open PRs' issues handed to a resolver, one at a time per PR.

local M = {}

---@class nitpick.resolver.PR
---@field owner string
---@field repo string
---@field number integer
---@field head_ref string branch name
---@field head_oid string head commit the issue was seen on
---@field base_ref string
---@field stacked boolean base is not the default branch
---@field dir string the repo's main worktree root

---@alias nitpick.resolver.Issue
---| { kind: "check", pr: nitpick.resolver.PR, id: string, name: string, url: string? }
---| { kind: "thread", pr: nitpick.resolver.PR, id: string, thread_id: string, path: string?, line: integer?, comments: { author: string, body: string }[] }
---| { kind: "comment", pr: nitpick.resolver.PR, id: string, pr_node_id: string, comments: { author: string, body: string }[] } a top-level comment, then those after it; id: comment:<databaseId>:<updatedAt>, so an edit is a new issue; pr_node_id: the PR's node id, which the answer is posted on
---| { kind: "conflict", pr: nitpick.resolver.PR, id: string } id: conflict:<base tip oid>, so the base moving on is a new issue
---| { kind: "restack", pr: nitpick.resolver.PR, id: string, base_oid: string, old_base_oid: string? } id: restack:<base_oid>; old_base_oid: for rebase --onto base_oid old_base_oid

---@alias nitpick.resolver.Resolution
---| { kind: "fixed", sha: string, reply: string? } pushed; reply is required for a thread or a comment
---| { kind: "reported", report: string } not trivial: a report for the next agent
---| { kind: "failed", error: string } the resolver itself broke
---| { kind: "no_action", reason: string } nothing to change (a faulty bot, a stale conflict): clears it for this head

---@class nitpick.resolver.Report a resolver's report on an issue it didn't fix
---@field issue nitpick.resolver.Issue
---@field report string

--- Called once per issue. It must call `done` exactly once, later, on the main loop:
--- until it does, the PR's other issues wait.
---@alias nitpick.resolver.Resolver fun(issue: nitpick.resolver.Issue, done: fun(resolution: nitpick.resolver.Resolution))

---@alias nitpick.watch.Status
---| { state: "detected", head_oid: string } waiting its turn
---| { state: "resolving", head_oid: string }
---| { state: "fixed", head_oid: string, sha: string } head_oid is the head it was fixed from
---| { state: "reported", head_oid: string, report: string }
---| { state: "failed", head_oid: string, error: string }
---| { state: "no_action", head_oid: string, reason: string } holds for head_oid only, but a comment's for as long as it's unedited

---@class nitpick.watch.PrRecord what is kept of one PR
---@field attempted table<string, true> the issue ids the resolver has been given
---@field issues table<string, nitpick.watch.Status> by issue id

---@class nitpick.watch.Store
---@field load fun(): table<string, nitpick.watch.PrRecord> by watch key
---@field save fun(all: table<string, nitpick.watch.PrRecord>)

---@class nitpick.watch.GitHub the calls a fixed thread or comment needs, run inside a coroutine
---@field reply fun(thread_id: string, body: string): boolean, string?
---@field resolve_thread fun(thread_id: string): boolean, string?
---@field post_on_pr fun(pr_node_id: string, body: string): boolean, string? a new top-level comment on the PR

---@class nitpick.watch.Mark one issue on a PR, as the outbox shows it
---@field id string
---@field status nitpick.watch.Status
---@field issue nitpick.resolver.Issue? as last detected; none once a fixed issue has gone

---@class nitpick.watch.Watcher
---@field observe fun(repo: { owner: string, name: string }, prs: { pr: nitpick.resolver.PR, issues: nitpick.resolver.Issue[] }[])
---@field marks fun(pr: nitpick.resolver.PR): nitpick.watch.Mark[]
---@field set_resolver fun(resolver: nitpick.resolver.Resolver) for the issues not yet handed over
---@field set_hold fun(hold: nitpick.resolver.Hold?)
---@field held fun(pr: nitpick.resolver.PR): boolean whether the PR's issues were held back when it last could have started one

--- True while none of the PR's issues should be handed to the resolver.
---@alias nitpick.resolver.Hold fun(pr: nitpick.resolver.PR): boolean

local key_of, repo_prefix, settle_on_github, came_back, judged_for -- defined below their callers

--- `on_change(dir)` is called whenever a resolution lands.
---@param deps { resolver: nitpick.resolver.Resolver, hold: nitpick.resolver.Hold?, store: nitpick.watch.Store, github: nitpick.watch.GitHub, on_change: fun(dir: string) }
---@return nitpick.watch.Watcher
function M.new(deps)
  local resolver, hold = deps.resolver, deps.hold
  local held = {} ---@type table<string, true>
  local said_hold_broke = false
  ---@param pr nitpick.resolver.PR
  local function is_held(pr)
    if not hold then
      return false
    end
    local ok, res = pcall(hold, pr)
    if not ok then
      -- Held, as a broken hook can't say the PR is free; once, as it runs on every fetch.
      if not said_hold_broke then
        said_hold_broke = true
        vim.notify("nitpick: setup's hold raised, so PRs are held: " .. tostring(res), vim.log.levels.ERROR)
      end
      return true
    end
    return res == true
  end
  local all = deps.store.load()
  -- A run nvim exited during will never call back.
  for _, rec in pairs(all) do
    for id, st in pairs(rec.issues) do
      if st.state == "resolving" then
        rec.issues[id] = { state = "failed", head_oid = st.head_oid, error = "nvim exited while the resolver was running" }
      end
    end
  end
  deps.store.save(all)

  local latest_observed = {} ---@type table<string, { pr: nitpick.resolver.PR, issues: nitpick.resolver.Issue[] }> latest observation
  local running = {} ---@type table<string, true>
  -- A PR whose fix was pushed, until a fetch shows a head other than the one it was fixed from.
  local pushed_from = {} ---@type table<string, string>

  local start_next

  ---@param key string
  ---@param issue nitpick.resolver.Issue
  ---@param resolution nitpick.resolver.Resolution
  local function finish(key, issue, resolution)
    coroutine.wrap(function()
      -- A push moved the head even when posting on its thread failed afterwards.
      if type(resolution) == "table" and resolution.kind == "fixed" and type(resolution.sha) == "string"
        and resolution.sha ~= issue.pr.head_oid
      then
        pushed_from[key] = issue.pr.head_oid
      end
      local ok, err = pcall(function()
        local st = settle_on_github(issue, resolution, deps.github)
        local rec = all[key]
        if rec and rec.issues[issue.id] then
          rec.issues[issue.id] = st
          -- Nothing was changed, so there was nothing that could fail to hold.
          if st.state == "no_action" then
            rec.attempted[issue.id] = nil
          end
          deps.store.save(all)
        end
      end)
      -- Whatever broke, the PR's next issue mustn't wait on this one forever.
      running[key] = nil
      if not ok then
        local rec = all[key]
        if rec and rec.issues[issue.id] then
          rec.issues[issue.id] = { state = "failed", head_oid = issue.pr.head_oid, error = tostring(err) }
        end
        vim.notify("nitpick: " .. tostring(err), vim.log.levels.ERROR)
      end
      deps.on_change(issue.pr.dir)
      start_next(key)
    end)()
  end

  ---@param key string
  ---@param issue nitpick.resolver.Issue
  local function start(key, issue)
    local rec = all[key]
    running[key] = true
    rec.attempted[issue.id] = true
    rec.issues[issue.id] = { state = "resolving", head_oid = issue.pr.head_oid }
    deps.store.save(all)
    -- A resolver that answers twice, or answers then raises, settles once.
    local called = false
    local ok, err = pcall(resolver, issue, function(resolution)
      if not called then
        called = true
        finish(key, issue, resolution)
      end
    end)
    if not ok and not called then
      called = true
      finish(key, issue, { kind = "failed", error = "the resolver raised: " .. tostring(err) })
    end
  end

  --- A pushed fix holds the queue until it's fetched: until then the issues are the old head's.
  ---@param key string
  function start_next(key)
    if not latest_observed[key] or not all[key] then
      return
    end
    held[key] = is_held(latest_observed[key].pr) or nil
    if held[key] or running[key] or pushed_from[key] then
      return
    end
    for _, issue in ipairs(latest_observed[key].issues) do
      local st = all[key].issues[issue.id]
      if st and st.state == "detected" then
        start(key, issue)
        return
      end
    end
  end

  local watcher = {}

  function watcher.observe(repo, prs)
    local observed = {} ---@type table<string, true>
    for _, it in ipairs(prs) do
      local key, head = key_of(it.pr), it.pr.head_oid
      observed[key] = true
      latest_observed[key] = it
      if pushed_from[key] and pushed_from[key] ~= head then
        pushed_from[key] = nil
      end
      local rec = all[key] or { attempted = {}, issues = {} }
      local present = {}
      for _, issue in ipairs(it.issues) do
        present[issue.id] = true
        local st = rec.issues[issue.id]
        if not st then
          -- One automatic attempt per issue, so a resolver whose fix doesn't hold can't loop pushing.
          st = rec.attempted[issue.id]
              and {
                state = "reported",
                head_oid = head,
                report = "This came back after its one automatic attempt on this PR, so it wasn't handed to the resolver again.",
              }
            or { state = "detected", head_oid = head }
        elseif st.state == "detected" then
          st.head_oid = head
        elseif st.state == "no_action" and not judged_for(issue, st, head) then
          st = { state = "detected", head_oid = head }
        elseif st.state == "fixed" and came_back(st, head) then
          st = {
            state = "reported",
            head_oid = head,
            report = head == st.sha
                and ("This is still there on the fix, %s, so it wasn't handed to the resolver again."):format(st.sha)
              or ("This came back on %s after it was fixed automatically in %s, so it wasn't handed to the resolver again."):format(
                head,
                st.sha
              ),
          }
        end
        rec.issues[issue.id] = st
      end
      -- What went away needs nobody, but a running fix will still call back and a made fix stays shown.
      for id, st in pairs(rec.issues) do
        if not present[id] and st.state ~= "resolving" and st.state ~= "fixed" then
          rec.issues[id] = nil
        end
      end
      all[key] = rec
    end
    local prefix = repo_prefix(repo)
    for key in pairs(all) do
      if vim.startswith(key, prefix) and not observed[key] then
        all[key], latest_observed[key], pushed_from[key] = nil, nil, nil
      end
    end
    deps.store.save(all)
    for _, it in ipairs(prs) do
      start_next(key_of(it.pr))
    end
  end

  function watcher.set_resolver(r)
    resolver = r
  end

  function watcher.set_hold(h)
    hold = h
  end

  function watcher.held(pr)
    return held[key_of(pr)] == true
  end

  function watcher.marks(pr)
    local key = key_of(pr)
    local rec = all[key]
    if not rec then
      return {}
    end
    local out, listed = {}, {}
    for _, issue in ipairs(latest_observed[key] and latest_observed[key].issues or {}) do
      if rec.issues[issue.id] then
        listed[issue.id] = true
        out[#out + 1] = { id = issue.id, status = rec.issues[issue.id], issue = issue }
      end
    end
    local gone = vim.tbl_filter(function(id)
      return not listed[id]
    end, vim.tbl_keys(rec.issues))
    table.sort(gone)
    for _, id in ipairs(gone) do
      out[#out + 1] = { id = id, status = rec.issues[id] }
    end
    return out
  end

  return watcher
end

--- Not on the head it was fixed from: until GitHub has the push, a fetch still shows that head.
---@param fixed { head_oid: string, sha: string }
---@param head string
---@return boolean
function came_back(fixed, head)
  return head ~= fixed.head_oid or head == fixed.sha
end

--- Whether a no-action judgment still stands. A comment's id changes when it's edited, and a new head doesn't change what
--- it says; anything else was judged on the code at a head.
---@param issue nitpick.resolver.Issue
---@param judged { head_oid: string }
---@param head string
---@return boolean
function judged_for(issue, judged, head)
  return issue.kind == "comment" or judged.head_oid == head
end

--- The line a top-level answer to comment issue `issue_id` ends with: top-level comments have no threads, so this is
--- what ties the answer to what it answers. Naming the issue, it names the comment's edit, so a later edit isn't answered.
---@param issue_id string
---@return string
function M.answering(issue_id)
  return ("<!-- nitpick:answers %s -->"):format(issue_id)
end

--- The comment issues a body answers, by the markers answering() puts in it.
---@param body string
---@return string[] issue ids
function M.answers_in(body)
  local out = {}
  for id in body:gmatch("<!%-%- nitpick:answers (%S+) %-%->") do
    out[#out + 1] = id
  end
  return out
end

--- A fixed thread is only fixed once its reply is posted and it's resolved, a fixed comment once its answer is posted.
---@param issue nitpick.resolver.Issue
---@param resolution nitpick.resolver.Resolution
---@param github nitpick.watch.GitHub
---@return nitpick.watch.Status
function settle_on_github(issue, resolution, github)
  local head = issue.pr.head_oid
  local function failed(err)
    return { state = "failed", head_oid = head, error = err }
  end
  if type(resolution) ~= "table" then
    return failed("the resolver answered with " .. vim.inspect(resolution))
  end
  if resolution.kind == "reported" and type(resolution.report) == "string" then
    return { state = "reported", head_oid = head, report = resolution.report }
  end
  if resolution.kind == "failed" then
    return failed(tostring(resolution.error))
  end
  -- Not on GitHub, not even for a thread: a machine shouldn't dismiss a reviewer in public.
  if resolution.kind == "no_action" and type(resolution.reason) == "string" then
    return { state = "no_action", head_oid = head, reason = resolution.reason }
  end
  if resolution.kind ~= "fixed" or type(resolution.sha) ~= "string" then
    return failed("the resolver answered with " .. vim.inspect(resolution))
  end
  if resolution.sha == head then
    return failed("the resolver called it fixed, but nothing was pushed")
  end
  if (issue.kind == "thread" or issue.kind == "comment") and (type(resolution.reply) ~= "string" or resolution.reply == "") then
    return failed(("the resolver fixed a %s without a reply to post on it"):format(issue.kind))
  end
  if issue.kind == "comment" then
    local ok, err = github.post_on_pr(issue.pr_node_id, resolution.reply .. "\n\n" .. M.answering(issue.id))
    if not ok then
      return failed("pushed " .. resolution.sha .. ", but answering the comment failed: " .. tostring(err))
    end
  elseif issue.kind == "thread" then
    local ok, err = github.reply(issue.thread_id, resolution.reply)
    if not ok then
      return failed("pushed " .. resolution.sha .. ", but replying on the thread failed: " .. tostring(err))
    end
    ok, err = github.resolve_thread(issue.thread_id)
    if not ok then
      return failed("pushed " .. resolution.sha .. " and replied, but resolving the thread failed: " .. tostring(err))
    end
  end
  return { state = "fixed", head_oid = head, sha = resolution.sha }
end

---@param pr nitpick.resolver.PR
---@return string
function key_of(pr)
  return repo_prefix({ owner = pr.owner, name = pr.repo }) .. pr.number
end

---@param repo { owner: string, name: string }
---@return string
function repo_prefix(repo)
  return ("%s/%s#"):format(repo.owner:lower(), repo.name:lower())
end

return M
