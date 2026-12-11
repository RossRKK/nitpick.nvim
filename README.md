# nitpick.nvim

Inline GitHub PR review comments inside Neovim. Leave line comments and drafts on
the buffer as you read, see which files carry comments via a [neo-tree][] marker,
and submit the batch as a PR review. Comment positions survive local edits (they
remap across the diff), and comment-to-comment navigation moves you through the
thread.

Pairs with [triage.nvim][] (per-file review status), but stands alone.

## Requirements

- Neovim 0.10+
- [neo-tree.nvim][] — the "has comments" file marker
- **[GitHub CLI (`gh`)][gh]**, authenticated (`gh auth login`) — nitpick shells
  out to `gh` to read a PR's comments and submit the review. Without it on your
  `PATH` the GitHub-backed commands are inert.

## Install

[lazy.nvim][]:

```lua
{
  "RossRKK/nitpick.nvim",
  dependencies = { "nvim-neo-tree/neo-tree.nvim" },
  config = function()
    require("nitpick").setup({})
  end,
}
```

## Setup

`require("nitpick").setup(opts)` accepts:

| Key       | Type       | Description                                                        |
| --------- | ---------- | ----------------------------------------------------------------- |
| `verdict` | `fun()`    | Called to infer the review verdict on submit. Wire triage's `verdict` here. `<C-e>` in the submit box overrides it. |

The neo-tree "has comments" marker is registered as the `nitpick_marker`
component (`require("nitpick.adapter").marker_component`); add it to your
neo-tree filesystem renderers. See the source for the full command/keymap
surface.

## Wiring with triage.nvim

The two are designed to run as one review mode: a single toggle shows/hides
both (nitpick shows your drafts; other people's PR comments are opt-in with
`<leader>rh`), and nitpick submits under triage's verdict. Wire them in one
lazy spec — triage's `on_toggle` reveals nitpick, and nitpick's `verdict`
borrows triage's:

```lua
{
  {
    "RossRKK/triage.nvim",
    dependencies = { "nvim-neo-tree/neo-tree.nvim", "lewis6991/gitsigns.nvim" },
    config = function()
      require("triage").setup({
        -- Toggling review mode reveals/hides nitpick's comments too.
        on_toggle = function(on)
          require("nitpick").set_shown(on)
        end,
      })
    end,
  },
  {
    "RossRKK/nitpick.nvim",
    dependencies = { "RossRKK/triage.nvim", "nvim-neo-tree/neo-tree.nvim" },
    config = function()
      -- nitpick submits its batch under triage's rolled-up verdict.
      require("nitpick").setup({ verdict = require("triage").verdict })
    end,
  },
}
```

Standalone (no triage), `setup({})` is enough — comments and drafts work on their
own; only the shared toggle and verdict come from triage.

## PR buffer

`:NitpickPr [number]` opens a PR (default: the current branch's) as a buffer
named `nitpick://pr/<owner>/<repo>/<number>`. It opens on the stack the PR is
in: open PRs chained through their base branches, top first, over the branch
the bottom one merges into (a PR on its own is a stack of one), each row its
number, title, review decision and checks. The PR's own row holds its title,
edited in place like the description below the rule; `:w` or `<C-s>` saves
them, and refuses if GitHub's copy of an edited field changed since the buffer
loaded. `<CR>` on another row opens that PR (`setup({ on_stack_select })`
replaces this), `gx` opens it in the browser. Under the stack, the header shows
the state, author, reviewers (as GitHub's Reviewers panel lists them, code
owners shielded), merge state and checks, each failed or running check on its
own row: `gd` there opens it. `setup({ pr_header = function(pr) ... end })`
adds your own labelled rows under the state (`{ label = "Size", chunks = {
{ text, hl }, ... } }`), asked on every render;
`require("nitpick.pr_buffer").redraw(buf)` shows new ones without a fetch.

Under the description, the conversation: comments on the PR, reviews' summaries
and threads on the code (file and line, then the end of the diff hunk), the
newest activity first. Each thread is a fold, open while it is unresolved and
closed once resolved, kept as you leave it across a reload; threads only bots
wrote are hidden (`setup({ show_bots = { "login" } })`
keeps a bot's). Your own comments edit in place like the description, saved by
the same `:w`. `<leader>ra` on a thread replies (in the thread for one on the
code, else as a comment on the PR to its author), `<leader>rc` comments on the
PR, both in the compose box.

## Inbox and outbox

`require("nitpick.queue")` lists a repo's open PRs that actually need your
review (the inbox), worked out from the PR's files, `CODEOWNERS` and the approvals so far
rather than GitHub's review requests, and your own open PRs by what they are
waiting on (the outbox). Back-to-you PRs come first. A PR you only commented on waits at
the bottom until its author pushes, replies or asks for you by name again
(Gerrit's attention set). `setup({ annotate })` starts a background refresh
every five minutes for every tab's repo; `annotate(dir, prs)`, if given, adds
what you show of each listed PR, inside the fetch's coroutine. `counts(dir)`
and `cache[key(dir)]` read the last fetch, and `User NitpickQueueChanged`
fires when the counts change. A team listed in the repo's
`git config --add reviewqueue.excludeTeam org/team` counts only when you are
requested by name.

`mark_replied(dir, pr)` treats a PR as if you had commented at its head, so it
waits on its author. `mute(dir, pr)` drops it from the inbox until you are
next asked for by name. Both are kept on this machine, in
`stdpath("state")/nitpick/queue_marks.json`.

`require("nitpick.queue_buffer").buffer(dir)` gives a read-only markdown buffer
of the repo's inbox and outbox, `nitpick://queue<repo root>`: a `#` heading per list with
its counts by tier, a `##` per tier, and a `###` per PR (its number and title)
with its author and reason under it. Your team's PRs are only counted, so what
is on you stays near the top. It is redrawn as the queue changes and never
wraps. `<CR>` on any of a PR's lines hands it to `setup({ open })` (default:
open it in the browser), `gx` opens it in the browser, and `<M-c>`/`<M-x>` mark
one of the inbox's PRs as replied or mute it. `setup({ details })` adds
your own lines under each PR, such as its diff size. `attach(buf, dir)` makes
any buffer show the queue, and `detach(buf)` hands it back.

Each PR's number is drawn bold white on one of 16 colours picked by a hash of it, here and in the PR buffer's stack, where it is a pill between Nerd Font half-circle caps (`require("nitpick.pr_colour").pill(number)` for your own views' virt_text, `.hl(number)` for text; `NitpickPrBanner1`..`16` and their caps `NitpickPrCap1`..`16`: Claude Code's session colours and Tailwind's 600 shades between them; set your own groups to change them), so neighbouring PRs stand apart.

### Push and watch

`require("nitpick.queue").setup({ resolver })` hands what's wrong with your
open PRs to `resolver(issue, done)`, which fixes it and pushes, or writes a
report for the next agent. Without a resolver none of this runs. Each fetch
finds, per PR:

| `kind`     | `id`                     | When                                                                  |
| ---------- | ------------------------ | --------------------------------------------------------------------- |
| `restack`  | `restack:<base_oid>`     | a PR stacked on another of yours lacks commits of its base, or a PR retargeted after the PR below it merged still carries that PR's commits (`base_oid`, and then `old_base_oid`, the newest of them it carries) |
| `conflict` | `conflict:<base tip oid>` | GitHub reports it as conflicting                                     |
| `check`    | `check:<name>`           | a check failed on the head (not cancelled, timed out or running)      |
| `thread`   | `thread:<thread id>`     | an unresolved thread on current code where someone else has the last word (`thread_id`, `path`, `line`, `comments`) |
| `comment`  | `comment:<databaseId>:<updatedAt>` | a top-level comment someone else wrote, not hidden, that no comment of yours answers (`pr_node_id`, the PR's node id, and `comments`: it, then the ones after it) |

Each issue carries `pr` (owner, repo, number, head and base refs, the head it
was seen on, whether it is stacked, `stack_branches`: the head branch of each of your
open PRs in its stack, top first, and the repo's main worktree root).
`done` takes `{ kind = "fixed", sha, reply? }` (a thread or comment needs
`reply`: nitpick posts it on a thread before resolving it, and on the PR for a
comment), `{ kind = "reported", report }` or
`{ kind = "failed", error }` or `{ kind = "no_action", reason }`, exactly once;
the types are in `lua/nitpick/watch.lua`. `no_action` is for an issue nothing
should change, such as a broken review bot or a stale conflict: it stops the
issue putting the PR in to fix, isn't reported or handed off, and holds for the
head it was judged on; on a new head the issue goes to the resolver again, not
counted as an attempt. A thread judged so is neither replied to nor resolved.
A comment judged so holds until it's edited, as a new head doesn't change what
it says: so a bot's status comment or Mergify's queue box costs a run per edit.

Top-level comments have no threads or resolved state, so a comment of yours
answers one by ending with `<!-- nitpick:answers <issue id> -->`
(`watch.answering(id)`), hidden when rendered. It names the comment's edit, so
editing an answered comment raises it again. nitpick ends a fixed comment's
reply with it; a person or agent answering one by hand adds it to clear the
comment.

One issue per PR runs at a time, the rest queued. Each issue goes detected,
resolving, then fixed, reported or failed, kept in
`stdpath("state")/nitpick/watch.json` so a restart neither re-runs nor
forgets one. An issue gets one automatic attempt per PR: if it comes back
after a fix, on a later head, it is reported with a note rather than handed
over again, and a reported issue stays so until it goes away. A restack or
conflict against a base that has since moved is a new issue.

`setup({ hold = function(pr) end })`, given the same `pr` as an issue, keeps a
PR's issues from the resolver while it returns true (a PR open in a tab, say):
they are still found and shown, a run already going finishes, and the first
fetch after it returns false hands them over. A hold that raises holds.

In the queue buffer each outbox PR counts its issues as queued (or held),
resolving, auto-fixed, no action, reported and resolver failed, and one with a
report is to fix.
`<M-r>` reads a PR's reports, resolver errors and no-action reasons in a float (`q` or `<Esc>` closes it), and `<M-a>`,
on the PR or in that float, hands them to
`require("nitpick.queue_buffer").setup({ hand_off = function(pr, reports) end })`,
each report `{ issue, report }`, to start an agent on them.

## On GitHub

[`userscript/nitpick-pr-colour.user.js`][userscript] draws each PR number on
github.com (`#123`, and the number in a `…/pull/123` URL) as a pill in the
colour nitpick gives it, bold white on the colour, outside code, diffs and
tables. A `#123` outside a link opens its PR. Install it in [Tampermonkey][]
from its raw URL; it updates from `main`. It only adds nodes of its own beside
the text React manages, and takes them away when React rewrites that text.

## Tests

```bash
nix develop -c make test   # or: nix flake check
```

Headless plenary/busted, with nvim, plenary, git and jj from the flake; covers the tree-decorator set (which paths light up once
comments and drafts are folded together), the line remap across edits,
comment navigation, the inbox's CODEOWNERS matching and tiers, push and watch's issues, states and loop guard
through a stand-in resolver, and the PR buffer: GitHub's reply read from recorded
fixtures (`tests/fixtures`), its header, and saving through a stand-in client.

[neo-tree]: https://github.com/nvim-neo-tree/neo-tree.nvim
[triage.nvim]: https://github.com/RossRKK/triage.nvim
[lazy.nvim]: https://github.com/folke/lazy.nvim
[gh]: https://cli.github.com/
[userscript]: https://raw.githubusercontent.com/RossRKK/nitpick.nvim/main/userscript/nitpick-pr-colour.user.js
[Tampermonkey]: https://www.tampermonkey.net/
