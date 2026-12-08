-- Push and watch's state per issue in nitpick/watch.lua: what reaches the
-- resolver and when, what its answers make of an issue, the loop guard, and
-- what survives a restart. The resolver and GitHub are stand-ins that record
-- their calls; the resolver answers only when a test calls `done`.

local assert = require("luassert")
local watch = require("nitpick.watch")
local watch_store = require("nitpick.watch_store")

local REPO = { owner = "O", name = "r" }

---@return nitpick.resolver.PR
local function pr(number, head)
  return {
    owner = "O",
    repo = "r",
    number = number,
    head_ref = "feat-" .. number,
    head_oid = head or "H1",
    base_ref = "main",
    stacked = false,
    dir = "/repo",
  }
end

local function check(p, name)
  return { kind = "check", pr = p, id = "check:" .. name, name = name }
end

--- A thread issue whose GitHub node id is `id`, its issue id not naming it, so nothing can lean on that.
local function thread(p, id)
  return { kind = "thread", pr = p, id = "thread:" .. id, thread_id = id .. "-node", comments = { { author = "pat", body = "typo" } } }
end

--- A top-level comment issue, `updated_at` its last edit.
local function comment(p, id, updated_at)
  return {
    kind = "comment",
    pr = p,
    id = ("comment:%d:%s"):format(id, updated_at),
    pr_node_id = "PR_" .. p.number,
    comments = { { author = "claude", body = "- [ ] stale doc" } },
  }
end

--- An in-memory store; kept() is its last save.
local function memory_store(initial)
  local kept = vim.deepcopy(initial or {})
  return {
    load = function()
      return vim.deepcopy(kept)
    end,
    save = function(all)
      kept = vim.deepcopy(all)
    end,
    kept = function()
      return kept
    end,
  }
end

--- A watcher over stand-ins: `calls` the resolver got, `github` the calls on GitHub, `changed` the on_change dirs.
local function harness(opts)
  opts = opts or {}
  local h = { calls = {}, github = {}, changed = {} }
  h.store = opts.store or memory_store()
  h.watcher = watch.new({
    hold = opts.hold,
    resolver = opts.resolver or function(issue, done)
      h.calls[#h.calls + 1] = { issue = issue, done = done }
    end,
    store = h.store,
    github = {
      reply = function(id, body)
        if opts.github_raises then
          error(opts.github_raises, 0)
        end
        h.github[#h.github + 1] = { "reply", id, body }
        return opts.reply_err == nil, opts.reply_err
      end,
      resolve_thread = function(id)
        h.github[#h.github + 1] = { "resolve", id }
        return opts.resolve_err == nil, opts.resolve_err
      end,
      post_on_pr = function(pr_node_id, body)
        h.github[#h.github + 1] = { "comment", pr_node_id, body }
        return opts.comment_err == nil, opts.comment_err
      end,
    },
    on_change = function(dir)
      h.changed[#h.changed + 1] = dir
    end,
  })
  function h.observe(...)
    h.watcher.observe(REPO, { ... })
  end
  function h.handed()
    return vim.tbl_map(function(c)
      return c.issue.id
    end, h.calls)
  end
  --- Each issue's state on `p`, as "id=state".
  function h.states(p)
    return vim.tbl_map(function(m)
      return m.id .. "=" .. m.status.state
    end, h.watcher.marks(p))
  end
  return h
end

describe("watch", function()
  it("hands a new issue to the resolver, and marks it resolving until it answers", function()
    local h = harness()
    local p = pr(7)
    h.observe({ pr = p, issues = { check(p, "lint") } })
    assert.same({ "check:lint" }, h.handed())
    assert.same(p, h.calls[1].issue.pr)
    assert.same({ "check:lint=resolving" }, h.states(p))
    h.calls[1].done({ kind = "fixed", sha = "F1" })
    assert.same({ "check:lint=fixed" }, h.states(p))
    assert.same({ "F1" }, { h.watcher.marks(p)[1].status.sha })
    assert.same({ "/repo" }, h.changed)
  end)

  it("keeps a report or the resolver's error", function()
    local h = harness()
    local p = pr(7)
    h.observe({ pr = p, issues = { check(p, "lint") } })
    h.calls[1].done({ kind = "reported", report = "needs a design call" })
    local p8 = pr(8)
    h.observe({ pr = p, issues = { check(p, "lint") } }, { pr = p8, issues = { check(p8, "test") } })
    h.calls[2].done({ kind = "failed", error = "agent crashed" })
    assert.same({ state = "reported", head_oid = "H1", report = "needs a design call" }, h.watcher.marks(p)[1].status)
    assert.same({ state = "failed", head_oid = "H1", error = "agent crashed" }, h.watcher.marks(p8)[1].status)
  end)

  it("fails an issue whose resolver raises, or answers with nothing it knows", function()
    local h = harness({
      resolver = function(issue, done)
        if issue.id == "check:lint" then
          error("boom")
        end
        done({ kind = "fixed" }) -- no sha
      end,
    })
    local p, p8 = pr(7), pr(8)
    h.observe({ pr = p, issues = { check(p, "lint") } }, { pr = p8, issues = { check(p8, "test") } })
    assert.equals("failed", h.watcher.marks(p)[1].status.state)
    assert.truthy(h.watcher.marks(p)[1].status.error:find("boom", 1, true))
    assert.equals("failed", h.watcher.marks(p8)[1].status.state)
  end)

  it("moves on to the PR's next issue when settling one breaks", function()
    local h = harness({ github_raises = "gh vanished" })
    local p = pr(7)
    h.observe({ pr = p, issues = { thread(p, "PRRT_1"), check(p, "lint") } })
    h.calls[1].done({ kind = "fixed", sha = "F1", reply = "Fixed." })
    assert.same({ state = "failed", head_oid = "H1", error = "gh vanished" }, h.watcher.marks(p)[1].status)
    local moved = pr(7, "F1")
    h.observe({ pr = moved, issues = { check(moved, "lint") } })
    assert.same({ "thread:PRRT_1", "check:lint" }, h.handed())
  end)

  it("takes only the first answer", function()
    local h = harness()
    local p = pr(7)
    h.observe({ pr = p, issues = { check(p, "lint") } })
    h.calls[1].done({ kind = "reported", report = "first" })
    h.calls[1].done({ kind = "fixed", sha = "F1" })
    assert.equals("first", h.watcher.marks(p)[1].status.report)
    assert.equals(1, #h.changed)
  end)

  it("runs one issue per PR at a time, queueing the rest in the order found", function()
    local h = harness()
    local p, p8 = pr(7), pr(8)
    local issues = { check(p, "lint"), check(p, "test"), thread(p, "T1") }
    h.observe({ pr = p, issues = issues }, { pr = p8, issues = { check(p8, "lint") } })
    assert.same({ "check:lint", "check:lint" }, h.handed(), "one each for two PRs")
    assert.same({ "check:lint=resolving", "check:test=detected", "thread:T1=detected" }, h.states(p))
    h.observe({ pr = p, issues = issues }, { pr = p8, issues = { check(p8, "lint") } })
    assert.equals(2, #h.calls, "a fetch while one runs starts no other")
    h.calls[1].done({ kind = "reported", report = "r" })
    assert.same({ "check:lint", "check:lint", "check:test" }, h.handed())
    h.calls[3].done({ kind = "failed", error = "e" })
    assert.same({ "check:lint", "check:lint", "check:test", "thread:T1" }, h.handed())
  end)

  it("holds the queue after a fix until a fetch shows the PR moved off the head it was fixed from", function()
    local h = harness()
    local p = pr(7, "H1")
    h.observe({ pr = p, issues = { check(p, "lint"), check(p, "test") } })
    h.calls[1].done({ kind = "fixed", sha = "F1" })
    assert.equals(1, #h.calls, "test was seen on the head the fix replaced")
    h.observe({ pr = p, issues = { check(p, "lint"), check(p, "test") } })
    assert.equals(1, #h.calls, "GitHub doesn't have the fix yet")
    local moved = pr(7, "F1")
    h.observe({ pr = moved, issues = { check(moved, "test") } })
    assert.same({ "check:lint", "check:test" }, h.handed())
    assert.equals("F1", h.calls[2].issue.pr.head_oid)
  end)

  for _, kind in ipairs({ "check", "conflict", "restack" }) do
    it("fails a " .. kind .. " fix that pushed nothing, and moves straight on", function()
      local h = harness()
      local p = pr(7, "H1")
      local issue = ({
        check = check(p, "lint"),
        conflict = { kind = "conflict", pr = p, id = "conflict:B1" },
        restack = { kind = "restack", pr = p, id = "restack:B1", base_oid = "B1" },
      })[kind]
      h.observe({ pr = p, issues = { issue, check(p, "test") } })
      h.calls[1].done({ kind = "fixed", sha = "H1" })
      assert.same(
        { state = "failed", head_oid = "H1", error = "the resolver called it fixed, but nothing was pushed" },
        h.watcher.marks(p)[1].status
      )
      assert.same({ issue.id, "check:test" }, h.handed())
    end)
  end

  it("drops a queued issue that went away before its turn", function()
    local h = harness()
    local p = pr(7)
    h.observe({ pr = p, issues = { check(p, "lint"), check(p, "test") } })
    h.observe({ pr = p, issues = { check(p, "lint") } })
    h.calls[1].done({ kind = "reported", report = "r" })
    assert.same({ "check:lint" }, h.handed())
    assert.same({ "check:lint=reported" }, h.states(p))
  end)

  describe("loop guard", function()
    it("reports an issue still there on its fix, without the resolver", function()
      local h = harness()
      local p = pr(7, "H1")
      h.observe({ pr = p, issues = { check(p, "lint") } })
      h.calls[1].done({ kind = "fixed", sha = "F1" })
      local fixed = pr(7, "F1")
      h.observe({ pr = fixed, issues = {} })
      assert.same({ "check:lint=fixed" }, h.states(fixed), "a fix stays shown once its issue has gone")
      h.observe({ pr = fixed, issues = { check(fixed, "lint") } })
      assert.equals(1, #h.calls)
      local st = h.watcher.marks(fixed)[1].status
      assert.equals("reported", st.state)
      assert.equals("This is still there on the fix, F1, so it wasn't handed to the resolver again.", st.report)
    end)

    it("says an issue came back when it shows on a head after the fix", function()
      local h = harness()
      local p = pr(7, "H1")
      h.observe({ pr = p, issues = { check(p, "lint") } })
      h.calls[1].done({ kind = "fixed", sha = "F1" })
      local later = pr(7, "G2")
      h.observe({ pr = later, issues = { check(later, "lint") } })
      assert.equals(
        "This came back on G2 after it was fixed automatically in F1, so it wasn't handed to the resolver again.",
        h.watcher.marks(later)[1].status.report
      )
    end)

    local function one_of_each_kind(p)
      return {
        check = check(p, "lint"),
        thread = thread(p, "PRRT_1"),
        conflict = { kind = "conflict", pr = p, id = "conflict:B2" },
        restack = { kind = "restack", pr = p, id = "restack:B2", base_oid = "B2" },
      }
    end
    for _, kind in ipairs({ "check", "thread", "conflict", "restack" }) do
      it("guards a " .. kind .. " like any other issue", function()
        local h = harness()
        local p = pr(7, "H1")
        h.observe({ pr = p, issues = { one_of_each_kind(p)[kind] } })
        h.calls[1].done({ kind = "fixed", sha = "F1", reply = "Done." })
        assert.equals("fixed", h.watcher.marks(p)[1].status.state)
        local fixed = pr(7, "F1")
        h.observe({ pr = fixed, issues = { one_of_each_kind(fixed)[kind] } })
        assert.equals(1, #h.calls)
        assert.equals("reported", h.watcher.marks(fixed)[1].status.state)
      end)
    end

    it("leaves a fix alone while a fetch still shows the issue on the head it was fixed from", function()
      local h = harness()
      local p = pr(7, "H1")
      h.observe({ pr = p, issues = { check(p, "lint") } })
      h.calls[1].done({ kind = "fixed", sha = "F1" })
      h.observe({ pr = p, issues = { check(p, "lint") } })
      assert.same({ "check:lint=fixed" }, h.states(p))
    end)

    it("gives an issue one attempt per PR, however it ended", function()
      local h = harness()
      local p = pr(7, "H1")
      h.observe({ pr = p, issues = { check(p, "lint") } })
      h.calls[1].done({ kind = "reported", report = "r" })
      local later = pr(7, "H2")
      h.observe({ pr = later, issues = { check(later, "lint") } })
      assert.equals("r", h.watcher.marks(later)[1].status.report, "a new head doesn't re-run a reported issue")
      h.observe({ pr = later, issues = {} })
      assert.same({}, h.states(later), "a report goes with its issue")
      h.observe({ pr = later, issues = { check(later, "lint") } })
      assert.equals(1, #h.calls)
      assert.truthy(h.watcher.marks(later)[1].status.report:find("one automatic attempt", 1, true))
    end)
  end)

  describe("hold", function()
    it("records a held PR's issues without handing them over", function()
      local h = harness({
        hold = function()
          return true
        end,
      })
      local p = pr(7)
      h.observe({ pr = p, issues = { check(p, "lint") } })
      assert.same({}, h.handed())
      assert.same({ "check:lint=detected" }, h.states(p))
      assert.is_true(h.watcher.held(p))
    end)

    it("hands them over at the first fetch after the hold lifts, not counting the wait as an attempt", function()
      local holding = true
      local h = harness({
        hold = function()
          return holding
        end,
      })
      local p = pr(7)
      h.observe({ pr = p, issues = { check(p, "lint") } })
      holding = false
      assert.same({}, h.handed(), "only a fetch starts it")
      h.observe({ pr = p, issues = { check(p, "lint") } })
      assert.same({ "check:lint" }, h.handed())
      assert.is_false(h.watcher.held(p))
      assert.same({ "check:lint=resolving" }, h.states(p))
    end)

    it("lets a running issue finish, holding the next", function()
      local holding = false
      local h = harness({
        hold = function()
          return holding
        end,
      })
      local p = pr(7)
      h.observe({ pr = p, issues = { check(p, "lint"), check(p, "test") } })
      holding = true
      h.observe({ pr = p, issues = { check(p, "lint"), check(p, "test") } })
      h.calls[1].done({ kind = "reported", report = "r" })
      assert.same({ "check:lint=reported", "check:test=detected" }, h.states(p))
      assert.same({ "check:lint" }, h.handed())
    end)

    it("holds when the hook raises, saying so once", function()
      local said = {}
      local notify = vim.notify
      vim.notify = function(msg)
        said[#said + 1] = msg
      end
      local h = harness({
        hold = function()
          error("no tabs here", 0)
        end,
      })
      local p = pr(7)
      h.observe({ pr = p, issues = { check(p, "lint") } })
      h.observe({ pr = p, issues = { check(p, "lint") } })
      vim.notify = notify
      assert.same({}, h.handed())
      assert.is_true(h.watcher.held(p))
      assert.same({ "nitpick: setup's hold raised, so PRs are held: no tabs here" }, said)
    end)
  end)

  describe("no action", function()
    local function judged(p, issue)
      local h = harness()
      h.observe({ pr = p, issues = { issue } })
      h.calls[1].done({ kind = "no_action", reason = "the review bot is broken" })
      return h
    end

    it("holds while the issue is still there on the head it was judged on", function()
      local p = pr(7, "H1")
      local h = judged(p, check(p, "review-bot"))
      h.observe({ pr = p, issues = { check(p, "review-bot") } })
      assert.equals(1, #h.calls)
      assert.same({ state = "no_action", head_oid = "H1", reason = "the review bot is broken" }, h.watcher.marks(p)[1].status)
    end)

    it("is judged again on a new head, not taken for an attempt by the loop guard", function()
      local p = pr(7, "H1")
      local h = judged(p, check(p, "review-bot"))
      local later = pr(7, "H2")
      h.observe({ pr = later, issues = { check(later, "review-bot") } })
      assert.same({ "check:review-bot", "check:review-bot" }, h.handed())
      assert.same({ "check:review-bot=resolving" }, h.states(later))
    end)

    it("isn't an attempt either when the issue goes and comes back", function()
      local p = pr(7, "H1")
      local h = judged(p, check(p, "review-bot"))
      h.observe({ pr = p, issues = {} })
      h.observe({ pr = p, issues = { check(p, "review-bot") } })
      assert.equals(2, #h.calls)
    end)

    it("holds for a comment on a new head too, until the comment is edited", function()
      local p = pr(7, "H1")
      local h = judged(p, comment(p, 42, "T1"))
      local later = pr(7, "H2")
      h.observe({ pr = later, issues = { comment(later, 42, "T1") } })
      assert.equals(1, #h.calls)
      h.observe({ pr = later, issues = { comment(later, 42, "T2") } })
      assert.same({ "comment:42:T1", "comment:42:T2" }, h.handed())
    end)

    it("leaves a thread alone on GitHub, neither replied to nor resolved", function()
      local p = pr(7, "H1")
      local h = judged(p, thread(p, "PRRT_1"))
      assert.same({}, h.github)
      assert.equals("no_action", h.watcher.marks(p)[1].status.state)
    end)
  end)

  describe("a fixed thread", function()
    local function fix_thread(opts, resolution)
      local h = harness(opts)
      local p = pr(7)
      h.observe({ pr = p, issues = { thread(p, "PRRT_1") } })
      h.calls[1].done(resolution)
      return h, h.watcher.marks(p)[1].status
    end

    it("gets the resolver's reply posted on it, then is resolved", function()
      local h, st = fix_thread({}, { kind = "fixed", sha = "F1", reply = "Fixed the typo." })
      assert.same({ { "reply", "PRRT_1-node", "Fixed the typo." }, { "resolve", "PRRT_1-node" } }, h.github)
      assert.same({ state = "fixed", head_oid = "H1", sha = "F1" }, st)
    end)

    it("fails when the reply can't be posted, leaving the thread open", function()
      local h, st = fix_thread({ reply_err = "403" }, { kind = "fixed", sha = "F1", reply = "Fixed." })
      assert.same({ { "reply", "PRRT_1-node", "Fixed." } }, h.github)
      assert.equals("failed", st.state)
      assert.equals("pushed F1, but replying on the thread failed: 403", st.error)
    end)

    it("holds the PR's queue after a pushed fix whose reply failed, like any other push", function()
      local h = harness({ reply_err = "403" })
      local p = pr(7, "H1")
      h.observe({ pr = p, issues = { thread(p, "PRRT_1"), check(p, "lint") } })
      h.calls[1].done({ kind = "fixed", sha = "F1", reply = "Fixed." })
      assert.equals(1, #h.calls)
      local moved = pr(7, "F1")
      h.observe({ pr = moved, issues = { check(moved, "lint") } })
      assert.same({ "thread:PRRT_1", "check:lint" }, h.handed())
    end)

    it("fails when the thread can't be resolved", function()
      local _, st = fix_thread({ resolve_err = "nope" }, { kind = "fixed", sha = "F1", reply = "Fixed." })
      assert.equals("pushed F1 and replied, but resolving the thread failed: nope", st.error)
    end)

    it("fails when nothing was pushed, posting nothing", function()
      local h, st = fix_thread({}, { kind = "fixed", sha = "H1", reply = "Fixed." })
      assert.same({}, h.github)
      assert.equals("the resolver called it fixed, but nothing was pushed", st.error)
    end)

    it("fails without a reply, posting nothing", function()
      local h, st = fix_thread({}, { kind = "fixed", sha = "F1" })
      assert.same({}, h.github)
      assert.equals("the resolver fixed a thread without a reply to post on it", st.error)
    end)
  end)

  describe("a fixed comment", function()
    local function fix_comment(opts, resolution)
      local h = harness(opts)
      local p = pr(7)
      h.observe({ pr = p, issues = { comment(p, 42, "T1") } })
      h.calls[1].done(resolution)
      return h, h.watcher.marks(p)[1].status
    end

    it("gets the resolver's reply posted on the PR, marked as answering it", function()
      local h, st = fix_comment({}, { kind = "fixed", sha = "F1", reply = "Fixed the doc." })
      assert.same({ { "comment", "PR_7", "Fixed the doc.\n\n<!-- nitpick:answers comment:42:T1 -->" } }, h.github)
      assert.same({ "comment:42:T1" }, watch.answers_in(h.github[1][3]))
      assert.same({ state = "fixed", head_oid = "H1", sha = "F1" }, st)
    end)

    it("fails when the answer can't be posted", function()
      local _, st = fix_comment({ comment_err = "403" }, { kind = "fixed", sha = "F1", reply = "Fixed." })
      assert.equals("pushed F1, but answering the comment failed: 403", st.error)
    end)

    it("fails without a reply, posting nothing", function()
      local h, st = fix_comment({}, { kind = "fixed", sha = "F1" })
      assert.same({}, h.github)
      assert.equals("the resolver fixed a comment without a reply to post on it", st.error)
    end)
  end)

  it("forgets a PR that left the outbox, and no other repo's", function()
    local store = memory_store({ ["o/other#1"] = { attempted = {}, issues = {} } })
    local h = harness({ store = store })
    local p = pr(7)
    h.observe({ pr = p, issues = { check(p, "lint") } })
    h.calls[1].done({ kind = "reported", report = "r" })
    h.watcher.observe(REPO, {})
    assert.same({}, h.states(p))
    assert.same({ "o/other#1" }, vim.tbl_keys(store.kept()))
  end)

  describe("across a restart", function()
    local path

    before_each(function()
      path = vim.fn.tempname() .. "/watch.json"
    end)

    after_each(function()
      vim.fn.delete(vim.fs.dirname(path), "rf")
    end)

    it("neither re-runs nor forgets what was resolved, and runs what never ran", function()
      local before = harness({ store = watch_store.new(path) })
      local p, p8 = pr(7), pr(8)
      before.observe(
        { pr = p, issues = { check(p, "lint"), check(p, "test") } },
        { pr = p8, issues = { check(p8, "lint") } }
      )
      before.calls[1].done({ kind = "reported", report = "r" }) -- PR 7's lint; PR 7's test starts
      before.calls[2].done({ kind = "fixed", sha = "F1" }) -- 8's lint
      -- nvim exits with PR 7's test running.

      local after = harness({ store = watch_store.new(path) })
      assert.same({ "check:lint=fixed" }, after.states(p8))
      after.observe(
        { pr = p, issues = { check(p, "lint"), check(p, "test"), check(p, "new") } },
        { pr = pr(8, "F1"), issues = {} }
      )
      assert.same({ "check:new" }, after.handed())
      assert.same({ "check:lint=reported", "check:test=failed", "check:new=resolving" }, after.states(p))
      assert.equals("nvim exited while the resolver was running", after.watcher.marks(p)[2].status.error)
      assert.same({ "check:lint=fixed" }, after.states(pr(8, "F1")))
    end)

    it("reads an unreadable file as nothing kept, and drops a malformed record", function()
      vim.fn.mkdir(vim.fs.dirname(path), "p")
      vim.fn.writefile({ '{ "o/r#7": { "issues": 3 }, "o/r#8": "x"' }, path)
      assert.same({}, watch_store.new(path).load())
      vim.fn.writefile({ '{ "o/r#7": { "issues": 3 }, "o/r#8": { "attempted": {}, "issues": {} } }' }, path)
      assert.same({ "o/r#8" }, vim.tbl_keys(watch_store.new(path).load()))
    end)
  end)
end)
