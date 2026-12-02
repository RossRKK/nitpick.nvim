// ==UserScript==
// @name         nitpick PR colours
// @namespace    https://github.com/RossRKK/nitpick.nvim
// @version      1.1.0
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

if (typeof module !== "undefined") {
  module.exports = { colour, matches, pieces, whole };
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
 * itself, and a number inside longer text is split out of its text node into a pill of ours.
 * React keeps its own text nodes where they are, so it never trips over a moved node; when it
 * rewrites one we split, the pieces we added are taken away and the new text is drawn again.
 */
async function draw(doc, page) {
  for (const split of page.splits) {
    if (!split.node.isConnected || split.node.data !== split.prefix) {
      split.added.forEach((n) => n.remove());
      page.splits.delete(split);
    }
  }

  const marks = new Map();
  const splits = [];
  for (const node of texts(doc)) {
    // Only a "#", digits or both can be part of an element that is wholly a PR number.
    const number = PART.test(node.data) ? whole(node.parentElement.textContent) : undefined;
    if (number !== undefined) marks.set(node.parentElement, number);
    else if (matches(node.data).length) splits.push({ node, data: node.data });
  }

  const index = async (number) => PALETTE.indexOf(await colour(number));
  const repo = doc.querySelector('meta[name="octolytics-dimension-repository_nwo"]')?.content;
  const href = (number) => repo && `/${repo}/issues/${number}`;

  const colours = new Map(await Promise.all([...marks].map(async ([el, n]) => [el, await index(n)])));
  for (const el of page.marked) if (!marks.has(el)) unmark(el);
  for (const [el, number] of marks) mark(el, colours.get(el), linked(el) ? undefined : href(number));
  page.marked = new Set(marks.keys());

  for (const { node, data } of splits) {
    const parts = await Promise.all(
      pieces(data).map(async (p) => (typeof p === "string" ? p : { ...p, colour: await index(p.number) })),
    );
    // The page may have changed while the colours were worked out; the next draw sees it.
    if (!node.isConnected || node.data !== data) continue;
    const inLink = linked(node.parentElement);
    const [prefix, ...rest] = parts;
    const added = rest.map((p) =>
      typeof p === "string" ? doc.createTextNode(p) : pill(doc, p, inLink || !p.text.startsWith("#") ? undefined : href(p.number)),
    );
    node.after(...added);
    node.data = prefix;
    page.splits.add({ node, prefix, added });
  }
}

/** `doc`'s text nodes outside SKIP. */
function* texts(doc) {
  const walker = doc.createTreeWalker(doc.body, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT, {
    acceptNode: (node) =>
      node.nodeType === Node.ELEMENT_NODE
        ? node.matches(SKIP)
          ? NodeFilter.FILTER_REJECT
          : NodeFilter.FILTER_SKIP
        : NodeFilter.FILTER_ACCEPT,
  });
  for (let node = walker.nextNode(); node; node = walker.nextNode()) yield node;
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
