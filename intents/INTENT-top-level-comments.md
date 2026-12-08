### Top-level comments for the resolver

This intent is NON-EXHAUSTIVE.

Goal:

There is a bug in the auto resolver. There is a PR it resolved but the claude review bot has since commented. We need it to re-resolve the nits in that review.

Let's have the resolver fix them.

Context:

Blankly treating checkboxes as nits is going to be a problem for free form comments that humans write and for the mergify bot.

This is true for the claude bot. But I think a more general solution would be better. We could have an agent triage top level comments.

I'm torn between special casing the review bot and having a general solution where an agent reads [the] comments

Requirements:

- [Each top-level comment from someone other than me becomes one issue, sent to the resolver whole, the same way a thread is; the resolver's fixer is the triage: fixed, no action needed, or needs a person.]
- [No special case for the review bot by its login.]
- [A fixed comment gets a `claude 🤖` reply, a new top-level comment ending in a hidden `<!-- nitpick:answers <id> -->` marker; a comment counts as handled once a later comment of mine carries its marker.] Yeah I think that works
- [A sticky comment edited in place is a new issue: its id includes `updatedAt`.]
- [A comment with several nits is one issue.]
- (Defer) [Turning nits into structured comments, and] automatically ticking those boxes.

[] and … indicate claude edits
