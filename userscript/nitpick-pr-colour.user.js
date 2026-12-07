// ==UserScript==
// @name         nitpick PR colours
// @namespace    https://github.com/RossRKK/nitpick.nvim
// @version      1.2.2
// @description  Draws each PR number on GitHub as a pill in the colour nitpick.nvim gives it.
// @match        https://github.com/*
// @grant        none
// @run-at       document-idle
// @updateURL    https://raw.githubusercontent.com/RossRKK/nitpick.nvim/main/userscript/nitpick-pr-colour.user.js
// @downloadURL  https://raw.githubusercontent.com/RossRKK/nitpick.nvim/main/userscript/nitpick-pr-colour.user.js
// ==/UserScript==

// lua/nitpick/pr_colour.lua's palette, in its order: tests/pr_colour_spec.lua checks they match.
const PALETTE = [
  "#dc2626",
  "#6a9bcc",
  "#16a34a",
  "#ca8a04",
  "#827dbd",
  "#0891b2",
  "#c46686",
  "#d97757",
  "#65a30d",
  "#059669",
  "#0d9488",
  "#0284c7",
  "#4f46e5",
  "#7c3aed",
  "#c026d3",
  "#e11d48",
];

// The config's pr_numbers forms: "#123" (not an HTML entity's "&#123") and a PR URL's number.
const FORMS = [/(?<!&)#([1-9]\d{0,5})(?!\w)/g, /(?<=\/pull\/)([1-9]\d{0,5})(?!\w)/g];

// A text node that could be all or part of React's "#{number}".
const PART = /^\s*#?\d*\s*$/;

// Code, diffs (tables) and text being typed, where "#123" is rarely a PR and pages are largest; and our own pills.
const SKIP = "pre, code, table, textarea, script, style, [contenteditable], [data-nitpick-pill]";

// Rendered markdown, which React inserts as HTML and never reads back: elsewhere React's code may hold offsets into its texts, which a split breaks.
const SPLITTABLE = ".markdown-body";

if (typeof module !== "undefined") {
  module.exports = { colour, drawing, matches, plan, whole };
} else {
  watch(document);
}

/** Keeps every PR number in `doc` drawn as a pill in its colour as the page changes. */
function watch(doc) {
  const style = doc.createElement("style");
  style.textContent = [
    "[data-nitpick-pr] { border-radius: 2em; padding: 0 0.5em; font-weight: 600; color: #ffffff !important; text-decoration: none !important; }",
    // An inline-block stops the underline of a link around the pill reaching its text.
    "[data-nitpick-pill] { display: inline-block; }",
    "[data-nitpick-href] { cursor: pointer; }",
    ...PALETTE.map((c, i) => `[data-nitpick-pr="${i}"] { background-color: ${c} !important; }`),
  ].join("\n");
  doc.head.append(style);
  doc.addEventListener("click", follow);

  const page = { splits: new Set(), marked: new Set() };
  let queued = false;
  let drawing = Promise.resolve();
  const redraw = () => {
    if (queued) return;
    queued = true;
    requestAnimationFrame(() => {
      queued = false;
      drawing = drawing.then(() => draw(doc, page));
    });
  };
  new MutationObserver(redraw).observe(doc.body, { childList: true, subtree: true, characterData: true });
  redraw();
}

/** Opens the PR of a pill that isn't inside a link of GitHub's own. */
function follow(event) {
  const href = event.target.closest?.("[data-nitpick-href]")?.dataset.nitpickHref;
  if (!href) return;
  if (event.ctrlKey || event.metaKey) window.open(href, "_blank");
  else location.assign(href);
}

/**
 * Draws every PR number in `doc` as a pill: an element whose whole text is the number is styled
 * itself, and a number inside longer text of SPLITTABLE is moved out of its text nodes into a pill
 * of ours after them. The nodes keep their place, emptied where need be, so nothing trips over a
 * moved node; when one is rewritten, the rest get their text back, ours go, and it's drawn again.
 */
async function draw(doc, page) {
  for (const split of page.splits) {
    if (split.touched.some(({ node, now }) => !node.isConnected || node.data !== now)) {
      for (const { node, was, now } of split.touched) if (node.data === now) node.data = was;
      split.added.forEach((n) => n.remove());
      page.splits.delete(split);
    }
  }

  const marks = new Map();
  const splits = [];
  for (const run of runs(doc)) {
    const datas = run.map((node) => node.data);
    const parent = run[0].parentElement;
    const how = drawing(datas, () => parent.textContent, Boolean(parent.closest(SPLITTABLE)));
    if (how?.kind === "mark") marks.set(parent, how.number);
    else if (how?.kind === "split") splits.push({ run, datas });
  }

  const index = async (number) => PALETTE.indexOf(await colour(number));
  const repo = doc.querySelector('meta[name="octolytics-dimension-repository_nwo"]')?.content;
  const href = (number) => repo && `/${repo}/issues/${number}`;

  const colours = new Map(await Promise.all([...marks].map(async ([el, n]) => [el, await index(n)])));
  for (const el of page.marked) if (!marks.has(el)) unmark(el);
  for (const [el, number] of marks) mark(el, colours.get(el), linked(el) ? undefined : href(number));
  page.marked = new Set(marks.keys());

  for (const { run, datas } of splits) {
    const { kept, added } = plan(datas);
    const parts = await Promise.all(
      added.map(async (p) => (typeof p === "string" ? p : { ...p, colour: await index(p.number) })),
    );
    // The page may have changed while the colours were worked out; the next draw sees it.
    if (run.some((node, i) => !node.isConnected || node.data !== datas[i])) continue;
    const inLink = linked(run[0].parentElement);
    const nodes = parts.map((p) =>
      typeof p === "string" ? doc.createTextNode(p) : pill(doc, p, inLink || !p.text.startsWith("#") ? undefined : href(p.number)),
    );
    run[run.length - 1].after(...nodes);
    const touched = run.map((node, i) => ({ node, was: datas[i], now: kept[i] })).filter(({ was, now }) => was !== now);
    for (const { node, now } of touched) node.data = now;
    page.splits.add({ touched, added: nodes });
  }
}

/** `doc`'s text outside SKIP as runs of sibling text nodes, which React splits "#{number}" into. */
function* runs(doc) {
  const walker = doc.createTreeWalker(doc.body, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT, {
    acceptNode: (node) =>
      node.nodeType === Node.ELEMENT_NODE
        ? node.matches(SKIP)
          ? NodeFilter.FILTER_REJECT
          : NodeFilter.FILTER_SKIP
        : NodeFilter.FILTER_ACCEPT,
  });
  let run = [];
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    if (run.length && !follows(node, run[run.length - 1])) {
      yield run;
      run = [];
    }
    run.push(node);
  }
  if (run.length) yield run;
}

/** Whether text node `node` comes straight after `prev`, past only comments (React's "<!-- -->"). */
function follows(node, prev) {
  let sibling = node.previousSibling;
  while (sibling && sibling.nodeType === Node.COMMENT_NODE) sibling = sibling.previousSibling;
  return sibling === prev;
}

/** A pill of ours for PR number `part`, a link to `href` when there is one. */
function pill(doc, part, href) {
  const el = doc.createElement(href ? "a" : "span");
  if (href) el.href = href;
  el.dataset.nitpickPill = "";
  el.dataset.nitpickPr = part.colour;
  el.textContent = part.text;
  return el;
}

/** Styles GitHub's element `el` as a pill, opened by `follow` when `href` is given. */
function mark(el, colour, href) {
  el.dataset.nitpickPr = colour;
  if (href) el.dataset.nitpickHref = href;
  else delete el.dataset.nitpickHref;
}

function unmark(el) {
  delete el.dataset.nitpickPr;
  delete el.dataset.nitpickHref;
}

/** Whether `el` is in, or holds, a link already. */
function linked(el) {
  return Boolean(el.closest("a") || el.querySelector("a"));
}

/**
 * How to draw a run of sibling texts `datas`: { kind: "mark", number } when its element, whose text
 * `elementText` gives, is wholly a PR number; { kind: "split" } when it holds one and `splittable`.
 */
function drawing(datas, elementText, splittable) {
  const text = datas.join("");
  // Only a "#", digits or both can be part of an element that is wholly a PR number.
  const number = PART.test(text) ? whole(elementText()) : undefined;
  if (number !== undefined) return { kind: "mark", number };
  if (splittable && matches(text).length) return { kind: "split" };
  return undefined;
}

/**
 * How to draw a run of sibling texts `datas`, read as one, with its PR numbers as pills: the text
 * each node keeps (what comes before the first number), and the pieces to add after the last node.
 */
function plan(datas) {
  const [before, ...added] = pieces(datas.join(""));
  let at = 0;
  const kept = datas.map((data) => {
    const keep = data.slice(0, Math.max(0, before.length - at));
    at += data.length;
    return keep;
  });
  return { kept, added: added.filter((p) => p !== "") };
}

/** `text` split around its PR numbers: strings alternating with { number, text }, a string first and last. */
function pieces(text) {
  const out = [];
  let at = 0;
  for (const [from, to, number] of matches(text)) {
    out.push(text.slice(at, from), { number, text: text.slice(from, to) });
    at = to;
  }
  out.push(text.slice(at));
  return out;
}

/** The PR number that is the whole of `text` but for spaces, as React writes a PR's "#{number}". */
function whole(text) {
  if (text.length > 24) return undefined;
  const trimmed = text.trim();
  const found = matches(trimmed);
  return found.length === 1 && found[0][0] === 0 && found[0][1] === trimmed.length ? found[0][2] : undefined;
}

/** The PR numbers in `text`, in order, as [start, end, number]: the same rules as the config's pr_numbers. */
function matches(text) {
  const out = [];
  for (const form of FORMS) {
    for (const m of text.matchAll(form)) out.push([m.index, m.index + m[0].length, Number(m[1])]);
  }
  return out.sort((a, b) => a[0] - b[0]);
}

const colours = new Map();

/** PR `number`'s colour: as pr_colour.hl, the first 8 hex digits of its decimal's SHA-256, mod the palette. */
function colour(number) {
  if (!colours.has(number)) {
    const bytes = new TextEncoder().encode(String(number));
    colours.set(
      number,
      crypto.subtle.digest("SHA-256", bytes).then((d) => PALETTE[new DataView(d).getUint32(0) % PALETTE.length]),
    );
  }
  return colours.get(number);
}
