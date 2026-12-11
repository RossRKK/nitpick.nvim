-- The inbox's "does this PR actually need me" decisions in nitpick/queue.lua:
-- CODEOWNERS matching and PR classification. The GitHub side is left to the
-- real thing; these are the parts that go wrong silently -- a PR wrongly
-- hidden is never noticed.

local assert = require("luassert")
local rq = require("nitpick.queue")

describe("queue.glob_match", function()
  local m = rq.glob_match

  -- The examples from GitHub's CODEOWNERS documentation.
  it("matches * against every file", function()
    assert.is_true(m("*", "a.txt"))
    assert.is_true(m("*", "deep/down/a.txt"))
  end)

  it("matches an unanchored extension at any depth", function()
    assert.is_true(m("*.js", "app.js"))
    assert.is_true(m("*.js", "src/lib/app.js"))
    assert.is_false(m("*.js", "src/app.jsx"))
  end)

  it("matches an unanchored directory at any depth", function()
    assert.is_true(m("apps/", "apps/x.go"))
    assert.is_true(m("apps/", "nested/apps/x.go"))
    assert.is_false(m("apps/", "apps")) -- trailing slash: directories only
  end)

  it("owns everything under an anchored directory, with or without a slash", function()
    assert.is_true(m("/build/logs/", "build/logs/a/b.log"))
    assert.is_true(m("/build/logs", "build/logs/a/b.log"))
    assert.is_false(m("/build/logs", "other/build/logs/a.log"))
  end)

  it("treats an inner slash as anchoring", function()
    assert.is_true(m("docs/guide", "docs/guide/a.md"))
    assert.is_false(m("docs/guide", "x/docs/guide/a.md"))
  end)

  it("limits a trailing /* to direct children", function()
    assert.is_true(m("docs/*", "docs/getting-started.md"))
    assert.is_false(m("docs/*", "docs/build-app/troubleshooting.md"))
  end)

  it("lets ** span zero or more directories", function()
    assert.is_true(m("/proj/**/Cargo.toml", "proj/Cargo.toml"))
    assert.is_true(m("/proj/**/Cargo.toml", "proj/a/b/Cargo.toml"))
    assert.is_false(m("/proj/**/Cargo.toml", "proj/a/Cargo.lock"))
    assert.is_true(m("/proj/**", "proj/a/b"))
  end)

  it("does not let a segment match a prefix of a name", function()
    assert.is_false(m("/src/app", "src/application/x.lua"))
  end)

  it("treats pattern magic characters literally", function()
    assert.is_true(m("/a-b.c", "a-b.c"))
    assert.is_false(m("/a-b.c", "a-bxc"))
  end)
end)

describe("queue.parse_codeowners / owners", function()
  local rules = rq.parse_codeowners(table.concat({
    "# a comment",
    "",
    "*                 @acme/everyone",
    "/svc/            @acme/Platform @Alice  # inline comment",
    "/svc/vendored/",
    "/svc/api.proto   @acme/platform @acme/api someone@example.com",
    "/with\\ space     @bob",
  }, "\n"))

  it("skips comments and blank lines, lowercases owners, drops emails", function()
    assert.equals(5, #rules)
    assert.same({ "acme/platform", "alice" }, rules[2].owners)
    assert.same({ "acme/platform", "acme/api" }, rules[4].owners)
  end)

  it("lets the last matching rule win", function()
    assert.same({ "acme/everyone" }, rq.owners(rules, "README.md"))
    assert.same({ "acme/platform", "alice" }, rq.owners(rules, "svc/main.go"))
    assert.same({ "acme/platform", "acme/api" }, rq.owners(rules, "svc/api.proto"))
  end)

  it("lets an ownerless rule un-own a path", function()
    assert.same({}, rq.owners(rules, "svc/vendored/lib.go"))
  end)

  it("unescapes spaces in paths", function()
    assert.same({ "bob" }, rq.owners(rules, "with space/x"))
  end)
end)

describe("queue.classify_inbox", function()
  local rules = rq.parse_codeowners(table.concat({
    "*        @acme/everyone",
    "/svc/    @acme/platform",
    "/web/    @acme/frontend",
    "/shared/ @acme/platform @acme/frontend",
  }, "\n"))

  ---@return nitpick.queue.Ctx
  local function ctx(over)
    return vim.tbl_extend("force", {
      me = "Me",
      my_teams = { ["acme/platform"] = true, ["acme/everyone"] = true },
      exclude = { ["acme/everyone"] = true },
      rules = rules,
      teams_of = {
        me = { ["acme/platform"] = true, ["acme/everyone"] = true },
        pat = { ["acme/platform"] = true, ["acme/everyone"] = true },
        fran = { ["acme/frontend"] = true, ["acme/everyone"] = true },
        eve = { ["acme/everyone"] = true },
      },
    }, over or {})
  end

  ---@return nitpick.queue.PR
  local function pr(over)
    return vim.tbl_extend("force", {
      number = 1,
      title = "t",
      url = "u",
      author = "someone",
      draft = false,
      head = "feat",
      base = "main",
      head_oid = "HEAD2",
      cross_repo = false,
      user_requests = { "me" },
      team_requests = { "acme/platform" },
      reviews = {},
      activity = {},
      requests = {},
      mark = {},
      files = { "svc/main.go" },
    }, over or {})
  end

  local function tier(p, c)
    local v = rq.classify_inbox(pr(p), ctx(c))
    return v and v.tier
  end

  it("needs me when named and nobody on my team has approved", function()
    local v = rq.classify_inbox(pr(), ctx())
    assert.equals(2, v.tier)
    assert.matches("acme/platform", v.reason)
  end)

  it("compares logins case-insensitively", function()
    assert.equals(2, tier({ user_requests = { "ME" } }))
  end)

  it("skips my own PRs and drafts", function()
    assert.is_nil(tier({ author = "me" }))
    assert.is_nil(tier({ draft = true }))
  end)

  it("drops a PR once a teammate's approval covers every file I own", function()
    assert.is_nil(tier({ reviews = { { author = "pat", state = "APPROVED", commit = "HEAD2" } } }))
  end)

  it("ignores approvals from people who don't own the file", function()
    assert.equals(
      2,
      tier({ reviews = { { author = "fran", state = "APPROVED", commit = "HEAD2" } } })
    )
  end)

  it("counts any owner of a jointly-owned file as covering it", function()
    -- /shared/ is platform OR frontend: frontend's approval is enough.
    assert.is_nil(tier({
      files = { "shared/x" },
      reviews = { { author = "fran", state = "APPROVED", commit = "HEAD2" } },
    }))
  end)

  it("keeps a PR while ANY file I own is uncovered", function()
    assert.equals(
      2,
      tier({
        files = { "shared/x", "svc/y" },
        reviews = { { author = "fran", state = "APPROVED", commit = "HEAD2" } },
      })
    )
  end)

  it("ignores dismissed approvals", function()
    assert.equals(
      2,
      tier({ reviews = { { author = "pat", state = "DISMISSED", commit = "HEAD2" } } })
    )
  end)

  it("puts a team-only request in the team tier, saying nobody named me", function()
    local v = rq.classify_inbox(pr({ user_requests = {} }), ctx())
    assert.same({ 3, "acme/platform owns unapproved files; nobody named you" }, { v.tier, v.reason })
  end)

  it("drops a team-only request via an excluded team", function()
    assert.is_nil(
      tier({ user_requests = {}, files = { "README.md" }, team_requests = { "acme/everyone" } })
    )
  end)

  it("keeps an excluded team's files when I'm named", function()
    local v = rq.classify_inbox(pr({ files = { "README.md" } }), ctx())
    assert.equals(2, v.tier)
    assert.matches("acme/everyone", v.reason)
  end)

  it("names the real team, not the excluded one, when both apply", function()
    local p = pr({ files = { "README.md", "svc/a" } })
    local v = rq.classify_inbox(p, ctx())
    assert.equals("requested by name, and you own unapproved files via acme/platform", v.reason)
  end)

  it("drops a PR I've reviewed at its current head", function()
    assert.is_nil(tier({ reviews = { { author = "me", state = "APPROVED", commit = "HEAD2" } } }))
    assert.is_nil(
      tier({ reviews = { { author = "me", state = "CHANGES_REQUESTED", commit = "HEAD2" } } })
    )
  end)

  it("brings back a change request that new commits overtook", function()
    local v = rq.classify_inbox(
      pr({ reviews = { { author = "me", state = "CHANGES_REQUESTED", commit = "HEAD1" } } }),
      ctx()
    )
    assert.equals(1, v.tier)
  end)

  it("leaves a stale approval alone unless re-requested", function()
    local stale = { { author = "me", state = "APPROVED", commit = "HEAD1" } }
    assert.is_nil(tier({ reviews = stale, user_requests = {} }))
    assert.equals(1, tier({ reviews = stale }))
  end)

  it("treats a dismissed review of mine as no review", function()
    assert.equals(
      2,
      tier({ reviews = { { author = "me", state = "DISMISSED", commit = "HEAD2" } } })
    )
  end)

  --- A PR I commented on at `commit` at time 10, which removed my request, plus `activity`.
  local function commented(commit, activity)
    return pr({
      user_requests = {},
      reviewed_by_me = true,
      activity = vim.list_extend({ { author = "me", at = 10, commit = commit } }, activity or {}),
    })
  end

  it("waits on the author after my comment on the current head", function()
    local v = rq.classify_inbox(commented("HEAD2"), ctx())
    assert.same({ 4, "waiting on @someone" }, { v.tier, v.reason })
  end)

  it("waits on the author while my reply is the latest word", function()
    local v = rq.classify_inbox(
      commented("HEAD2", { { author = "someone", at = 5 }, { author = "me", at = 20 } }),
      ctx()
    )
    assert.equals(4, v.tier)
  end)

  it("comes back to me when the author replies after my comment", function()
    local v = rq.classify_inbox(commented("HEAD2", { { author = "Someone", at = 11 } }), ctx())
    assert.same({ 1, "@someone replied" }, { v.tier, v.reason })
  end)

  it("comes back to me when commits land after my comment", function()
    local v = rq.classify_inbox(commented("HEAD1"), ctx())
    assert.same({ 1, "new commits since you commented" }, { v.tier, v.reason })
  end)

  it("ignores someone other than the author replying after my comment", function()
    assert.equals(4, rq.classify_inbox(commented("HEAD2", { { author = "pat", at = 11 } }), ctx()).tier)
  end)

  it("comes back to me when re-requested after my comment", function()
    local p = commented("HEAD2")
    p.user_requests = { "me" }
    p.requests = { { reviewer = "Me", at = 15 } }
    local v = rq.classify_inbox(p, ctx())
    assert.same({ 1, "re-requested since your last word" }, { v.tier, v.reason })
  end)

  it("waits on the author when I'm marked as having replied without commenting", function()
    local v = rq.classify_inbox(pr({ mark = { replied = { at = 20, commit = "HEAD2" } } }), ctx())
    assert.same({ 4, "waiting on @someone" }, { v.tier, v.reason })
  end)

  it("doesn't take the request a reply mark answered for a re-request", function()
    local p = pr({ mark = { replied = { at = 20, commit = "HEAD2" } }, requests = { { reviewer = "me", at = 5 } } })
    assert.equals(4, rq.classify_inbox(p, ctx()).tier)
    p.requests[2] = { reviewer = "me", at = 25 }
    assert.equals(1, rq.classify_inbox(p, ctx()).tier)
  end)

  it("brings a reply mark back on the author's reply or new commits", function()
    local replied = { replied = { at = 20, commit = "HEAD2" } }
    assert.equals(1, rq.classify_inbox(pr({ mark = replied, activity = { { author = "someone", at = 21 } } }), ctx()).tier)
    assert.equals(1, rq.classify_inbox(pr({ mark = replied, head_oid = "HEAD3" }), ctx()).tier)
  end)

  it("hides a muted PR until I'm requested again", function()
    assert.is_nil(tier({ mark = { muted = 10 }, requests = { { reviewer = "me", at = 5 } } }))
    assert.is_nil(tier({ mark = { muted = 10 }, reviews = { { author = "me", state = "CHANGES_REQUESTED", commit = "HEAD1" } } }))
    assert.equals(2, tier({ mark = { muted = 10 }, requests = { { reviewer = "me", at = 15 } } }))
    -- A team's request is what muting is for.
    assert.is_nil(tier({ mark = { muted = 10 }, user_requests = {}, requests = { { reviewer = "acme/platform", at = 15 } } }))
  end)

  it("judges a top-level comment of mine by the author's replies alone", function()
    local p = commented(nil, { { author = "someone", at = 5 } })
    assert.equals(4, rq.classify_inbox(p, ctx()).tier)
  end)

  it("keeps a by-name request when I own nothing in the PR", function()
    local v = rq.classify_inbox(pr({ files = { "web/x" } }), ctx({ exclude = {} }))
    assert.equals(2, v.tier)
    assert.equals("requested by name", v.reason)
  end)

  it("drops a by-name request whose files are all covered by others", function()
    assert.is_nil(tier({
      files = { "web/x", "svc/y" },
      reviews = {
        { author = "pat", state = "APPROVED", commit = "HEAD1" },
      },
    }))
  end)

  it("does not resurrect a comment on a PR I own nothing in", function()
    assert.is_nil(tier({ user_requests = {}, reviewed_by_me = true, files = { "web/x" } }))
  end)
end)

describe("queue.team_set", function()
  it("includes ancestors, lowercased", function()
    local set = rq.team_set({
      nodes = {
        {
          combinedSlug = "Acme/Child",
          ancestors = { nodes = { { combinedSlug = "Acme/Parent" } } },
        },
      },
    })
    assert.same({ ["acme/child"] = true, ["acme/parent"] = true }, set)
  end)
end)

describe("queue.from_node", function()
  it("splits user and team requests and tolerates missing fields", function()
    local p = rq.from_node({
      number = 7,
      headRefOid = "abc",
      author = nil, -- deleted account
      reviewRequests = {
        nodes = {
          { requestedReviewer = { login = "me" } },
          { requestedReviewer = { combinedSlug = "acme/platform" } },
          { requestedReviewer = {} }, -- a bot/mannequin with neither field
        },
      },
      latestOpinionatedReviews = {
        nodes = { { state = "APPROVED", author = { login = "pat" }, commit = { oid = "abc" } } },
      },
      files = { nodes = { { path = "a", additions = 3, deletions = 1 }, { path = "b" } } },
      reviews = {
        nodes = {
          { author = { login = "me" }, submittedAt = "1970-01-01T00:00:10Z", commit = { oid = "abc" } },
          { author = nil, submittedAt = "1970-01-01T00:00:11Z" }, -- deleted account
        },
      },
      comments = { nodes = { { author = { login = "pat" }, createdAt = "1970-01-01T00:01:00Z" } } },
      requests = {
        nodes = {
          { createdAt = "1970-01-01T00:00:05Z", requestedReviewer = { login = "me" } },
          { createdAt = "1970-01-01T00:00:06Z", requestedReviewer = { combinedSlug = "acme/platform" } },
          { createdAt = "1970-01-01T00:00:07Z" }, -- a reviewer since deleted
        },
      },
    }, true)
    assert.same(
      { { author = "me", at = 10, commit = "abc" }, { author = "pat", at = 60 } },
      p.activity
    )
    assert.same({ { reviewer = "me", at = 5 }, { reviewer = "acme/platform", at = 6 } }, p.requests)
    assert.same({}, p.mark)
    assert.equals("ghost", p.author)
    assert.same({ "me" }, p.user_requests)
    assert.same({ "acme/platform" }, p.team_requests)
    assert.same({ { author = "pat", state = "APPROVED", commit = "abc" } }, p.reviews)
    assert.same({ "a", "b" }, p.files)
    assert.same({
      { path = "a", additions = 3, deletions = 1 },
      { path = "b", additions = 0, deletions = 0 },
    }, p.changes)
    assert.is_true(p.reviewed_by_me)
  end)
end)

describe("queue.depends_on", function()
  local repo = { owner = "Acme", name = "app" }
  for _, case in ipairs({
    { "#123", "Depends-On: #123", { { owner = "Acme", name = "app", number = 123 } } },
    {
      "a PR URL",
      "Depends-On: https://github.com/acme/lib/pull/9",
      { { owner = "acme", name = "lib", number = 9 } },
    },
    { "org/repo#123", "Depends-On: acme/lib#9", { { owner = "acme", name = "lib", number = 9 } } },
    {
      "any case, padding and CRLF",
      "intro\r\n  depends-on:   #4  \r\nDEPENDS-ON: #5\r\n",
      {
        { owner = "Acme", name = "app", number = 4 },
        { owner = "Acme", name = "app", number = 5 },
      },
    },
    { "nothing but the reference on the line", "Depends-On: #4 (the proto)", {} },
    { "the header at the start of the line", "This depends-on: #4", {} },
    { "not a mention in prose", "depends on #4", {} },
    { "no body", nil, {} },
  }) do
    it("reads " .. case[1], function()
      assert.same(case[3], rq.depends_on(case[2], repo))
    end)
  end

  it("is read off a PR node against its own repo", function()
    local p = rq.from_node({ number = 2, body = "Depends-On: #1" }, false, repo)
    assert.same({ { owner = "Acme", name = "app", number = 1 } }, p.depends_on)
  end)
end)

describe("queue.sort", function()
  it("orders by tier, then newest PR first", function()
    local items = rq.sort({
      { pr = { number = 1 }, verdict = { tier = 3 } },
      { pr = { number = 2 }, verdict = { tier = 1 } },
      { pr = { number = 5 }, verdict = { tier = 1 } },
    })
    assert.same(
      { 5, 2, 1 },
      vim.tbl_map(function(i)
        return i.pr.number
      end, items)
    )
  end)
end)

describe("queue.classify_outbox", function()
  local rules = rq.parse_codeowners(table.concat({
    "/svc/    @acme/platform",
    "/web/    @acme/frontend",
  }, "\n"))

  ---@return nitpick.queue.OutboxCtx
  local function ctx(over)
    return vim.tbl_extend("force", {
      me = "Me",
      my_teams = {},
      exclude = {},
      rules = rules,
      teams_of = {
        pat = { ["acme/platform"] = true },
        fran = { ["acme/frontend"] = true },
      },
      default_branch = "main",
      heads = { ["feat-1"] = 41 },
      repo = { owner = "Acme", name = "app" },
      open_refs = {},
    }, over or {})
  end

  ---@return nitpick.queue.PR
  local function pr(over)
    return vim.tbl_extend("force", {
      number = 42,
      title = "t",
      url = "u",
      author = "me",
      draft = false,
      head = "feat-2",
      base = "main",
      head_oid = "HEAD",
      cross_repo = false,
      depends_on = {},
      user_requests = {},
      team_requests = {},
      reviews = {},
      files = { "svc/main.go" },
      changes = {},
      checks = "SUCCESS",
      failing = {},
      pending_checks = 0,
      threads = {},
      auto_merge = false,
    }, over or {})
  end

  local approved = { { author = "pat", state = "APPROVED" } }

  local function verdict(p, c)
    local v = rq.classify_outbox(pr(p), ctx(c))
    return v.tier, v.reason
  end

  it("is ready to merge once a code owner of every file approves", function()
    assert.same({ 2, "approved" }, { verdict({ reviews = approved }) })
  end)

  it("names the owners still missing", function()
    assert.same(
      { 5, "approved, awaiting acme/frontend" },
      { verdict({ reviews = approved, files = { "svc/a.go", "web/b.ts" } }) }
    )
    -- An approval from someone who owns nothing here doesn't count.
    assert.same(
      { 5, "approved, awaiting acme/platform" },
      { verdict({ reviews = { { author = "fran", state = "APPROVED" } } }) }
    )
    assert.same({ 5, "awaiting acme/platform" }, { verdict({}) })
  end)

  it("needs one approval even when nothing is owned", function()
    assert.same({ 5, "awaiting review" }, { verdict({ files = { "README.md" } }) })
    assert.same(
      { 2, "approved" },
      { verdict({ files = { "README.md" }, reviews = { { author = "eve", state = "APPROVED" } } }) }
    )
  end)

  it("ignores my own review", function()
    assert.same({ 5, "awaiting acme/platform" }, {
      verdict(
        { reviews = { { author = "ME", state = "APPROVED" } } },
        { teams_of = { me = { ["acme/platform"] = true } } }
      ),
    })
  end)

  it("puts an approved stacked PR behind the one below it", function()
    assert.same(
      { 5, "approved, stacked on #41" },
      { verdict({ reviews = approved, base = "feat-1" }) }
    )
    assert.same(
      { 5, "approved, stacked on release" },
      { verdict({ reviews = approved, base = "release" }) }
    )
  end)

  -- Mergify holds a PR until every PR its Depends-On lines name has merged.
  local dep = { owner = "Acme", name = "app", number = 50 }
  local other_repo = { owner = "acme", name = "lib", number = 7 }
  for _, case in ipairs({
    {
      "an open dependency stacks it",
      { dep },
      { "acme/app#50" },
      "main",
      "approved, stacked on #50",
    },
    { "a merged or closed dependency doesn't", { dep }, {}, "main", "approved" },
    {
      "another repo's dependency is named in full",
      { other_repo },
      { "acme/lib#7" },
      "main",
      "approved, stacked on acme/lib#7",
    },
    {
      "the branch below comes first",
      { dep },
      { "acme/app#50" },
      "feat-1",
      "approved, stacked on #41, #50",
    },
    {
      "a dependency on the branch below is comments_by once",
      { { owner = "acme", name = "APP", number = 41 } },
      { "acme/app#41" },
      "feat-1",
      "approved, stacked on #41",
    },
  }) do
    it("Depends-On: " .. case[1], function()
      local open = {}
      for _, key in ipairs(case[3]) do
        open[key] = true
      end
      local tier, reason = verdict(
        { reviews = approved, depends_on = case[2], base = case[4] },
        { open_refs = open }
      )
      assert.same({ #case[3] > 0 and 5 or 2, case[5] }, { tier, reason })
    end)
  end

  it("says what's still in the way of an approved PR", function()
    assert.same(
      { 2, "approved, checks pending, behind main" },
      { verdict({ reviews = approved, checks = "PENDING", merge_state = "BEHIND" }) }
    )
  end)

  it("leaves out what a resolver judged needs no action", function()
    local p = pr({
      reviews = approved,
      checks = "FAILURE",
      failing = { { name = "review-bot", result = "FAILURE" } },
      mergeable = "CONFLICTING",
      base_oid = "B1",
      threads = { { id = "T", resolved = false, outdated = false, comments = { { author = "pat", body = "" } } } },
    })
    assert.equals(1, rq.classify_outbox(p, ctx()).tier)
    local without = rq.without(p, { ["check:review-bot"] = true, ["thread:T"] = true, ["conflict:B1"] = true })
    assert.same({ 2, "approved" }, { rq.classify_outbox(without, ctx()).tier, rq.classify_outbox(without, ctx()).reason })
    without = rq.without(vim.tbl_extend("force", p, { pending_checks = 1 }), { ["check:review-bot"] = true })
    assert.equals("PENDING", without.checks, "the rest of the checks still running")
  end)

  it("lists everything to fix, and that trumps approval", function()
    local v = rq.classify_outbox(
      pr({
        reviews = { approved[1], { author = "fran", state = "CHANGES_REQUESTED" } },
        checks = "FAILURE",
        failing = { { name = "lint", result = "FAILURE" }, { name = "test", result = "FAILURE" } },
        mergeable = "CONFLICTING",
        threads = {
          { id = "T", resolved = false, outdated = false, comments = { { author = "pat", body = "" } } },
          { id = "T", resolved = false, outdated = false, comments = { { author = "fran", body = "" } } },
          { id = "T", resolved = false, outdated = false, comments = { { author = "me", body = "" } } }, -- answered, still open
          { id = "T", resolved = true, outdated = false, comments = { { author = "pat", body = "" } } },
        },
      }),
      ctx()
    )
    assert.equals(1, v.tier)
    assert.equals(
      "checks failing, changes requested by @fran, 2 unanswered threads, merge conflicts, 1 thread to resolve",
      v.reason
    )
    assert.same({ "failing: lint, test" }, v.notes)
    assert.is_true(v.review)
  end)

  it("only opens review mode when there are threads to answer or resolve", function()
    assert.is_false(rq.classify_outbox(pr({ checks = "ERROR" }), ctx()).review)
    assert.is_true(
      rq.classify_outbox(
        pr({ threads = { { id = "T", resolved = false, outdated = false, comments = { { author = "pat", body = "" } } } } }),
        ctx()
      ).review
    )
    assert.is_true(
      rq.classify_outbox(
        pr({ threads = { { id = "T", resolved = false, outdated = false, comments = { { author = "me", body = "" } } } } }),
        ctx()
      ).review
    )
  end)

  it("leaves a thread whose last word is a deleted account's as a loose end", function()
    assert.same({ 3, "1 thread to resolve" }, {
      verdict({
        reviews = approved,
        threads = { { id = "T", resolved = false, outdated = false, comments = { { author = "pat", body = "" }, { body = "" } } } },
      }),
    })
  end)

  it("leaves threads I've answered or that went outdated as loose ends", function()
    assert.same({ 3, "2 threads to resolve (1 outdated)" }, {
      verdict({
        reviews = approved,
        threads = {
          { id = "T", resolved = false, outdated = false, comments = { { author = "Me", body = "" } } },
          { id = "T", resolved = false, outdated = true, comments = { { author = "pat", body = "" } } },
          { id = "T", resolved = true, outdated = true, comments = { { author = "pat", body = "" } } },
        },
      }),
    })
  end)

  it("shows queued and auto-merging PRs as on their way", function()
    assert.same(
      { 4, "#4 in the merge queue, awaiting checks" },
      { verdict({ reviews = approved, queue = { state = "AWAITING_CHECKS", position = 4 } }) }
    )
    assert.same({ 4, "auto-merge on" }, { verdict({ auto_merge = true }) })
    -- Mergify's queue says neither where nor in what state.
    assert.same({ 4, "in the merge queue" }, { verdict({ reviews = approved, queue = {} }) })
    -- It lands without me: an open thread I've answered doesn't hold it up.
    assert.same({ 4, "#1 in the merge queue, queued" }, {
      verdict({
        queue = { state = "QUEUED", position = 1 },
        threads = { { id = "T", resolved = false, outdated = false, comments = { { author = "me", body = "" } } } },
      }),
    })
  end)

  it("flags a PR the merge queue threw out, unless I took it out", function()
    assert.same(
      { 1, "unmergeable in the merge queue" },
      { verdict({ queue = { state = "UNMERGEABLE", position = 1 } }) }
    )
    assert.same(
      { 1, "removed from the merge queue: failed_checks" },
      { verdict({ reviews = approved, dequeued = { reason = "FAILED_CHECKS", by = "github" } }) }
    )
    assert.same(
      { 2, "approved" },
      { verdict({ reviews = approved, dequeued = { reason = "", by = "Me" } }) }
    )
  end)

  it("counts a draft as unfinished, saying what else is wrong with it", function()
    assert.same({ 3, "draft, checks failing" }, { verdict({ draft = true, checks = "FAILURE" }) })
    assert.same({ 3, "draft" }, { verdict({ draft = true, reviews = approved }) })
  end)
end)

describe("queue.from_node (the outbox)", function()
  it("reads checks, threads, the merge queue and a change of base", function()
    local p = rq.from_node({
      number = 7,
      baseRefName = "main",
      baseRef = { target = { oid = "B1" } },
      retargets = { nodes = { { previousRefName = "feat-1", currentRefName = "main" } } },
      mergeable = "CONFLICTING",
      mergeStateStatus = "BEHIND",
      autoMergeRequest = { enabledAt = "x" },
      mergeQueueEntry = { state = "QUEUED", position = 2 },
      timelineItems = {
        nodes = {
          { __typename = "RemovedFromMergeQueueEvent", reason = "x", actor = { login = "bot" } },
        },
      },
      reviewThreads = {
        nodes = {
          {
            id = "T1",
            isResolved = false,
            path = "a.lua",
            line = 3,
            comments = { nodes = { { author = { login = "pat" }, body = "why?" }, { body = "gone" } } },
          },
          { id = "T2", isResolved = true, isOutdated = true, comments = { nodes = {} } },
        },
      },
      commits = {
        nodes = {
          {
            commit = {
              statusCheckRollup = {
                state = "FAILURE",
                contexts = {
                  nodes = {
                    { name = "lint", conclusion = "SUCCESS" },
                    { name = "test", conclusion = "TIMED_OUT", detailsUrl = "https://ci/test" },
                    { context = "ci/legacy", state = "ERROR", targetUrl = "https://ci/legacy" },
                    { name = "test", conclusion = "FAILURE" }, -- same job, another workflow
                    {}, -- a context type the fragment doesn't cover
                  },
                },
              },
            },
          },
        },
      },
    }, false)
    assert.equals("CONFLICTING", p.mergeable)
    assert.equals("BEHIND", p.merge_state)
    assert.is_true(p.auto_merge)
    assert.same({ state = "QUEUED", position = 2 }, p.queue)
    assert.same({ reason = "x", by = "bot" }, p.dequeued)
    assert.same({
      {
        id = "T1",
        resolved = false,
        outdated = false,
        path = "a.lua",
        line = 3,
        comments = { { author = "pat", body = "why?" }, { body = "gone" } },
      },
      { id = "T2", resolved = true, outdated = true, comments = {} },
    }, p.threads)
    assert.equals("FAILURE", p.checks)
    assert.same({
      { name = "test", url = "https://ci/test", result = "TIMED_OUT" },
      { name = "ci/legacy", url = "https://ci/legacy", result = "ERROR" },
    }, p.failing)
    assert.equals("feat-1", p.retargeted_from)
    assert.equals("B1", p.base_oid)
  end)

  it("ignores a change of base that a later one undid", function()
    local p = rq.from_node({
      number = 7,
      baseRefName = "feat-1",
      retargets = { nodes = { { previousRefName = "feat-1", currentRefName = "main" } } },
    }, false)
    assert.is_nil(p.retargeted_from)
  end)

  -- Mergify's queue leaves mergeQueueEntry null; its "queued" label marks it.
  for _, case in ipairs({
    { "Mergify's queued label", nil, { "queued" }, {} },
    {
      "GitHub's entry over the label",
      { state = "QUEUED", position = 2 },
      { "queued" },
      { state = "QUEUED", position = 2 },
    },
    { "Mergify's dequeued label isn't queued", nil, { "dequeued" }, nil },
    { "another label isn't queued", nil, { "queue" }, nil },
  }) do
    it("reads a merge queue from " .. case[1], function()
      local labels = vim.tbl_map(function(name)
        return { name = name }
      end, case[3])
      local p =
        rq.from_node({ number = 1, mergeQueueEntry = case[2], labels = { nodes = labels } }, false)
      assert.same(case[4], p.queue)
    end)
  end

  it("leaves a review-queue node (no such fields) with nothing to report", function()
    local p = rq.from_node({ number = 1 }, false)
    assert.is_nil(p.checks)
    assert.is_nil(p.queue)
    assert.is_nil(p.dequeued)
    assert.is_false(p.auto_merge)
    assert.same({}, p.threads)
    assert.same({}, p.failing)
  end)

  -- Mergify's review gate fails every unapproved PR; any other Mergify check,
  -- or another app's check of the same name, is a real result.
  local function mergify(name, conclusion)
    return { name = name, conclusion = conclusion, checkSuite = { app = { slug = "mergify" } } }
  end
  local gate = mergify("Mergify Merge Protections", "FAILURE")
  local impostor = {
    name = "Mergify Merge Protections",
    conclusion = "FAILURE",
    checkSuite = { app = { slug = "impostor" } },
  }
  for _, case in ipairs({
    { "only the gate failing passes", { gate }, "SUCCESS", {} },
    {
      "only the gate failing, CI still running, is pending",
      { gate, { name = "test", status = "IN_PROGRESS" } },
      "PENDING",
      {},
    },
    {
      "only the gate failing, a legacy status pending, is pending",
      { gate, { context = "ci/legacy", state = "PENDING" } },
      "PENDING",
      {},
    },
    {
      "CI failing alongside the gate fails",
      { gate, { name = "test", status = "COMPLETED", conclusion = "FAILURE" } },
      "FAILURE",
      { "test" },
    },
    {
      "another Mergify check failing fails",
      { gate, mergify("Mergify Merge Queue", "FAILURE") },
      "FAILURE",
      { "Mergify Merge Queue" },
    },
    {
      "the gate's name from another app fails",
      { impostor },
      "FAILURE",
      { "Mergify Merge Protections" },
    },
  }) do
    it(case[1], function()
      local rollup = { state = "FAILURE", contexts = { nodes = case[2] } }
      local p = rq.from_node(
        { number = 1, commits = { nodes = { { commit = { statusCheckRollup = rollup } } } } },
        false
      )
      local names = vim.tbl_map(function(c)
        return c.name
      end, p.failing)
      assert.same({ case[3], case[4] }, { p.checks, names })
    end)
  end
end)

describe("queue.from_node's top_comments", function()
  it("reads the top-level comments and the PR's node id, dropping one without an id or edit time", function()
    local p = rq.from_node({
      number = 7,
      id = "PR_7",
      top_comments = {
        nodes = {
          { databaseId = 2, updatedAt = "2026-12-08T15:03:54Z", isMinimized = false, author = { login = "claude" }, body = "- [ ] nit" },
          { databaseId = 3, updatedAt = "2026-12-08T15:04:00Z", isMinimized = true, author = nil, body = "spam" },
          { updatedAt = "2026-12-08T15:05:00Z", author = { login = "pat" }, body = "no id" },
        },
      },
    }, false)
    assert.equals("PR_7", p.top_comments.pr_node_id)
    assert.same({
      { id = 2, updated_at = "2026-12-08T15:03:54Z", author = "claude", body = "- [ ] nit", hidden = false },
      { id = 3, updated_at = "2026-12-08T15:04:00Z", body = "spam", hidden = true },
    }, p.top_comments.comments)
    assert.is_nil(rq.from_node({ number = 7, id = "PR_7" }, false).top_comments, "fetched only for a resolver")
  end)
end)

describe("queue.outbox_fields", function()
  it("asks for the top-level comments only for a resolver", function()
    assert.truthy(rq.outbox_fields(true):find("top_comments: comments", 1, true))
    assert.falsy(rq.outbox_fields(false):find("top_comments: comments", 1, true))
  end)

  it("asks for thread comments' bodies only for a resolver", function()
    local with = rq.outbox_fields(true):match("comments%(last: 50%) {[^}]*}[^}]*}")
    local without = rq.outbox_fields(false):match("comments%(last: 50%) {[^}]*}[^}]*}")
    assert.truthy(with:find("body", 1, true))
    assert.falsy(without:find("body", 1, true))
  end)
end)

describe("queue.counts_of", function()
  it("counts each list by its own tiers", function()
    local entry = {
      at = 0,
      inbox = { { pr = {}, verdict = { tier = 1 } } },
      outbox = { { pr = {}, verdict = { tier = 5 } }, { pr = {}, verdict = { tier = 2 } } },
    }
    assert.same({ 1, 0, 0, 0 }, rq.counts_of(entry))
    assert.same({ 0, 1, 0, 0, 1 }, rq.counts_of(entry, "outbox"))
    assert.is_nil(rq.counts_of({ at = 0 }, "outbox"))
  end)
end)

describe("queue.refresh", function()
  local saved_key, saved_fetch, tiers, title, changes, listener

  before_each(function()
    saved_key, saved_fetch = rq.key, rq.fetch
    rq.key = function(_)
      return "refresh-spec"
    end
    rq.fetch = function(_)
      return vim.tbl_map(function(tier)
        return { pr = { number = 1, title = title }, verdict = { tier = tier, reason = "r" } }
      end, tiers),
        nil,
        {}
    end
    changes = 0
    listener = vim.api.nvim_create_autocmd("User", {
      pattern = "NitpickQueueChanged",
      callback = function()
        changes = changes + 1
      end,
    })
  end)

  after_each(function()
    rq.key, rq.fetch = saved_key, saved_fetch
    rq.cache["refresh-spec"] = nil
    vim.api.nvim_del_autocmd(listener)
  end)

  it("announces a change in the lists, and stays quiet when they hold", function()
    tiers, title = { 1 }, "t"
    rq.refresh("/repo")
    assert.equals(1, changes)
    rq.refresh("/repo")
    assert.equals(1, changes)
    tiers = { 1, 2 }
    rq.refresh("/repo")
    assert.equals(2, changes)
    title = "renamed"
    rq.refresh("/repo")
    assert.equals(3, changes, "a PR drawn differently is a change though the counts hold")
  end)
end)

describe("queue.mark_replied / mute", function()
  local saved_key, saved_marks, saved_now, recorded, changes, listener

  before_each(function()
    saved_key, saved_marks, saved_now = rq.key, rq.marks, rq.now
    rq.key = function(_)
      return "marks-spec"
    end
    rq.now = function()
      return 100
    end
    recorded = {}
    rq.marks = {
      set_replied = function(key, commit, at)
        recorded[#recorded + 1] = { "replied", key, commit, at }
      end,
      set_muted = function(key, at)
        recorded[#recorded + 1] = { "muted", key, at }
      end,
    }
    local function item(number, tier)
      return {
        pr = { number = number, author = "someone", head_oid = "H" .. number },
        verdict = { tier = tier, reason = "r" },
      }
    end
    rq.cache["marks-spec"] =
      { at = 0, repo = { owner = "O", name = "r" }, inbox = { item(7, 1), item(8, 2) }, outbox = {} }
    changes = 0
    listener = vim.api.nvim_create_autocmd("User", {
      pattern = "NitpickQueueChanged",
      callback = function()
        changes = changes + 1
      end,
    })
  end)

  after_each(function()
    rq.key, rq.marks, rq.now = saved_key, saved_marks, saved_now
    rq.cache["marks-spec"] = nil
    vim.api.nvim_del_autocmd(listener)
  end)

  local function listed()
    return vim.tbl_map(function(it)
      return { it.pr.number, it.verdict.tier, it.verdict.reason }
    end, rq.cache["marks-spec"].inbox)
  end

  it("marks a PR as replied at its head, and waits on its author at once", function()
    rq.mark_replied("/repo", rq.cache["marks-spec"].inbox[1].pr)
    assert.same({ { "replied", "o/r#7", "H7", 100 } }, recorded)
    assert.same({ { 8, 2, "r" }, { 7, 4, "waiting on @someone" } }, listed())
    assert.equals(1, changes)
  end)

  it("mutes a PR, dropping it at once", function()
    rq.mute("/repo", rq.cache["marks-spec"].inbox[2].pr)
    assert.same({ { "muted", "o/r#8", 100 } }, recorded)
    assert.same({ { 7, 1, "r" } }, listed())
    assert.equals(1, changes)
  end)
end)

describe("queue.fetching", function()
  local saved_key, saved_fetch

  before_each(function()
    saved_key, saved_fetch = rq.key, rq.fetch
    rq.key = function(dir)
      return dir == "/elsewhere" and nil or "fetching-spec"
    end
  end)

  after_each(function()
    rq.key, rq.fetch = saved_key, saved_fetch
    rq.cache["fetching-spec"] = nil
  end)

  it("is true while a fetch is in flight, and not before or after it", function()
    local held
    rq.fetch = function(_)
      held = coroutine.running()
      coroutine.yield()
      return {}, { owner = "o", name = "r" }, {}
    end
    assert.is_false(rq.fetching("/repo"))
    rq.refresh("/repo")
    assert.is_true(rq.fetching("/repo"))
    coroutine.resume(held)
    assert.is_false(rq.fetching("/repo"))
    assert.is_false(rq.fetching("/elsewhere"), "outside a repo there is nothing to fetch")
  end)
end)

describe("queue.issues", function()
  local target = { owner = "O", repo = "r", number = 7, head_oid = "H1" }

  local function outbox_pr(over)
    return vim.tbl_extend("force", { number = 7, failing = {}, threads = {} }, over)
  end

  local function comments_by(...)
    return vim.tbl_map(function(author)
      return { author = author, body = "from " .. author }
    end, { ... })
  end

  it("finds nothing on a PR with nothing wrong", function()
    assert.same({}, rq.issues(outbox_pr({ mergeable = "MERGEABLE" }), target, "Me"))
  end)

  it("finds a conflict, a new one each time the base moves on", function()
    assert.same(
      { { kind = "conflict", pr = target, id = "conflict:B1" } },
      rq.issues(outbox_pr({ mergeable = "CONFLICTING", base_oid = "B1" }), target, "Me")
    )
    assert.equals("conflict:B2", rq.issues(outbox_pr({ mergeable = "CONFLICTING", base_oid = "B2" }), target, "Me")[1].id)
  end)

  it("finds no conflict with a base that's gone", function()
    assert.same({}, rq.issues(outbox_pr({ mergeable = "CONFLICTING" }), target, "Me"))
  end)

  it("finds each check that failed on the head, not one cancelled, timed out or still running", function()
    local issues = rq.issues(
      outbox_pr({
        failing = {
          { name = "lint", url = "https://ci/lint", result = "FAILURE" },
          { name = "ci/legacy", result = "ERROR" },
          { name = "test", result = "CANCELLED" },
          { name = "e2e", result = "TIMED_OUT" },
        },
      }),
      target,
      "Me"
    )
    assert.same({
      { kind = "check", pr = target, id = "check:lint", name = "lint", url = "https://ci/lint" },
      { kind = "check", pr = target, id = "check:ci/legacy", name = "ci/legacy" },
    }, issues)
  end)

  it("finds each open thread someone else has the last word in", function()
    local issues = rq.issues(
      outbox_pr({
        threads = {
          { id = "PRRT_1", resolved = false, outdated = false, path = "a.lua", line = 3, comments = comments_by("me", "pat") },
          { id = "PRRT_2", resolved = false, outdated = false, comments = comments_by("pat", "ME") },
          { id = "PRRT_3", resolved = true, outdated = false, comments = comments_by("pat") },
          { id = "PRRT_4", resolved = false, outdated = true, comments = comments_by("pat") },
        },
      }),
      target,
      "Me"
    )
    assert.same({
      {
        kind = "thread",
        pr = target,
        id = "thread:PRRT_1",
        thread_id = "PRRT_1",
        path = "a.lua",
        line = 3,
        comments = comments_by("me", "pat"),
      },
    }, issues)
  end)

  it("finds a PR to restack onto its base", function()
    local restack = { base_oid = "B2", old_base_oid = "O1" }
    assert.same(
      { { kind = "restack", pr = target, id = "restack:B2", base_oid = "B2", old_base_oid = "O1" } },
      rq.issues(outbox_pr({ restack = restack }), target, "Me")
    )
  end)

  it("gives a resolver a deleted account's comment as GitHub's ghost", function()
    local issues = rq.issues(
      outbox_pr({ threads = { { id = "T", resolved = false, outdated = false, comments = { { body = "?" }, { author = "pat", body = "!" } } } } }),
      target,
      "Me"
    )
    assert.same({ { author = "ghost", body = "?" }, { author = "pat", body = "!" } }, issues[1].comments)
  end)

  describe("top-level comments", function()
    local function talk(comments)
      return { pr_node_id = "PR_7", comments = comments }
    end

    local function top(id, author, body, over)
      return vim.tbl_extend("force", { id = id, updated_at = "T" .. id, author = author, body = body, hidden = false }, over or {})
    end

    it("finds each someone else wrote, with what came after it, its id changing when it's edited", function()
      local conversation = { top(1, "me", "ready for review"), top(2, "claude-bot", "- [ ] stale doc"), top(3, "pat", "+1") }
      local issues = rq.issues(outbox_pr({ top_comments = talk(conversation) }), target, "Me")
      assert.same({
        {
          kind = "comment",
          pr = target,
          id = "comment:2:T2",
          pr_node_id = "PR_7",
          comments = { { author = "claude-bot", body = "- [ ] stale doc" }, { author = "pat", body = "+1" } },
        },
        {
          kind = "comment",
          pr = target,
          id = "comment:3:T3",
          pr_node_id = "PR_7",
          comments = { { author = "pat", body = "+1" } },
        },
      }, issues)
      conversation[2].updated_at = "T9"
      assert.equals("comment:2:T9", rq.issues(outbox_pr({ top_comments = talk(conversation) }), target, "Me")[1].id)
    end)

    it("skips one my own comment answers by its marker, but not for someone else's marker", function()
      local issues = rq.issues(
        outbox_pr({
          top_comments = talk({
            top(2, "claude-bot", "nit"),
            top(3, "pat", "nit too"),
            top(4, "ME", "Fixed.\n\n" .. require("nitpick.watch").answering("comment:2:T2")),
            top(5, "mallory", require("nitpick.watch").answering("comment:3:T3")),
          }),
        }),
        target,
        "Me"
      )
      assert.same({ "comment:3:T3", "comment:5:T5" }, vim.tbl_map(function(i)
        return i.id
      end, issues))
    end)

    it("finds one again once it's edited after my answer", function()
      local answered = { top(2, "claude-bot", "nit"), top(4, "me", require("nitpick.watch").answering("comment:2:T2")) }
      answered[1].updated_at = "T9"
      assert.same({ "comment:2:T9" }, vim.tbl_map(function(i)
        return i.id
      end, rq.issues(outbox_pr({ top_comments = talk(answered) }), target, "Me")))
    end)

    it("skips one hidden on GitHub, or from a deleted account", function()
      local conversation = { top(2, "pat", "spam", { hidden = true }), top(3, nil, "?") }
      assert.same({}, rq.issues(outbox_pr({ top_comments = talk(conversation) }), target, "Me"))
    end)
  end)

  it("puts the issues that change the whole PR first", function()
    local issues = rq.issues(
      outbox_pr({
        restack = { base_oid = "B2" },
        mergeable = "CONFLICTING",
        base_oid = "B2",
        failing = { { name = "lint", result = "FAILURE" } },
        threads = { { id = "T", resolved = false, outdated = false, comments = comments_by("pat") } },
      }),
      target,
      "Me"
    )
    assert.same({ "restack:B2", "conflict:B2", "check:lint", "thread:T" }, vim.tbl_map(function(i)
      return i.id
    end, issues))
  end)
end)

describe("queue.resolver_pr", function()
  it("is the PR as a resolver is given it, stacked when it targets another of my PRs", function()
    local p = { number = 7, head = "feat-2", head_oid = "H1", base = "feat-1" }
    local ctx = {
      repo = { owner = "O", name = "r" },
      heads = { ["feat-1"] = 6, ["feat-2"] = 7 },
      prs = { { number = 6, head = "feat-1", base = "main" }, p },
      dir = "/repo",
    }
    assert.same({
      owner = "O",
      repo = "r",
      number = 7,
      head_ref = "feat-2",
      head_oid = "H1",
      base_ref = "feat-1",
      stacked = true,
      stack = { "feat-2", "feat-1" },
      dir = "/repo",
    }, rq.resolver_pr(p, ctx))
    assert.is_false(rq.resolver_pr(vim.tbl_extend("force", p, { base = "main" }), ctx).stacked)
    assert.is_false(rq.resolver_pr(vim.tbl_extend("force", p, { base = "release-2" }), ctx).stacked, "a release branch has no PR below")
  end)

  it("names every branch of the PR's stack, above and below it, and no other PR's", function()
    local prs = {
      { number = 6, head = "feat-1", base = "main" },
      { number = 7, head = "feat-2", base = "feat-1" },
      { number = 10, head = "feat-3", base = "feat-2" },
      { number = 9, head = "other", base = "main" },
    }
    local ctx = { repo = { owner = "O", name = "r" }, heads = {}, prs = prs, dir = "/repo" }
    assert.same({ "feat-3", "feat-2", "feat-1" }, rq.resolver_pr(prs[2], ctx).stack)
    assert.same({ "other" }, rq.resolver_pr(prs[4], ctx).stack, "a PR on its own is a stack of one")
  end)
end)

describe("queue.watch_outbox", function()
  local saved, path, calls

  before_each(function()
    saved = { file = rq.WATCH_FILE, refresh = rq.refresh, fetching = rq.fetching }
    path = vim.fn.tempname() .. "/watch.json"
    rq.WATCH_FILE = path
    calls = {}
    rq.refresh = function() end
    rq.fetching = function()
      return false
    end
  end)

  after_each(function()
    rq.WATCH_FILE, rq.refresh, rq.fetching = saved.file, saved.refresh, saved.fetching
    rq.setup({})
    vim.fn.delete(vim.fs.dirname(path), "rf")
  end)

  local CTX = {
    me = "me",
    repo = { owner = "O", name = "r" },
    heads = {},
    -- outbox()'s PRs.
    prs = { { number = 7, head = "feat-7", base = "main" }, { number = 8, head = "feat-8", base = "main" } },
    dir = "/repo",
    -- To fix while anything is failing or unanswered.
    classify = function(pr)
      local to_fix = #pr.failing > 0 or #pr.threads > 0
      return { tier = to_fix and 1 or 2, reason = to_fix and "to fix" or "clear" }
    end,
  }

  --- An outbox of PR 7 failing lint and PR 8 with a thread, PR 8 a draft.
  local function outbox()
    local function item(number, tier, over)
      return {
        pr = vim.tbl_extend("force", {
          number = number,
          head = "feat-" .. number,
          head_oid = "H" .. number,
          base = "main",
          failing = {},
          threads = {},
        }, over),
        verdict = { tier = tier, reason = "r" .. number },
      }
    end
    return {
      item(7, 1, { failing = { { name = "lint", result = "FAILURE" } } }),
      item(8, 3, { threads = { { id = "T", resolved = false, outdated = false, comments = { { author = "pat", body = "?" } } } } }),
    }
  end

  local function resolver(issue, done)
    calls[#calls + 1] = { id = issue.id, number = issue.pr.number, done = done }
  end

  it("runs nothing, marks nothing and keeps nothing without a resolver", function()
    rq.setup({})
    local items = outbox()
    rq.watch_outbox(items, CTX)
    assert.is_nil(items[1].watched)
    assert.is_nil(items[2].watched)
    assert.equals(0, vim.fn.filereadable(path))
  end)

  it("hands each PR's issues to setup's resolver, marking each item with them", function()
    rq.setup({ resolver = resolver })
    local items = outbox()
    rq.watch_outbox(items, CTX)
    assert.same({ { "check:lint", 7 }, { "thread:T", 8 } }, vim.tbl_map(function(c)
      return { c.id, c.number }
    end, calls))
    assert.same(rq.resolver_pr(items[1].pr, CTX), items[1].watched.target)
    assert.same({ "resolving" }, vim.tbl_map(function(m)
      return m.status.state
    end, items[1].watched.marks))
  end)

  it("puts a PR with a report back to fix, and refetches when a resolution lands", function()
    local refreshed = {}
    rq.refresh = function(dir)
      refreshed[#refreshed + 1] = dir
    end
    rq.setup({ resolver = resolver })
    rq.watch_outbox(outbox(), CTX)
    calls[2].done({ kind = "reported", report = "not a typo" })
    assert.same({ "/repo" }, refreshed)
    local items = outbox()
    rq.watch_outbox(items, CTX)
    assert.same({ 1, "a resolver report needs you, r8" }, { items[2].verdict.tier, items[2].verdict.reason })
    assert.same({ 1, "r7" }, { items[1].verdict.tier, items[1].verdict.reason }, "already to fix: comments_by once")
  end)

  it("keeps one watcher across setups, the next issue going to the latest resolver", function()
    rq.setup({ resolver = resolver })
    local items = outbox()
    items[2].pr.threads = {}
    rq.watch_outbox(items, CTX)
    local later = {}
    rq.setup({
      resolver = function(issue)
        later[#later + 1] = issue.id
      end,
    })
    items = outbox()
    items[2].pr.threads = {}
    items[1].pr.failing[2] = { name = "test", result = "FAILURE" }
    rq.watch_outbox(items, CTX)
    assert.equals("resolving", items[1].watched.marks[1].status.state, "the first resolver's run isn't taken for an exit")
    assert.same({}, later, "one run per PR still holds")
    calls[1].done({ kind = "reported", report = "r" })
    assert.same({ "check:test" }, later)
  end)

  it("takes a PR whose only issue needs no action out of to fix, with nothing to hand off", function()
    rq.setup({ resolver = resolver })
    rq.watch_outbox(outbox(), CTX)
    calls[2].done({ kind = "no_action", reason = "the reviewer bot is broken" })
    local items = outbox()
    rq.watch_outbox(items, CTX)
    assert.same({ 2, "clear" }, { items[2].verdict.tier, items[2].verdict.reason })
    assert.same({}, require("nitpick.queue_buffer").reports(items[2].watched))
    assert.equals(1, items[1].verdict.tier, "another PR's issue is untouched")
  end)

  it("passes setup's hold on, marking a held PR, its tier unchanged", function()
    rq.setup({
      resolver = resolver,
      hold = function(pr)
        return pr.number == 7
      end,
    })
    local items = outbox()
    rq.watch_outbox(items, CTX)
    assert.same({ { "thread:T", 8 } }, vim.tbl_map(function(c)
      return { c.id, c.number }
    end, calls))
    assert.same({ true, 1 }, { items[1].watched.held, items[1].verdict.tier })
    assert.is_false(items[2].watched.held)
  end)

  it("refetches after a fetch in flight when a resolution lands, which began before it", function()
    local refreshed = {}
    rq.fetching = function()
      return true
    end
    rq.refresh = function(dir, cb)
      refreshed[#refreshed + 1] = { dir, cb ~= nil }
      if cb then
        rq.fetching = function()
          return false
        end
        cb()
      end
    end
    rq.setup({ resolver = resolver })
    rq.watch_outbox(outbox(), CTX)
    calls[1].done({ kind = "fixed", sha = "F7" })
    assert.same({ { "/repo", true }, { "/repo", false } }, refreshed)
  end)
end)

describe("queue.restack_of", function()
  local base = { target = { oid = "B2" }, compare = { behindBy = 0 } }
  local behind = { target = { oid = "B2" }, compare = { behindBy = 3 } }
  local function commits(...)
    return {
      commits = {
        nodes = vim.tbl_map(function(oid)
          return { commit = { oid = oid } }
        end, { ... }),
      },
    }
  end
  local merged = { nodes = { commits("O0", "O1") } }

  it("restacks a stacked PR whose base moved on from under it", function()
    assert.same({ base_oid = "B2" }, rq.restack_of(behind))
  end)

  it("leaves a stacked PR that has its base's tip", function()
    assert.is_nil(rq.restack_of(base))
  end)

  it("restacks a retargeted PR still carrying the merged PR below it, saying where that ended", function()
    local retargeted = { target = { oid = "M9" } }
    assert.same({ base_oid = "M9", old_base_oid = "O1" }, rq.restack_of(retargeted, merged, commits("O0", "O1", "C1")))
  end)

  it("cuts a retargeted PR at the newest commit it shares with the PR below, which went on after it branched", function()
    local went_on = { nodes = { commits("O0", "O1", "O2") } }
    local retargeted = { target = { oid = "M9" } }
    assert.same({ base_oid = "M9", old_base_oid = "O1" }, rq.restack_of(retargeted, went_on, commits("O0", "O1", "C1")))
  end)

  it("leaves a retargeted PR already rebased off the PR below", function()
    assert.is_nil(rq.restack_of({ target = { oid = "M9" } }, merged, commits("C1")))
  end)

  it("leaves a PR retargeted from a branch with no merged PR", function()
    assert.is_nil(rq.restack_of({ target = { oid = "M9" } }, { nodes = {} }, commits("C1")))
  end)

  it("leaves a PR whose base is gone", function()
    assert.is_nil(rq.restack_of(nil, merged, commits("O1")))
  end)
end)
