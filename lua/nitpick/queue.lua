-- The inbox and the outbox: the open PRs in a repo that actually need MY review
-- (the inbox), and my own open PRs by what they are waiting on (the outbox),
-- fetched in the background and cached.
--
-- "Requested" is not the same as "needed". GitHub's `review-requested:@me`
-- includes every request to every team I'm in (in a monorepo, a broad parent
-- team is on nearly everything), and keeps listing a PR after someone else has
-- already satisfied the CODEOWNERS rule I'd satisfy. Conversely, submitting any
-- review -- even a comment -- removes my request, so a PR I only commented on
-- drops out of that search while still needing my approval. So the candidates
-- are `review-requested:@me` + `reviewed-by:@me`, and classify_inbox() decides from
-- the PR's files, CODEOWNERS and the approvals so far.
--
-- Inbox tiers, most pressing first:
--   1 back to you  I requested changes (blocking) and it has new commits; or
--                  re-requested after an approval that new commits overtook;
--                  or I only commented, and since then the author pushed,
--                  replied or asked for me again
--   2 needs you    requested by name, and owns files no other owner has
--                  approved; or asked for by name outright
--   3 your team    a team I'm in owns files nobody's approved, but nobody
--                  asked for me by name
--   4 waiting      I only commented, and nothing has happened since: the
--                  author's turn
-- A comment-only review takes those last two out of "needs you": replying
-- hands the turn to the author, as in Gerrit's attention set.
--
-- Per-repo exclusions live in the repo's own git config, not here (this config
-- is public): `git config --add reviewqueue.excludeTeam org/team`. An excluded
-- team only counts when I'm requested by name.
--
-- The same fetch also lists MY open PRs, the outbox, the other way round:
-- what's waiting on me to move them along (classify_outbox()).
--   1 to fix       checks failing, changes requested, review threads someone
--                  else has the last word in, conflicts, or kicked out of the
--                  merge queue
--   2 to merge     every file a code owner's approved, and it targets the
--                  default branch (a stacked PR waits on the one below it)
--   3 to finish    a draft, or loose ends: unresolved threads I've answered,
--                  or that new commits made outdated
--   4 queued       in the merge queue, or auto-merge is on
--   5 waiting      on reviewers, or on the stack below it
-- "Approved" is worked out from CODEOWNERS rather than taken from GitHub's
-- reviewDecision, which is null under rulesets-only protection.

local M = {}

local pr_api = require("nitpick.pr")
local stack = require("nitpick.stack")
local watch = require("nitpick.watch")
local epoch = pr_api.epoch

-- setup()'s hook for what a caller shows of each listed PR (its diff size, say),
-- run inside the fetch's coroutine.
local annotate ---@type fun(dir: string, prs: nitpick.queue.PR[])?
-- setup()'s resolver, watching the outbox; none without one.
local watcher ---@type nitpick.watch.Watcher?
-- Every watcher made, by its file: two on one file would each run its issues.
local watchers = {} ---@type table<string, nitpick.watch.Watcher>
local main_root, mark -- defined below their callers

-- ---------------------------------------------------------------------------
-- CODEOWNERS

--- Split a CODEOWNERS line into tokens: whitespace-separated, `\` escapes the
--- next character (`\ ` for a space in a path, `\#` for a leading #), and an
--- unescaped `#` at the start of a token begins a comment.
---@param line string
---@return string[]
local function tokens(line)
  local out, cur, i = {}, nil, 1
  while i <= #line do
    local c = line:sub(i, i)
    if c == "\\" and i < #line then
      cur = (cur or "") .. line:sub(i + 1, i + 1)
      i = i + 1
    elseif c:match("%s") then
      if cur then
        out[#out + 1], cur = cur, nil
      end
    elseif c == "#" and not cur then
      break
    else
      cur = (cur or "") .. c
    end
    i = i + 1
  end
  if cur then
    out[#out + 1] = cur
  end
  return out
end

--- One glob path segment as an anchored Lua pattern: `*` is any run of
--- characters and `?` any one character (neither crosses `/`: segments don't
--- contain one).
---@param seg string
---@return string
local function seg_pattern(seg)
  local p = seg:gsub("[%^%$%(%)%%%.%[%]%+%-]", "%%%0"):gsub("%*", ".*"):gsub("%?", ".")
  return "^" .. p .. "$"
end

---@param s string
---@return string[]
local function split(s)
  local out = {}
  for part in s:gmatch("[^/]+") do
    out[#out + 1] = part
  end
  return out
end

--- Does CODEOWNERS `pattern` match repo-relative file `path`? GitHub's rules,
--- which are gitignore's minus negation and character ranges:
---   * a leading or inner `/` anchors to the repo root; otherwise the pattern
---     matches at any depth;
---   * `**` spans any number of directories, `*` stays within one;
---   * a pattern matching a directory owns everything under it -- except that
---     a final `*` (`docs/*`) owns only that directory's direct children;
---   * a trailing `/` matches directories only.
---@param pattern string
---@param path string
---@return boolean
function M.glob_match(pattern, path)
  local dir_only = pattern:sub(-1) == "/"
  pattern = pattern:gsub("/+$", "")
  local anchored = pattern:find("/") ~= nil
  local pat = split(pattern)
  if not anchored then
    table.insert(pat, 1, "**")
  end
  local segs = split(path)
  local n = #segs
  local last_star = pat[#pat] == "*"

  -- The pattern consumed segs[1..k]: the whole path, or a leading directory.
  local function accept(k)
    if k == n then
      return not dir_only
    end
    return k > 0 and (dir_only or not last_star)
  end

  local function match(pi, si)
    if pi > #pat then
      return accept(si - 1)
    end
    if pat[pi] == "**" then
      return match(pi + 1, si) or (si <= n and match(pi, si + 1))
    end
    return si <= n and segs[si]:match(seg_pattern(pat[pi])) ~= nil and match(pi + 1, si + 1)
  end
  return match(1, 1)
end

---@class nitpick.queue.Rule
---@field pattern string
---@field owners string[] lowercased, without the leading `@`

--- Parse a CODEOWNERS file into rules, in file order.
---@param text string
---@return nitpick.queue.Rule[]
function M.parse_codeowners(text)
  local rules = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    local toks = tokens(line)
    if #toks > 0 then
      local owners = {}
      for i = 2, #toks do
        -- Emails are valid owners but can't be tied to a login here; skip.
        if toks[i]:sub(1, 1) == "@" then
          owners[#owners + 1] = toks[i]:sub(2):lower()
        end
      end
      rules[#rules + 1] = { pattern = toks[1], owners = owners }
    end
  end
  return rules
end

--- Owners of `path`: the LAST matching rule wins, and a matching rule with no
--- owners un-owns the path (that's how CODEOWNERS carves out exceptions).
---@param rules nitpick.queue.Rule[]
---@param path string
---@return string[]
function M.owners(rules, path)
  for i = #rules, 1, -1 do
    if M.glob_match(rules[i].pattern, path) then
      return rules[i].owners
    end
  end
  return {}
end

-- ---------------------------------------------------------------------------
-- Classification

---@class nitpick.queue.Review
---@field author string
---@field state string APPROVED | CHANGES_REQUESTED | DISMISSED
---@field commit string? oid the review was made on

---@class nitpick.queue.Activity someone saying something on a PR
---@field author string
---@field at integer seconds since the epoch
---@field commit string? the commit a review was made on; none for a comment

---@class nitpick.queue.PR
---@field number integer
---@field title string
---@field url string
---@field author string
---@field draft boolean
---@field head string head ref name
---@field base string base ref name
---@field head_oid string
---@field cross_repo boolean
---@field body string?
---@field depends_on nitpick.queue.Ref[] Mergify `Depends-On:` lines in the body
---@field user_requests string[] logins requested by name
---@field team_requests string[] "org/team" slugs requested
---@field reviews nitpick.queue.Review[] latest opinionated review per user
---@field activity nitpick.queue.Activity[] recent reviews of any kind (thread replies included) and comments on the PR
---@field requests { reviewer: string, at: integer }[] recent review requests: a login or an "org/team" slug, and when
---@field mark nitpick.queue.Mark this machine's marks on it (queue_marks), set by fetch()
---@field files string[]
---@field changes { path: string, additions: integer, deletions: integer }[]
---@field size any? set by setup()'s annotate, for the PRs that make the list
---@field reviewed_by_me boolean? found via `reviewed-by:@me`
--- The rest only for my own PRs (outbox_fields()):
---@field checks string? statusCheckRollup state, merge gates left out: SUCCESS | FAILURE | ERROR | PENDING | EXPECTED
---@field failing nitpick.queue.FailedCheck[] the failing checks, merge gates left out
---@field pending_checks integer checks still running or expected
---@field threads nitpick.queue.Thread[] review threads
---@field mergeable string? MERGEABLE | CONFLICTING | UNKNOWN (computed lazily by GitHub)
---@field merge_state string? mergeStateStatus; only BEHIND is used
---@field auto_merge boolean
---@field queue { state: string?, position: integer? }? in a merge queue: GitHub's says where, Mergify's (a label) doesn't
---@field dequeued { reason: string, by: string? }? last merge-queue event was a removal
---@field retargeted_from string? the base branch it had before its last change of base
---@field base_oid string? the base branch's tip; none once the branch is deleted
---@field restack nitpick.queue.Restack? the outbox with a resolver only: it needs rebasing onto its base
---@field top_comments nitpick.queue.TopComments? the outbox with a resolver only

---@class nitpick.queue.TopComments a PR's top-level comments
---@field pr_node_id string the PR's GraphQL node id, which a top-level comment is posted on
---@field comments nitpick.queue.TopComment[]

---@class nitpick.queue.TopComment a top-level comment on a PR, not on its code
---@field id integer databaseId
---@field updated_at string ISO time of its last edit
---@field author string? none once their account is deleted
---@field body string
---@field hidden boolean minimized on GitHub

---@class nitpick.queue.Restack a PR its base has moved on from under
---@field base_oid string the base branch's tip, which the PR's head doesn't contain
---@field old_base_oid string? the newest commit of the merged PR below still in this PR's history

---@class nitpick.queue.FailedCheck a check that failed on the head commit
---@field name string
---@field url string? its details page
---@field result string conclusion (CheckRun) or state (StatusContext): FAILURE | ERROR | TIMED_OUT | CANCELLED | ACTION_REQUIRED | STARTUP_FAILURE

---@class nitpick.queue.Thread a review thread on the code
---@field id string GraphQL node id
---@field resolved boolean
---@field outdated boolean
---@field path string?
---@field line integer? none once outdated
---@field comments { author: string?, body: string }[] oldest first; the last 50; no author once their account is deleted

---@class nitpick.queue.Ctx
---@field me string
---@field my_teams table<string, true> lowercased slugs, ancestors included
---@field exclude table<string, true> lowercased slugs
---@field rules nitpick.queue.Rule[]
---@field teams_of table<string, table<string, true>> login -> its team slugs

---@class nitpick.queue.Verdict
---@field tier integer 1-4 for the inbox, 1-5 for the outbox
---@field reason string
---@field notes string[]? extra preview lines
---@field review boolean? outbox: open it in review mode (there are threads to answer or resolve)

local lower = string.lower

-- Review tiers, most pressing first: keeping a conversation moving beats starting one.
local BACK_TO_YOU, NEEDS_YOU, YOUR_TEAM, WAITING = 1, 2, 3, 4
M.INBOX_TIER = { BACK_TO_YOU = BACK_TO_YOU, NEEDS_YOU = NEEDS_YOU, YOUR_TEAM = YOUR_TEAM, WAITING = WAITING }
-- Outbox tiers, most pressing first, as OUTBOX_TIERS labels them; the last waits on reviewers.
local TO_FIX, TO_MERGE, TO_FINISH, QUEUED, ON_REVIEWERS = 1, 2, 3, 4, 5
M.OUTBOX_TIER = { TO_FIX = TO_FIX, TO_MERGE = TO_MERGE, TO_FINISH = TO_FINISH, QUEUED = QUEUED, WAITING = ON_REVIEWERS }

local whose_turn -- defined below its caller

---@param set table<string, true>
---@return string[]
local function sorted_keys(set)
  local out = vim.tbl_keys(set)
  table.sort(out)
  return out
end

--- Does `login` satisfy CODEOWNERS `owner` ("user" or "org/team")?
---@param ctx nitpick.queue.Ctx
---@param login string lowercased
---@param owner string lowercased
local function satisfies(ctx, login, owner)
  if owner == login then
    return true
  end
  local teams = ctx.teams_of[login]
  return teams ~= nil and teams[owner] == true
end

--- Does this PR need my review, and how badly? nil = no.
---@param pr nitpick.queue.PR
---@param ctx nitpick.queue.Ctx
---@return nitpick.queue.Verdict?
function M.classify_inbox(pr, ctx)
  local me = lower(ctx.me)
  if lower(pr.author) == me or pr.draft then
    return nil
  end

  local by_name = false
  for _, login in ipairs(pr.user_requests) do
    by_name = by_name or lower(login) == me
  end
  -- When I was last asked for by name: a team's request is what muting is for.
  local requested_at = 0
  for _, r in ipairs(pr.requests) do
    if lower(r.reviewer) == me then
      requested_at = math.max(requested_at, r.at)
    end
  end
  if pr.mark.muted and pr.mark.muted >= requested_at then
    return nil
  end

  local mine ---@type nitpick.queue.Review?
  local approvers = {} ---@type string[]
  for _, r in ipairs(pr.reviews) do
    local who = lower(r.author)
    if who == me then
      mine = r
    elseif r.state == "APPROVED" then
      approvers[#approvers + 1] = who
    end
  end
  -- A dismissed review no longer counts for anything, mine included.
  if mine and mine.state == "DISMISSED" then
    mine = nil
  end

  if mine then
    if mine.commit == pr.head_oid then
      return nil -- already reviewed what's there now
    end
    if mine.state == "CHANGES_REQUESTED" then
      -- Blocks the merge until I look again, whatever anyone else says.
      return { tier = BACK_TO_YOU, reason = "new commits since you requested changes" }
    end
    -- A stale approval still counts unless the branch dismisses stale reviews
    -- (in which case it arrives as DISMISSED, above), so new commits alone
    -- don't need me. Being asked again does.
    if by_name then
      return { tier = BACK_TO_YOU, reason = "re-requested since your approval" }
    end
    return nil
  end

  -- The files I could approve for, and which of my routes (me, or a team of
  -- mine) still has unapproved files: any one owner's approval covers a file.
  local owned, routes = 0, {} ---@type integer, table<string, true>
  for _, path in ipairs(pr.files) do
    local owners = M.owners(ctx.rules, path)
    local my_routes = {}
    for _, o in ipairs(owners) do
      if o == me or ctx.my_teams[o] then
        my_routes[#my_routes + 1] = o
      end
    end
    if #my_routes > 0 then
      owned = owned + 1
      local covered = false
      for _, a in ipairs(approvers) do
        for _, o in ipairs(owners) do
          covered = covered or satisfies(ctx, a, o)
        end
      end
      if not covered then
        for _, o in ipairs(my_routes) do
          routes[o] = true
        end
      end
    end
  end

  local real = {} ---@type table<string, true>
  for o in pairs(routes) do
    if not ctx.exclude[o] then
      real[o] = true
    end
  end

  -- Every file I could approve has an owner's approval, or I own nothing and only commented.
  if not next(routes) and not (owned == 0 and by_name) then
    return nil
  end
  if pr.reviewed_by_me or pr.mark.replied then
    return whose_turn(pr, me, requested_at)
  end
  if by_name then
    local via = next(real) and real or routes
    -- Not a code owner of anything here: a person picked me deliberately.
    local reason = next(via) and ("requested by name, and you own unapproved files via " .. table.concat(
      sorted_keys(via),
      ", "
    )) or "requested by name"
    return { tier = NEEDS_YOU, reason = reason }
  end
  if next(real) then
    local teams = sorted_keys(real)
    local reason = ("%s %s unapproved files; nobody named you"):format(
      table.concat(teams, ", "),
      #teams > 1 and "own" or "owns"
    )
    return { tier = YOUR_TEAM, reason = reason }
  end
  return nil -- only via an excluded team, and nobody named me
end

--- Whose turn it is on a PR I've commented on, or marked as replied to, without
--- approving or requesting changes: replying hands it to the author, as in
--- Gerrit's attention set, and it comes back when they push, reply, or ask for
--- me by name again (`requested_at`).
---@param pr nitpick.queue.PR
---@param me string lowercased
---@param requested_at integer
---@return nitpick.queue.Verdict
function whose_turn(pr, me, requested_at)
  local author = lower(pr.author)
  local said = pr.activity
  if pr.mark.replied then
    said = vim.list_extend({ { author = me, at = pr.mark.replied.at, commit = pr.mark.replied.commit } }, said)
  end
  -- My latest word, the commit my latest review saw, and the author's latest word.
  local mine, seen, seen_at, theirs = 0, nil, -1, 0 ---@type integer, string?, integer, integer
  for _, a in ipairs(said) do
    local who = lower(a.author)
    if who == me then
      mine = math.max(mine, a.at)
      if a.commit and a.at >= seen_at then
        seen, seen_at = a.commit, a.at
      end
    elseif who == author then
      theirs = math.max(theirs, a.at)
    end
  end
  if requested_at > mine then
    return { tier = BACK_TO_YOU, reason = "re-requested since your last word" }
  end
  if seen and seen ~= pr.head_oid then
    return { tier = BACK_TO_YOU, reason = "new commits since you commented" }
  end
  if theirs > mine then
    return { tier = BACK_TO_YOU, reason = ("@%s replied"):format(author) }
  end
  return { tier = WAITING, reason = ("waiting on @%s"):format(author) }
end

--- The CODEOWNERS owners whose approval `pr` still lacks: every owner of each
--- file that none of `approvers` can approve for. Empty = fully approved
--- (including when nothing in it is owned).
---@param pr nitpick.queue.PR
---@param ctx nitpick.queue.Ctx
---@param approvers string[] lowercased logins
---@return string[]
function M.awaiting_owners(pr, ctx, approvers)
  local waiting = {} ---@type table<string, true>
  for _, path in ipairs(pr.files) do
    local owners = M.owners(ctx.rules, path)
    local covered = false
    for _, a in ipairs(approvers) do
      for _, o in ipairs(owners) do
        covered = covered or satisfies(ctx, a, o)
      end
    end
    if not covered then
      for _, o in ipairs(owners) do
        waiting[o] = true
      end
    end
  end
  return sorted_keys(waiting)
end

---@class nitpick.queue.OutboxCtx: nitpick.queue.Ctx
---@field default_branch string?
---@field heads table<string, integer> head ref -> number, over my open PRs
---@field repo { owner: string, name: string }
---@field open_refs table<string, true> ref_key()s of the open PRs among the `Depends-On`s

-- A rollup state, or a check's result, that faults the code; a cancelled, timed-out or blocked run says nothing about it.
local CHECKS_FAILED = { FAILURE = true, ERROR = true }
local CHECKS_PENDING = { PENDING = true, EXPECTED = true }

--- What's holding up one of my own PRs. Unlike classify_inbox(), never nil: every
--- open PR of mine is listed somewhere.
---@param pr nitpick.queue.PR
---@param ctx nitpick.queue.OutboxCtx
---@return nitpick.queue.Verdict
function M.classify_outbox(pr, ctx)
  local me = lower(ctx.me)
  local approvers, blockers = {}, {} ---@type string[], string[]
  for _, r in ipairs(pr.reviews) do
    local who = lower(r.author)
    if who ~= me then
      if r.state == "APPROVED" then
        approvers[#approvers + 1] = who
      elseif r.state == "CHANGES_REQUESTED" then
        blockers[#blockers + 1] = "@" .. r.author
      end
    end
  end

  -- Unresolved threads: someone else's last word is a question for me (to
  -- fix). One I've answered, or one new commits have made outdated, is a loose
  -- end -- probably dealt with, but still open until somebody resolves it.
  local unanswered, loose, outdated = 0, 0, 0
  for _, t in ipairs(pr.threads) do
    if M.unanswered(t, me) then
      unanswered = unanswered + 1
    elseif not t.resolved then
      loose = loose + 1
      outdated = outdated + (t.outdated and 1 or 0)
    end
  end

  local fix = {} ---@type string[]
  local notes = {} ---@type string[]
  if CHECKS_FAILED[pr.checks or ""] then
    fix[#fix + 1] = "checks failing"
    if #pr.failing > 0 then
      local names = vim.tbl_map(function(c)
        return c.name
      end, pr.failing)
      notes[#notes + 1] = "failing: " .. table.concat(names, ", ")
    end
  end
  if #blockers > 0 then
    fix[#fix + 1] = "changes requested by " .. table.concat(blockers, ", ")
  end
  if unanswered > 0 then
    fix[#fix + 1] = ("%d unanswered thread%s"):format(unanswered, unanswered == 1 and "" or "s")
  end
  if pr.mergeable == "CONFLICTING" then
    fix[#fix + 1] = "merge conflicts"
  end
  if pr.queue and pr.queue.state == "UNMERGEABLE" then
    fix[#fix + 1] = "unmergeable in the merge queue"
  elseif not pr.queue and pr.dequeued and lower(pr.dequeued.by or "") ~= me then
    -- Taking it out myself was deliberate; GitHub taking it out wasn't.
    local why = pr.dequeued.reason ~= "" and (": " .. pr.dequeued.reason:lower()) or ""
    fix[#fix + 1] = "removed from the merge queue" .. why
  end
  local finish = {} ---@type string[]
  if pr.draft then
    finish[#finish + 1] = "draft"
  end
  if loose > 0 then
    finish[#finish + 1] = ("%d thread%s to resolve%s"):format(
      loose,
      loose == 1 and "" or "s",
      outdated > 0 and (" (%d outdated)"):format(outdated) or ""
    )
  end
  -- Review mode is where threads are answered and resolved (nitpick).
  local review = #blockers > 0 or unanswered > 0 or loose > 0

  local function verdict(tier, reasons)
    return { tier = tier, reason = table.concat(reasons, ", "), notes = notes, review = review }
  end

  -- A draft is unfinished whatever else is wrong with it: that's said too,
  -- but it's not a fix to a PR that's meant to be done.
  if pr.draft then
    return verdict(TO_FINISH, vim.list_extend(finish, fix))
  end
  if #fix > 0 then
    return verdict(TO_FIX, vim.list_extend(fix, finish))
  end
  -- Queued (or auto-merging) lands without me: loose ends don't hold it up.
  if pr.queue then
    local at = pr.queue.position and ("#%d in the merge queue"):format(pr.queue.position)
      or "in the merge queue"
    local state = pr.queue.state and (pr.queue.state:lower():gsub("_", " "))
    return verdict(QUEUED, { at, state })
  end
  if pr.auto_merge then
    return verdict(QUEUED, { "auto-merge on" })
  end
  if #finish > 0 then
    return verdict(TO_FINISH, finish)
  end

  local awaiting = M.awaiting_owners(pr, ctx, approvers)
  local approved = #approvers > 0 and #awaiting == 0
  local status = approved and "approved"
    or #approvers > 0 and ("approved, awaiting " .. table.concat(awaiting, ", "))
    or #awaiting > 0 and ("awaiting " .. table.concat(awaiting, ", "))
    or "awaiting review"

  local below = M.below(pr, ctx)
  if #below > 0 then
    return verdict(ON_REVIEWERS, { status, "stacked on " .. table.concat(below, ", ") })
  end
  if not approved then
    return verdict(ON_REVIEWERS, { status })
  end
  local extra = {}
  if CHECKS_PENDING[pr.checks or ""] then
    extra[#extra + 1] = "checks pending"
  end
  if pr.merge_state == "BEHIND" then
    extra[#extra + 1] = "behind " .. pr.base
  end
  return verdict(TO_MERGE, vim.list_extend({ status }, extra))
end

--- Is `thread` a question for me: open, on code that's still there, and
--- someone else has the last word?
---@param thread nitpick.queue.Thread
---@param me string lowercased
---@return boolean
function M.unanswered(thread, me)
  local last = thread.comments[#thread.comments]
  -- A deleted account asks nothing of me.
  return not thread.resolved and not thread.outdated and last ~= nil and last.author ~= nil and lower(last.author) ~= me
end

--- What `pr` is stacked on, as labels: the branch it targets, and the still
--- open PRs its `Depends-On:` lines name (Mergify holds it until they merge).
---@param pr nitpick.queue.PR
---@param ctx nitpick.queue.OutboxCtx
---@return string[]
function M.below(pr, ctx)
  local out = {}
  -- GitHub retargets a stacked PR when the one below merges; until then,
  -- merging it would land it in that branch, not the default one.
  if ctx.default_branch and pr.base ~= ctx.default_branch then
    local n = ctx.heads[pr.base]
    out[1] = n and ("#" .. n) or pr.base
  end
  for _, ref in ipairs(pr.depends_on) do
    local key = M.ref_key(ref)
    if ctx.open_refs[key] then
      local here = lower(ref.owner) == lower(ctx.repo.owner)
        and lower(ref.name) == lower(ctx.repo.name)
      local label = here and ("#" .. ref.number)
        or ("%s/%s#%d"):format(ref.owner, ref.name, ref.number)
      if not vim.tbl_contains(out, label) then
        out[#out + 1] = label
      end
    end
  end
  return out
end

local for_resolver, answered_comments -- defined below their caller

-- Each issue's id, from what it is about: stable while it's the same issue.
local ISSUE_ID = {
  restack = function(base_oid)
    return "restack:" .. base_oid
  end,
  conflict = function(base_oid)
    return "conflict:" .. base_oid
  end,
  check = function(name)
    return "check:" .. name
  end,
  thread = function(thread_id)
    return "thread:" .. thread_id
  end,
  comment = function(comment_id, updated_at)
    return ("comment:%d:%s"):format(comment_id, updated_at)
  end,
}

--- PR-wide issues first, so a restack or conflict is fixed before checks and threads on the old base.
---@param pr nitpick.queue.PR
---@param target nitpick.resolver.PR
---@param me string
---@return nitpick.resolver.Issue[]
function M.issues(pr, target, me)
  local issues = {} ---@type nitpick.resolver.Issue[]
  if pr.restack then
    issues[#issues + 1] = {
      kind = "restack",
      pr = target,
      id = ISSUE_ID.restack(pr.restack.base_oid),
      base_oid = pr.restack.base_oid,
      old_base_oid = pr.restack.old_base_oid,
    }
  end
  -- Against a deleted base there is nothing to resolve: GitHub retargets the PR.
  if pr.mergeable == "CONFLICTING" and pr.base_oid then
    issues[#issues + 1] = { kind = "conflict", pr = target, id = ISSUE_ID.conflict(pr.base_oid) }
  end
  for _, c in ipairs(pr.failing) do
    if CHECKS_FAILED[c.result] then
      issues[#issues + 1] = { kind = "check", pr = target, id = ISSUE_ID.check(c.name), name = c.name, url = c.url }
    end
  end
  for _, t in ipairs(pr.threads) do
    if M.unanswered(t, lower(me)) then
      issues[#issues + 1] = {
        kind = "thread",
        pr = target,
        id = ISSUE_ID.thread(t.id),
        thread_id = t.id,
        path = t.path,
        line = t.line,
        comments = vim.tbl_map(for_resolver, t.comments),
      }
    end
  end
  local top_comments = pr.top_comments or { comments = {} }
  local answered_issues = answered_comments(top_comments.comments, lower(me))
  for i, c in ipairs(top_comments.comments) do
    local id = ISSUE_ID.comment(c.id, c.updated_at)
    -- A deleted account's comment has no one left to answer.
    if c.author and lower(c.author) ~= lower(me) and not c.hidden and not answered_issues[id] then
      issues[#issues + 1] = {
        kind = "comment",
        pr = target,
        id = id,
        pr_node_id = top_comments.pr_node_id,
        -- What came after it, as it may already have been dealt with.
        comments = vim.tbl_map(for_resolver, vim.list_slice(top_comments.comments, i)),
      }
    end
  end
  return issues
end

--- A comment as a resolver reads it.
---@param c { author: string?, body: string }
---@return { author: string, body: string }
function for_resolver(c)
  return { author = c.author or "ghost", body = c.body } -- GitHub's name for a deleted account
end

--- The comment issues I've answered: only my markers count, so no one else can clear a comment.
---@param comments nitpick.queue.TopComment[]
---@param me string lowercased
---@return table<string, true> issue ids
function answered_comments(comments, me)
  local out = {}
  for _, c in ipairs(comments) do
    if c.author and lower(c.author) == me then
      for _, id in ipairs(watch.answers_in(c.body)) do
        out[id] = true
      end
    end
  end
  return out
end

--- A PR merely targeting another branch (a release branch, say) has nothing below it to restack onto.
---@param pr nitpick.queue.PR
---@param heads table<string, integer> head ref -> number, over my open PRs
---@return boolean
function M.stacked(pr, heads)
  return heads[pr.base] ~= nil
end

---@param pr nitpick.queue.PR
---@param ctx { repo: { owner: string, name: string }, heads: table<string, integer>, prs: nitpick.queue.PR[], dir: string } heads: head ref -> number, over my open PRs; prs: my open PRs, `pr` among them
---@return nitpick.resolver.PR
function M.resolver_pr(pr, ctx)
  return {
    owner = ctx.repo.owner,
    repo = ctx.repo.name,
    number = pr.number,
    head_ref = pr.head,
    head_oid = pr.head_oid,
    base_ref = pr.base,
    stacked = M.stacked(pr, ctx.heads),
    stack = vim.tbl_map(function(p)
      return p.head
    end, stack.order(ctx.prs, pr.number).rows),
    dir = ctx.dir,
  }
end

--- `pr` without the issues a resolver judged need no action, to classify it as if they were gone.
---@param pr nitpick.queue.PR
---@param ids table<string, true> issue ids
---@return nitpick.queue.PR
function M.without(pr, ids)
  local out = vim.tbl_extend("force", {}, pr)
  out.failing = vim.tbl_filter(function(c)
    return not ids[ISSUE_ID.check(c.name)]
  end, pr.failing)
  out.threads = vim.tbl_filter(function(t)
    return not ids[ISSUE_ID.thread(t.id)]
  end, pr.threads)
  if pr.base_oid and ids[ISSUE_ID.conflict(pr.base_oid)] then
    out.mergeable = nil
  end
  if CHECKS_FAILED[pr.checks or ""] and #out.failing == 0 then
    out.checks = pr.pending_checks > 0 and "PENDING" or "SUCCESS"
  end
  return out
end

--- A PR with a resolver report goes to fix, whatever else it's waiting on.
---@param outbox nitpick.queue.Item[]
---@param ctx { me: string, repo: { owner: string, name: string }, heads: table<string, integer>, prs: nitpick.queue.PR[], dir: string, classify: fun(pr: nitpick.queue.PR): nitpick.queue.Verdict } dir: the main worktree root; prs: my open PRs, the outbox's among them
function M.watch_outbox(outbox, ctx)
  if not watcher then
    return
  end
  local outbox_issues = {}
  for i, it in ipairs(outbox) do
    local target = M.resolver_pr(it.pr, ctx)
    outbox_issues[i] = { pr = target, issues = M.issues(it.pr, target, ctx.me) }
  end
  watcher.observe(ctx.repo, outbox_issues)
  for i, it in ipairs(outbox) do
    local marks = watcher.marks(outbox_issues[i].pr)
    it.watched = { target = outbox_issues[i].pr, marks = marks, held = watcher.held(outbox_issues[i].pr) }
    local no_action = {}
    for _, m in ipairs(marks) do
      if m.status.state == "no_action" then
        no_action[m.id] = true
      end
    end
    if next(no_action) then
      it.verdict = ctx.classify(M.without(it.pr, no_action))
    end
    local reported = vim.iter(marks):any(function(m)
      return m.status.state == "reported"
    end)
    if reported and it.verdict.tier ~= TO_FIX then
      it.verdict = vim.tbl_extend("force", it.verdict, {
        tier = TO_FIX,
        reason = "a resolver report needs you, " .. it.verdict.reason,
      })
    end
  end
end

--- Verdicts in display order: tier, then newest PR first.
---@param items { pr: nitpick.queue.PR, verdict: nitpick.queue.Verdict }[]
function M.sort(items)
  table.sort(items, function(a, b)
    if a.verdict.tier ~= b.verdict.tier then
      return a.verdict.tier < b.verdict.tier
    end
    return a.pr.number > b.pr.number
  end)
  return items
end

-- Mergify's default queued_label (https://docs.mergify.com/merge-queue/lifecycle/#queue-labels).
local MERGIFY_QUEUED_LABEL = "queued"

-- Checks gating merges on what the PR already shows (reviews, CI), by app then name.
local MERGE_GATES = {
  mergify = { ["Mergify Merge Protections"] = true },
}

local FAILED_RESULTS = {
  FAILURE = true,
  ERROR = true,
  TIMED_OUT = true,
  CANCELLED = true,
  ACTION_REQUIRED = true,
  STARTUP_FAILURE = true,
}

---@param c table a rollup context
local function is_merge_gate(c)
  local suite = type(c.checkSuite) == "table" and c.checkSuite or {}
  local app = type(suite.app) == "table" and suite.app or {}
  return (MERGE_GATES[app.slug] or {})[c.name] == true
end

---@class nitpick.queue.Checks
---@field state string? statusCheckRollup state, merge gates left out
---@field failing nitpick.queue.FailedCheck[]
---@field pending integer checks still running or expected
---@field passed integer checks done without failing (success, neutral, skipped)

--- A statusCheckRollup read with merge gates left out. A gate failing fails
--- the whole rollup, so a failed rollup is re-derived from the rest (callers
--- fetch every context of a failed rollup: with_all_contexts()).
---@param rollup table
---@return nitpick.queue.Checks
function M.checks_of(rollup)
  local contexts = type(rollup.contexts) == "table" and rollup.contexts.nodes or {}
  local out = { failing = {}, pending = 0, passed = 0 }
  local seen = {}
  for _, c in ipairs(contexts) do
    if not is_merge_gate(c) then
      -- CheckRuns carry a status and conclusion, legacy StatusContexts a state.
      local result = c.conclusion or c.state
      local name = c.name or c.context or "?"
      if
        (c.status ~= nil and c.status ~= "COMPLETED")
        or result == "PENDING"
        or result == "EXPECTED"
      then
        out.pending = out.pending + 1
      elseif FAILED_RESULTS[result] then
        -- A name can repeat (one job in several workflows): list it once.
        if not seen[name] then
          seen[name] = true
          out.failing[#out.failing + 1] = { name = name, url = c.detailsUrl or c.targetUrl, result = result }
        end
      elseif result then
        out.passed = out.passed + 1
      end
    end
  end
  out.state = type(rollup.state) == "string" and rollup.state or nil
  if CHECKS_FAILED[out.state or ""] and #out.failing == 0 then
    out.state = out.pending > 0 and "PENDING" or "SUCCESS"
  end
  return out
end

---@class nitpick.queue.Ref a pull request, in any repository
---@field owner string
---@field name string
---@field number integer

-- Mergify's three reference forms; anything else on the line voids it.
local DEPENDS_ON_REFS = {
  function(ref, repo)
    local n = ref:match("^#(%d+)$")
    return n and { owner = repo.owner, name = repo.name, number = tonumber(n) }
  end,
  function(ref)
    local owner, name, n = ref:match("^([%w_.-]+)/([%w_.-]+)#(%d+)$")
    return owner and { owner = owner, name = name, number = tonumber(n) }
  end,
  function(ref)
    local owner, name, n = ref:match("^https?://[^/]+/([^/]+)/([^/]+)/pull/(%d+)/?$")
    return owner and { owner = owner, name = name, number = tonumber(n) }
  end,
}

--- The pull requests a PR body names in Mergify `Depends-On:` lines
--- (https://docs.mergify.com/merge-protections/builtin/#depends-on).
---@param body string?
---@param repo { owner: string, name: string } the PR's own repository, for `#123`
---@return nitpick.queue.Ref[]
function M.depends_on(body, repo)
  local out = {}
  for line in ((body or ""):gsub("\r", "") .. "\n"):gmatch("([^\n]*)\n") do
    if line:lower():match("^%s*depends%-on:") then
      local ref = vim.trim((line:gsub("^%s*[^:]*:", "")))
      for _, parse in ipairs(DEPENDS_ON_REFS) do
        local found = parse(ref, repo)
        if found then
          out[#out + 1] = found
          break
        end
      end
    end
  end
  return out
end

--- The key a ref is looked up by: owner and repo name are case-insensitive.
---@param ref nitpick.queue.Ref
---@return string
function M.ref_key(ref)
  return ("%s/%s#%d"):format(lower(ref.owner), lower(ref.name), ref.number)
end

--- Normalize a search-result PR node from the GraphQL query below.
---@param node table
---@param reviewed_by_me boolean
---@param repo { owner: string, name: string } the repository it's in
---@return nitpick.queue.PR
function M.from_node(node, reviewed_by_me, repo)
  local function nodes(conn)
    return type(conn) == "table" and type(conn.nodes) == "table" and conn.nodes or {}
  end
  local function str(v)
    return type(v) == "string" and v or nil
  end
  local pr = {
    number = node.number,
    title = str(node.title) or "",
    url = str(node.url) or "",
    author = type(node.author) == "table" and str(node.author.login) or "ghost",
    draft = node.isDraft == true,
    head = str(node.headRefName) or "",
    base = str(node.baseRefName) or "",
    head_oid = str(node.headRefOid) or "",
    cross_repo = node.isCrossRepository == true,
    body = str(node.body),
    depends_on = M.depends_on(str(node.body), repo),
    user_requests = {},
    team_requests = {},
    reviews = {},
    activity = {},
    requests = {},
    mark = {},
    files = {},
    changes = {},
    reviewed_by_me = reviewed_by_me,
    failing = {},
    pending_checks = 0,
    threads = {},
    mergeable = str(node.mergeable),
    merge_state = str(node.mergeStateStatus),
    base_oid = type(node.baseRef) == "table" and type(node.baseRef.target) == "table" and str(node.baseRef.target.oid) or nil,
    auto_merge = type(node.autoMergeRequest) == "table",
  }
  if type(node.mergeQueueEntry) == "table" then
    pr.queue = {
      state = str(node.mergeQueueEntry.state),
      position = tonumber(node.mergeQueueEntry.position),
    }
  end
  for _, label in ipairs(nodes(node.labels)) do
    -- Mergify's queue has no mergeQueueEntry, only its label while queued.
    if label.name == MERGIFY_QUEUED_LABEL and not pr.queue then
      pr.queue = {}
    end
  end
  -- timelineItems is filtered to the queue's added/removed events, last one.
  local ev = nodes(node.timelineItems)[1]
  if ev and ev.__typename == "RemovedFromMergeQueueEvent" then
    pr.dequeued = {
      reason = str(ev.reason) or "",
      by = type(ev.actor) == "table" and str(ev.actor.login) or nil,
    }
  end
  local retarget = nodes(node.retargets)[1]
  if retarget and str(retarget.previousRefName) and retarget.currentRefName == pr.base then
    pr.retargeted_from = retarget.previousRefName
  end
  for _, t in ipairs(nodes(node.reviewThreads)) do
    local comments = {}
    for _, c in ipairs(nodes(t.comments)) do
      comments[#comments + 1] = {
        author = type(c.author) == "table" and str(c.author.login) or nil,
        body = str(c.body) or "",
      }
    end
    table.insert(pr.threads, {
      id = t.id,
      resolved = t.isResolved == true,
      outdated = t.isOutdated == true,
      path = str(t.path),
      line = tonumber(t.line),
      comments = comments,
    })
  end
  if type(node.top_comments) == "table" and str(node.id) then
    pr.top_comments = { pr_node_id = node.id, comments = {} }
  end
  for _, c in ipairs(pr.top_comments and nodes(node.top_comments) or {}) do
    if type(c.databaseId) == "number" and str(c.updatedAt) then
      table.insert(pr.top_comments.comments, {
        id = c.databaseId,
        updated_at = c.updatedAt,
        author = type(c.author) == "table" and str(c.author.login) or nil,
        body = str(c.body) or "",
        hidden = c.isMinimized == true,
      })
    end
  end
  local head = nodes(node.commits)[1]
  local rollup = head and type(head.commit) == "table" and head.commit.statusCheckRollup
  if type(rollup) == "table" then
    local checks = M.checks_of(rollup)
    pr.checks, pr.failing, pr.pending_checks = checks.state, checks.failing, checks.pending
  end
  for _, rr in ipairs(nodes(node.reviewRequests)) do
    local who = type(rr.requestedReviewer) == "table" and rr.requestedReviewer or {}
    if str(who.login) then
      table.insert(pr.user_requests, who.login)
    elseif str(who.combinedSlug) then
      table.insert(pr.team_requests, who.combinedSlug)
    end
  end
  for _, r in ipairs(nodes(node.latestOpinionatedReviews)) do
    if type(r.author) == "table" and str(r.author.login) then
      table.insert(pr.reviews, {
        author = r.author.login,
        state = r.state,
        commit = type(r.commit) == "table" and str(r.commit.oid) or nil,
      })
    end
  end
  for _, said in ipairs(vim.list_extend(vim.list_slice(nodes(node.reviews)), nodes(node.comments))) do
    local at = str(said.submittedAt) or str(said.createdAt)
    if type(said.author) == "table" and str(said.author.login) and at then
      table.insert(pr.activity, {
        author = said.author.login,
        at = epoch(at),
        commit = type(said.commit) == "table" and str(said.commit.oid) or nil,
      })
    end
  end
  for _, f in ipairs(nodes(node.files)) do
    table.insert(pr.files, f.path)
    table.insert(pr.changes, {
      path = f.path,
      additions = tonumber(f.additions) or 0,
      deletions = tonumber(f.deletions) or 0,
    })
  end
  for _, ev in ipairs(nodes(node.requests)) do
    local who = type(ev.requestedReviewer) == "table" and ev.requestedReviewer or {}
    local reviewer = str(who.login) or str(who.combinedSlug)
    if reviewer and str(ev.createdAt) then
      table.insert(pr.requests, { reviewer = reviewer, at = epoch(ev.createdAt) })
    end
  end
  return pr
end

--- Lowercased team slugs from an `organization.teams` connection, each team's
--- ancestors included: a child team's members can approve for the parent.
---@param conn table?
---@return table<string, true>
function M.team_set(conn)
  local set = {}
  for _, t in ipairs(type(conn) == "table" and conn.nodes or {}) do
    set[lower(t.combinedSlug)] = true
    for _, a in ipairs(type(t.ancestors) == "table" and t.ancestors.nodes or {}) do
      set[lower(a.combinedSlug)] = true
    end
  end
  return set
end

-- ---------------------------------------------------------------------------
-- GitHub (async; everything below runs inside a coroutine)

--- Run a command without blocking the editor; resume with its result.
---@param cmd string[]
---@param opts table vim.system opts
---@return vim.SystemCompleted
local function run(cmd, opts)
  local co = assert(coroutine.running(), "nitpick.queue: not in a coroutine")
  vim.system(cmd, vim.tbl_extend("force", { text = true }, opts), function(res)
    vim.schedule(function()
      local ok, err = coroutine.resume(co, res)
      if not ok then
        vim.notify("nitpick.queue: " .. tostring(err), vim.log.levels.ERROR)
      end
    end)
  end)
  return coroutine.yield()
end

--- A GraphQL request through gh (its auth, its host). Errors are raised.
---@param query string
---@param variables table?
---@return table data
local function graphql(query, variables)
  local body = vim.json.encode({ query = query, variables = variables or vim.empty_dict() })
  local res = run({ "gh", "api", "graphql", "--input", "-" }, { stdin = body })
  local ok, decoded =
    pcall(vim.json.decode, res.stdout or "", { luanil = { object = true, array = true } })
  if res.code ~= 0 or not ok or type(decoded) ~= "table" or not decoded.data then
    local msg = ok
      and type(decoded) == "table"
      and decoded.errors
      and decoded.errors[1]
      and decoded.errors[1].message
    error(
      msg or vim.trim(res.stderr or "") ~= "" and vim.trim(res.stderr) or "gh api graphql failed",
      0
    )
  end
  return decoded.data
end

local PR_FIELDS = [[
  number title url isDraft body headRefName baseRefName headRefOid isCrossRepository
  author { login }
  reviewRequests(first: 50) {
    nodes { requestedReviewer { ... on User { login } ... on Team { combinedSlug } } }
  }
  latestOpinionatedReviews(first: 100) { nodes { state author { login } commit { oid } } }
  reviews(last: 50) { nodes { submittedAt author { login } commit { oid } } }
  comments(last: 20) { nodes { createdAt author { login } } }
  requests: timelineItems(last: 20, itemTypes: [REVIEW_REQUESTED_EVENT]) {
    nodes { ... on ReviewRequestedEvent { createdAt requestedReviewer { ... on User { login } ... on Team { combinedSlug } } } }
  }
  files(first: 100) { pageInfo { hasNextPage endCursor } nodes { path additions deletions } }
]]

-- My own PRs also need what's holding them up. The rollup state is what
-- classifies, unless it failed: then the contexts say whether anything but a
-- merge gate did, so details() pages past the first 100 only in that case.
local OUTBOX_FIELDS = [[
  mergeable mergeStateStatus
  baseRef { target { oid } }
  autoMergeRequest { enabledAt }
  mergeQueueEntry { state position }
  labels(first: 50) { nodes { name } }
  timelineItems(last: 1, itemTypes: [ADDED_TO_MERGE_QUEUE_EVENT, REMOVED_FROM_MERGE_QUEUE_EVENT]) {
    nodes { __typename ... on RemovedFromMergeQueueEvent { reason actor { login } } }
  }
  retargets: timelineItems(last: 1, itemTypes: [BASE_REF_CHANGED_EVENT]) {
    nodes { ... on BaseRefChangedEvent { previousRefName currentRefName } }
  }
  reviewThreads(first: 100) {
    nodes { id isResolved isOutdated path line comments(last: 50) { nodes { author { login } %s } } }
  }
  commits(last: 1) { nodes { commit { statusCheckRollup { state contexts(first: 100) { %s } } } } }
  %s
]]
-- The top-level comments, and the PR's node id an answer to one is posted on.
local CONVERSATION = [[
  id
  top_comments: comments(last: 50) { nodes { databaseId updatedAt isMinimized author { login } body } }
]]
local CONTEXTS = [[
  pageInfo { hasNextPage endCursor }
  nodes {
    ... on CheckRun { name status conclusion detailsUrl checkSuite { app { slug } } }
    ... on StatusContext { context state targetUrl }
  }
]]

--- What people said only for a resolver: without one the outbox only counts who spoke in threads.
---@param with_bodies boolean
---@return string
function M.outbox_fields(with_bodies)
  return OUTBOX_FIELDS:format(with_bodies and "body" or "", CONTEXTS, with_bodies and CONVERSATION or "")
end

-- Numbers only: the per-PR fields (files above all) make a search page slow,
-- and search pages can only be walked one after another. Details are then
-- fetched by number in parallel batches (details()).
local SEARCH = [[
query($q: String!, $after: String) {
  search(query: $q, type: ISSUE, first: 100, after: $after) {
    pageInfo { hasNextPage endCursor }
    nodes { ... on PullRequest { number } }
  }
}]]

local MORE_FILES = [[
query($owner: String!, $name: String!, $number: Int!, $after: String) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      files(first: 100, after: $after) { pageInfo { hasNextPage endCursor } nodes { path additions deletions } }
    }
  }
}]]

local MORE_CONTEXTS = ([[
query($owner: String!, $name: String!, $number: Int!, $after: String) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      commits(last: 1) { nodes { commit { statusCheckRollup {
        contexts(first: 100, after: $after) { %s }
      } } } }
    }
  }
}]]):format(CONTEXTS)

local TEAMS =
  "teams(first: 100, userLogins: [%s]) { nodes { combinedSlug ancestors(first: 20) { nodes { combinedSlug } } } }"

--- Run thunks concurrently (each in its own coroutine), wait for all of them,
--- and return their results in order. The first error is re-raised.
---@param fns (fun(): any)[]
---@return any[]
local function parallel(fns)
  local co = assert(coroutine.running(), "nitpick.queue: not in a coroutine")
  local results, pending, failed = {}, #fns, nil
  if pending == 0 then
    return results
  end
  for i, fn in ipairs(fns) do
    coroutine.wrap(function()
      local ok, res = pcall(fn)
      if ok then
        results[i] = res
      else
        failed = failed or res
      end
      pending = pending - 1
      if pending == 0 then
        -- Scheduled, not direct: a thunk that never yielded finishes before
        -- this coroutine has yielded below, and can't resume it yet.
        vim.schedule(function()
          local rok, err = coroutine.resume(co)
          if not rok then
            vim.notify("nitpick.queue: " .. tostring(err), vim.log.levels.ERROR)
          end
        end)
      end
    end)()
  end
  coroutine.yield()
  if failed then
    error(failed, 0)
  end
  return results
end

--- Numbers of the open PRs matching a search qualifier.
---@param repo { owner: string, name: string }
---@param qualifier string
---@return integer[]
local function search(repo, qualifier)
  local q = ("repo:%s/%s is:pr is:open %s"):format(repo.owner, repo.name, qualifier)
  local out, after = {}, nil
  repeat
    local page = graphql(SEARCH, { q = q, after = after }).search
    for _, node in ipairs(page.nodes) do
      if node.number then
        out[#out + 1] = node.number
      end
    end
    after = page.pageInfo.endCursor
  until not page.pageInfo.hasNextPage
  return out
end

--- Page in the rest of a failed rollup's contexts on a PR node, in place: only a
--- failed rollup is re-derived from them (checks_of()).
---@param repo { owner: string, name: string }
---@param node table a pullRequest node with `commits(last: 1)` and its rollup
local function with_all_contexts(repo, node)
  local head = node.commits and node.commits.nodes and node.commits.nodes[1]
  local rollup = head and head.commit and head.commit.statusCheckRollup
  local contexts = rollup and CHECKS_FAILED[rollup.state or ""] and rollup.contexts
  while contexts and contexts.pageInfo.hasNextPage do
    local more = graphql(MORE_CONTEXTS, {
      owner = repo.owner,
      name = repo.name,
      number = node.number,
      after = contexts.pageInfo.endCursor,
    }).repository.pullRequest.commits.nodes[1].commit.statusCheckRollup.contexts
    vim.list_extend(contexts.nodes, more.nodes)
    contexts.pageInfo = more.pageInfo
  end
end

--- Full PR nodes for some numbers, in one request, files fully paginated.
---@param repo { owner: string, name: string }
---@param numbers integer[]
---@param extra? string more fields (outbox_fields())
---@return table[] nodes
local function details(repo, numbers, extra)
  local fields = {}
  for i, n in ipairs(numbers) do
    fields[i] = ("p%d: pullRequest(number: %d) { %s %s }"):format(i, n, PR_FIELDS, extra or "")
  end
  local query = ("query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) { %s } }"):format(
    table.concat(fields, "\n")
  )
  local data = graphql(query, { owner = repo.owner, name = repo.name }).repository
  local out = {}
  for i = 1, #numbers do
    local node = data["p" .. i]
    if node then
      local files = node.files
      while files.pageInfo.hasNextPage do
        local more = graphql(MORE_FILES, {
          owner = repo.owner,
          name = repo.name,
          number = node.number,
          after = files.pageInfo.endCursor,
        }).repository.pullRequest.files
        vim.list_extend(files.nodes, more.nodes)
        files.pageInfo = more.pageInfo
      end
      with_all_contexts(repo, node)
      out[#out + 1] = node
    end
  end
  return out
end

--- CODEOWNERS text per base branch, from GitHub (not the local checkout, which
--- may be stale or on another branch). First of .github/, root, docs/ wins.
---@param repo { owner: string, name: string }
---@param bases string[]
---@return table<string, string>
local function codeowners(repo, bases)
  local locations = { ".github/CODEOWNERS", "CODEOWNERS", "docs/CODEOWNERS" }
  local fields, vars, decls = {}, { owner = repo.owner, name = repo.name }, {}
  for bi, base in ipairs(bases) do
    for li, loc in ipairs(locations) do
      local key = ("c%d_%d"):format(bi, li)
      vars[key] = base .. ":" .. loc
      decls[#decls + 1] = ("$%s: String!"):format(key)
      fields[#fields + 1] = ("%s: object(expression: $%s) { ... on Blob { text } }"):format(
        key,
        key
      )
    end
  end
  local query = ("query($owner: String!, $name: String!, %s) { repository(owner: $owner, name: $name) { %s } }"):format(
    table.concat(decls, ", "),
    table.concat(fields, "\n")
  )
  local data = graphql(query, vars).repository
  local out = {}
  for bi, base in ipairs(bases) do
    for li = 1, #locations do
      local blob = data[("c%d_%d"):format(bi, li)]
      if not out[base] and blob and blob.text then
        out[base] = blob.text
      end
    end
  end
  return out
end

--- Team memberships (ancestors included) for each login, in one request.
---@param org string
---@param logins string[]
---@return table<string, table<string, true>> lowercased login -> slugs
local function teams_of(org, logins)
  if #logins == 0 then
    return {}
  end
  local fields, vars, decls = {}, { org = org }, { "$org: String!" }
  for i, login in ipairs(logins) do
    vars["l" .. i] = login
    decls[#decls + 1] = ("$l%d: String!"):format(i)
    fields[#fields + 1] = ("u%d: organization(login: $org) { %s }"):format(
      i,
      TEAMS:format("$l" .. i)
    )
  end
  local query = ("query(%s) { %s }"):format(table.concat(decls, ", "), table.concat(fields, "\n"))
  -- A user-owned repo has no organization (and no teams): not an error here.
  local ok, data = pcall(graphql, query, vars)
  local out = {}
  for i, login in ipairs(logins) do
    out[lower(login)] = ok and data["u" .. i] and M.team_set(data["u" .. i].teams) or {}
  end
  return out
end

local PR_STATE = [[
query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) { pullRequest(number: $number) { state } }
}]]

--- Which of `refs` are open PRs, as ref_key()s. One request each: gh fails a
--- whole request over one unreadable ref (no such PR, no access), which isn't open.
---@param refs nitpick.queue.Ref[]
---@return table<string, true>
local function open_refs(refs)
  local states = parallel(vim.tbl_map(function(ref)
    return function()
      local ok, data = pcall(graphql, PR_STATE, ref)
      return ok
        and data.repository
        and data.repository.pullRequest
        and data.repository.pullRequest.state
    end
  end, refs))
  local out = {}
  for i, ref in ipairs(refs) do
    if states[i] == "OPEN" then
      out[M.ref_key(ref)] = true
    end
  end
  return out
end

--- The rebase a PR needs, from restacks()'s answers for it; nil when none.
---@param base table? a Ref node: target { oid }, compare { behindBy }? (stacked PRs only)
---@param merged table? a PullRequestConnection: nodes { commits { nodes { commit { oid } } } } (retargeted PRs only)
---@param pr_node table? a PullRequest node: commits { nodes { commit { oid } } }, oldest first (retargeted PRs only)
---@return nitpick.queue.Restack?
function M.restack_of(base, merged, pr_node)
  local base_oid = type(base) == "table" and type(base.target) == "table" and base.target.oid
  if type(base_oid) ~= "string" then
    return nil
  end
  local behind = type(base.compare) == "table" and (tonumber(base.compare.behindBy) or 0) > 0
  local function oids(node)
    local nodes = type(node) == "table" and type(node.commits) == "table" and node.commits.nodes or {}
    return vim.tbl_map(function(c)
      return type(c.commit) == "table" and c.commit.oid or false
    end, nodes)
  end
  local merged_oids = {}
  for _, oid in ipairs(oids(type(merged) == "table" and type(merged.nodes) == "table" and merged.nodes[1] or nil)) do
    merged_oids[oid] = true
  end
  -- This PR may have branched off the PR below before its last commits.
  local shared ---@type string?
  for _, oid in ipairs(oids(pr_node)) do
    shared = merged_oids[oid] and oid or shared
  end
  if not (behind or shared) then
    return nil
  end
  return { base_oid = base_oid, old_base_oid = shared }
end

--- Set pr.restack on each of my PRs whose base moved on, in one request.
---@param repo { owner: string, name: string }
---@param prs nitpick.queue.PR[]
---@param heads table<string, integer> head ref -> number, over my open PRs
---@param default_branch string?
local function restacks(repo, prs, heads, default_branch)
  local decls, fields = { "$owner: String!", "$name: String!" }, {}
  local vars = { owner = repo.owner, name = repo.name }
  local asked = {} ---@type integer[]
  for i, pr in ipairs(prs) do
    local stacked = M.stacked(pr, heads)
    local retargeted = pr.retargeted_from ~= nil and pr.retargeted_from ~= default_branch
    -- A fork's head is in another repository.
    if not pr.cross_repo and (stacked or retargeted) then
      asked[#asked + 1] = i
      vars["base_ref" .. i] = "refs/heads/" .. pr.base
      decls[#decls + 1] = ("$base_ref%d: String!"):format(i)
      local compare = ""
      if stacked then
        vars["head_ref" .. i] = pr.head
        decls[#decls + 1] = ("$head_ref%d: String!"):format(i)
        compare = ("compare(headRef: $head_ref%d) { behindBy }"):format(i)
      end
      fields[#fields + 1] = ("base%d: ref(qualifiedName: $base_ref%d) { target { oid } %s }"):format(i, i, compare)
      if retargeted then
        vars["previous_base" .. i] = pr.retargeted_from
        decls[#decls + 1] = ("$previous_base%d: String!"):format(i)
        -- 100 commits each way covers any stack worth restacking automatically.
        fields[#fields + 1] = ("merged%d: pullRequests(headRefName: $previous_base%d, states: [MERGED], last: 1) { nodes { commits(last: 100) { nodes { commit { oid } } } } }"):format(i, i)
        fields[#fields + 1] = ("pr%d: pullRequest(number: %d) { commits(first: 100) { nodes { commit { oid } } } }"):format(i, pr.number)
      end
    end
  end
  if #asked == 0 then
    return
  end
  local query = ("query(%s) { repository(owner: $owner, name: $name) { %s } }"):format(
    table.concat(decls, ", "),
    table.concat(fields, "\n")
  )
  local ok, data = pcall(graphql, query, vars)
  -- A failed restack query mustn't cost the outbox its fetch.
  if not ok then
    return
  end
  for _, i in ipairs(asked) do
    prs[i].restack = M.restack_of(data.repository["base" .. i], data.repository["merged" .. i], data.repository["pr" .. i])
  end
end

--- Excluded teams from the repo's git config (reviewqueue.excludeTeam).
---@param dir string
---@return table<string, true>
local function excluded(dir)
  local res = run({ "git", "config", "--get-all", "reviewqueue.excludeTeam" }, { cwd = dir })
  local set = {}
  for line in (res.stdout or ""):gmatch("[^\n]+") do
    set[lower(vim.trim(line):gsub("^@", ""))] = true
  end
  return set
end


---@param dir string
---@return { owner: string, name: string }
local function repo_of(dir)
  local view = run({ "gh", "repo", "view", "--json", "owner,name" }, { cwd = dir })
  local ok, info = pcall(vim.json.decode, view.stdout or "")
  if view.code ~= 0 or not ok then
    error("not a GitHub repo: " .. vim.trim(view.stderr or ""), 0)
  end
  return { owner = info.owner.login, name = info.name }
end

---@alias nitpick.queue.Item { pr: nitpick.queue.PR, verdict: nitpick.queue.Verdict, watched: nitpick.queue.Watched? }

---@class nitpick.queue.Watched what push and watch made of an outbox PR (watch_outbox())
---@field target nitpick.resolver.PR the PR as its resolver is given it
---@field marks nitpick.watch.Mark[]
---@field held boolean setup's hold kept its issues from the resolver

--- Full PR nodes for `numbers`, fetched in parallel batches of 10.
---@param repo { owner: string, name: string }
---@param numbers integer[]
---@param extra? string
---@return table[]
local function all_details(repo, numbers, extra)
  local batches = {}
  for i = 1, #numbers, 10 do
    local batch = vim.list_slice(numbers, i, i + 9)
    batches[#batches + 1] = function()
      return details(repo, batch, extra)
    end
  end
  local out = {}
  for _, nodes in ipairs(parallel(batches)) do
    vim.list_extend(out, nodes)
  end
  return out
end

--- Both pickers' lists for the repo at `dir`, classified and sorted: the PRs
--- needing my review, and my own open PRs.
---@param dir string
---@return nitpick.queue.Item[] inbox, { owner: string, name: string } repo, nitpick.queue.Item[] outbox
function M.fetch(dir)
  local repo = repo_of(dir)

  -- Drafts and my own PRs never need my review; filtering in the search also
  -- spares paging a big draft's file list.
  local review_q = "draft:false -author:@me "
  local first = parallel({
    function()
      return graphql("{ viewer { login } }").viewer.login
    end,
    function()
      return search(repo, review_q .. "reviewed-by:@me")
    end,
    function()
      return search(repo, review_q .. "review-requested:@me")
    end,
    function()
      return excluded(dir)
    end,
    function()
      return search(repo, "author:@me")
    end,
    function()
      local q =
        "query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) { defaultBranchRef { name } } }"
      local ref = graphql(q, repo).repository.defaultBranchRef
      return ref and ref.name or false
    end,
  })
  local me, reviewed, requested, exclude = first[1], first[2], first[3], first[4]
  local authored, default_branch = first[5], first[6] or nil

  local reviewed_set, numbers = {}, {}
  for _, n in ipairs(reviewed) do
    reviewed_set[n] = true
    numbers[#numbers + 1] = n
  end
  for _, n in ipairs(requested) do
    if not reviewed_set[n] then
      numbers[#numbers + 1] = n
    end
  end

  local fetched = parallel({
    function()
      return all_details(repo, numbers)
    end,
    function()
      return all_details(repo, authored, M.outbox_fields(watcher ~= nil))
    end,
  })
  local prs, my_prs = {}, {}
  for _, node in ipairs(fetched[1]) do
    local pr = M.from_node(node, reviewed_set[node.number] == true, repo)
    pr.mark = M.marks.get(M.ref_key({ owner = repo.owner, name = repo.name, number = pr.number }))
    prs[#prs + 1] = pr
  end
  for _, node in ipairs(fetched[2]) do
    my_prs[#my_prs + 1] = M.from_node(node, false, repo)
  end

  local bases, approvers = {}, { [me] = true }
  for _, list in ipairs({ prs, my_prs }) do
    for _, pr in ipairs(list) do
      bases[pr.base] = true
      for _, r in ipairs(pr.reviews) do
        if r.state == "APPROVED" then
          approvers[r.author] = true
        end
      end
    end
  end
  local refs, seen_refs = {}, {}
  for _, pr in ipairs(my_prs) do
    for _, ref in ipairs(pr.depends_on) do
      if not seen_refs[M.ref_key(ref)] then
        seen_refs[M.ref_key(ref)] = true
        refs[#refs + 1] = ref
      end
    end
  end
  local heads = {}
  for _, pr in ipairs(my_prs) do
    heads[pr.head] = pr.number
  end
  local second = parallel({
    function()
      return next(bases) and codeowners(repo, sorted_keys(bases)) or {}
    end,
    function()
      return teams_of(repo.owner, sorted_keys(approvers))
    end,
    function()
      return open_refs(refs)
    end,
    function()
      -- Only a resolver can restack a PR.
      if watcher then
        restacks(repo, my_prs, heads, default_branch)
      end
    end,
  })
  local owners_text, teams, open = second[1], second[2], second[3]

  local rules = {}
  local function rules_for(base)
    rules[base] = rules[base] or M.parse_codeowners(owners_text[base] or "")
    return rules[base]
  end
  local inbox = {}
  for _, pr in ipairs(prs) do
    local verdict = M.classify_inbox(pr, {
      me = me,
      my_teams = teams[lower(me)] or {},
      exclude = exclude,
      rules = rules_for(pr.base),
      teams_of = teams,
    })
    if verdict then
      inbox[#inbox + 1] = { pr = pr, verdict = verdict }
    end
  end

  local function classify(pr)
    return M.classify_outbox(pr, {
      me = me,
      my_teams = teams[lower(me)] or {},
      exclude = exclude,
      rules = rules_for(pr.base),
      teams_of = teams,
      default_branch = default_branch,
      heads = heads,
      repo = repo,
      open_refs = open,
    })
  end
  local outbox = {}
  for _, pr in ipairs(my_prs) do
    outbox[#outbox + 1] = { pr = pr, verdict = classify(pr) }
  end

  M.watch_outbox(outbox, { me = me, repo = repo, heads = heads, prs = my_prs, dir = dir, classify = classify })

  local listed = {}
  for _, list in ipairs({ inbox, outbox }) do
    for _, it in ipairs(list) do
      listed[#listed + 1] = it.pr
    end
  end
  if annotate then
    annotate(dir, listed)
  end
  return M.sort(inbox), repo, M.sort(outbox)
end

local INBOX_TIERS = {
  [BACK_TO_YOU] = { label = "back to you", hl = "DiagnosticWarn" },
  [NEEDS_YOU] = { label = "needs you", hl = "DiagnosticError" },
  [YOUR_TEAM] = { label = "your team", hl = "Comment" },
  [WAITING] = { label = "waiting", hl = "NonText" },
}
local OUTBOX_TIERS = {
  [TO_FIX] = { label = "to fix", hl = "DiagnosticError" },
  [TO_MERGE] = { label = "to merge", hl = "Added" },
  [TO_FINISH] = { label = "to finish", hl = "DiagnosticWarn" },
  [QUEUED] = { label = "queued", hl = "Special" },
  [ON_REVIEWERS] = { label = "waiting", hl = "Comment" },
}
M.INBOX_TIERS, M.OUTBOX_TIERS = INBOX_TIERS, OUTBOX_TIERS

-- ---------------------------------------------------------------------------
-- Cache: the queue is refreshed in the background (setup()), so a picker
-- opens at once and counts show without a fetch of their own.

---@class nitpick.queue.Entry
---@field inbox nitpick.queue.Item[]? PRs needing my review
---@field outbox nitpick.queue.Item[]? my own open PRs
---@field repo { owner: string, name: string }?
---@field err string? the last fetch failed (not a GitHub repo, gh logged out)
---@field at integer vim.uv.now() of the fetch

--- Repo key -> last fetch. Keyed by the MAIN worktree root, so all
--- of a repo's worktree tabs share one queue.
---@type table<string, nitpick.queue.Entry>
M.cache = {}
local inflight = {} ---@type table<string, fun(entry: nitpick.queue.Entry)[]>
local keys = {} ---@type table<string, string|false>

M.INTERVAL_MS = 5 * 60 * 1000
-- A picker shows the cache as is, and refreshes behind it past this.
M.STALE_MS = 60 * 1000

--- The cache key for the repo containing `dir`, or nil outside a repo.
--- Memoised: a status line asks on every render, and git rev-parse is a process.
---@param dir string
---@return string?
function M.key(dir)
  if keys[dir] == nil then
    keys[dir] = main_root(dir) or false
  end
  return keys[dir] or nil
end

--- The main worktree's root for `dir`, shared by all of a repo's worktrees.
---@param dir string
---@return string?
function main_root(dir)
  local res = vim
    .system({ "git", "rev-parse", "--path-format=absolute", "--git-common-dir" }, { cwd = dir, text = true })
    :wait()
  if res.code ~= 0 then
    return nil
  end
  return (vim.fs.dirname(vim.trim(res.stdout)):gsub("/$", ""))
end

--- Refetch the queue for `dir`'s repo in the background. Concurrent calls
--- share one fetch; `cb` (optional) gets the fresh entry.
---@param dir string
---@param cb? fun(entry: nitpick.queue.Entry)
function M.refresh(dir, cb)
  local key = M.key(dir)
  if not key then
    return
  end
  if inflight[key] then
    table.insert(inflight[key], cb)
    return
  end
  inflight[key] = { cb }
  coroutine.wrap(function()
    local ok, inbox, repo, outbox = pcall(M.fetch, key)
    local entry = ok and { inbox = inbox, outbox = outbox, repo = repo, at = vim.uv.now() }
      or { err = tostring(inbox), at = vim.uv.now() }
    -- A failed refresh keeps the last good list: a blip in the background
    -- shouldn't blank the greeter's count.
    local prev = M.cache[key]
    if not ok and prev and prev.inbox then
      entry = vim.tbl_extend("force", prev, { err = entry.err, at = entry.at })
    end
    M.cache[key] = entry
    local cbs = inflight[key]
    inflight[key] = nil
    for _, f in pairs(cbs) do
      f(entry)
    end
    local function shown(e)
      return e and { e.inbox, e.outbox, e.err }
    end
    if not vim.deep_equal(shown(prev), shown(entry)) then
      -- An event, not a call: whatever shows the queue builds on this module.
      vim.api.nvim_exec_autocmds("User", { pattern = "NitpickQueueChanged" })
    end
  end)()
end

-- This machine's marks on the queue's PRs, and the clock they are made by.
M.marks = require("nitpick.queue_marks").new(vim.fn.stdpath("state") .. "/nitpick/queue_marks.json")
M.now = os.time

--- Mark `pr`, in `dir`'s queue, as replied to at its head without a comment: it
--- waits on its author until they push, reply or ask for me again.
---@param dir string
---@param pr nitpick.queue.PR
function M.mark_replied(dir, pr)
  mark(dir, pr, function(key, inbox, i)
    M.marks.set_replied(key, pr.head_oid, M.now())
    inbox[i].verdict = { tier = WAITING, reason = ("waiting on @%s"):format(lower(pr.author)) }
  end)
end

--- Mute `pr` in `dir`'s queue: it stays out until I'm asked for by name again.
---@param dir string
---@param pr nitpick.queue.PR
function M.mute(dir, pr)
  mark(dir, pr, function(key, inbox, i)
    M.marks.set_muted(key, M.now())
    table.remove(inbox, i)
  end)
end

--- Apply `change` to `pr`'s place in `dir`'s cached queue, as the next fetch
--- would classify it, so the list moves at once rather than at the next fetch.
---@param dir string
---@param pr nitpick.queue.PR
---@param change fun(key: string, inbox: nitpick.queue.Item[], i: integer)
function mark(dir, pr, change)
  local entry = M.cache[M.key(dir) or ""]
  if not (entry and entry.inbox and entry.repo) then
    return
  end
  for i, it in ipairs(entry.inbox) do
    if it.pr.number == pr.number then
      change(M.ref_key({ owner = entry.repo.owner, name = entry.repo.name, number = pr.number }), entry.inbox, i)
      M.sort(entry.inbox)
      vim.api.nvim_exec_autocmds("User", { pattern = "NitpickQueueChanged" })
      return
    end
  end
end

--- Items per tier, or nil when there's no list.
---@param entry nitpick.queue.Entry?
---@param list? "inbox"|"outbox" default "inbox"
---@return integer[]?
function M.counts_of(entry, list)
  list = list or "inbox"
  if not (entry and entry[list]) then
    return nil
  end
  local counts = {}
  for i = 1, #(list == "outbox" and OUTBOX_TIERS or INBOX_TIERS) do
    counts[i] = 0
  end
  for _, it in ipairs(entry[list]) do
    counts[it.verdict.tier] = counts[it.verdict.tier] + 1
  end
  return counts
end

--- The cached counts for `dir`'s repo (see counts_of). A repo nobody has
--- asked about yet gets its first fetch kicked off, so a fresh tab's greeter
--- fills in without waiting for the timer.
---@param dir string
---@param list? "inbox"|"outbox"
---@return integer[]?
function M.counts(dir, list)
  local key = M.key(dir)
  if not key then
    return nil
  end
  if not M.cache[key] then
    M.refresh(dir)
  end
  return M.counts_of(M.cache[key], list)
end

--- Whether a fetch of `dir`'s queue is in flight: before the first lands there
--- is no list yet, which is not the same as an empty one.
---@param dir string
---@return boolean
function M.fetching(dir)
  local key = M.key(dir)
  return key ~= nil and inflight[key] ~= nil
end

--- Refresh every repo with an open workspace tab.
function M.refresh_open()
  local seen = {}
  for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
    local dir = vim.fn.getcwd(-1, vim.api.nvim_tabpage_get_number(tab))
    local key = M.key(dir)
    if key and not seen[key] then
      seen[key] = true
      M.refresh(dir)
    end
  end
end

local timer ---@type uv.uv_timer_t?

-- Where push and watch keeps what became of each issue.
M.WATCH_FILE = vim.fn.stdpath("state") .. "/nitpick/watch.json"

--- After any fetch in flight, which began before the resolution changed the outbox.
---@param dir string
local function refetch(dir)
  if M.fetching(dir) then
    M.refresh(dir, function()
      M.refresh(dir)
    end)
  else
    M.refresh(dir)
  end
end

--- Start the background refresh.
---@param opts? { annotate: fun(dir: string, prs: nitpick.queue.PR[])?, resolver: nitpick.resolver.Resolver?, hold: nitpick.resolver.Hold? }
---   annotate  adds what a caller shows of each listed PR, inside the fetch's coroutine
---   resolver  push and watch: given each issue found on my open PRs (see nitpick.watch)
---   hold      true for a PR whose issues the resolver shouldn't be given for now (one open in a tab, say)
function M.setup(opts)
  opts = opts or {}
  annotate = opts.annotate
  watcher = nil
  if opts.resolver then
    watchers[M.WATCH_FILE] = watchers[M.WATCH_FILE]
      or watch.new({
        resolver = opts.resolver,
        store = require("nitpick.watch_store").new(M.WATCH_FILE),
        github = {
          reply = function(thread_id, body)
            return pr_api.write_comment("reply", thread_id, body)
          end,
          resolve_thread = pr_api.resolve_thread,
          post_on_pr = function(pr_node_id, body)
            return pr_api.write_comment("new", pr_node_id, body)
          end,
        },
        on_change = refetch,
      })
    watcher = watchers[M.WATCH_FILE]
    watcher.set_resolver(opts.resolver)
    watcher.set_hold(opts.hold)
  end
  if timer then
    return
  end
  timer = assert(vim.uv.new_timer())
  timer:start(M.INTERVAL_MS, M.INTERVAL_MS, vim.schedule_wrap(M.refresh_open))
end

return M
