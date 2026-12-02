// ==UserScript==
// @name         nitpick PR colours
// @namespace    https://github.com/RossRKK/nitpick.nvim
// @version      1.0.0
// @description  Draws each PR number on GitHub in the colour nitpick.nvim gives it.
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

// Code, diffs (tables) and text being typed, where "#123" is rarely a PR and pages are largest.
const SKIP = "pre, code, table, textarea, script, style, [contenteditable]";

if (typeof module !== "undefined") {
  module.exports = { colour, matches, spans };
} else {
  watch(document);
}

/** Keeps every PR number in `doc` highlighted in its colour as the page changes. */
function watch(doc) {
  const style = doc.createElement("style");
  style.textContent = PALETTE.map(
    (c, i) => `::highlight(nitpick-pr-${i}) { background-color: ${c}; color: #ffffff; }`,
  ).join("\n");
  doc.head.append(style);

  let queued = false;
  const redraw = () => {
    if (queued) return;
    queued = true;
    requestAnimationFrame(() => {
      queued = false;
      highlight(doc);
    });
  };
  new MutationObserver(redraw).observe(doc.body, { childList: true, subtree: true, characterData: true });
  redraw();
}

/** Replaces the page's highlights with one per palette colour, over every PR number's text. */
async function highlight(doc) {
  const ranges = PALETTE.map(() => []);
  for (const run of runs(doc)) {
    for (const [[i, from], [j, to], number] of spans(run.map((node) => node.data))) {
      const range = doc.createRange();
      range.setStart(run[i], from);
      range.setEnd(run[j], to);
      ranges[PALETTE.indexOf(await colour(number))].push(range);
    }
  }
  ranges.forEach((rs, i) => CSS.highlights.set(`nitpick-pr-${i}`, new Highlight(...rs)));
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

/** The PR numbers in `texts` read as one string, as [[text, start], [text, end], number]. */
function spans(texts) {
  const at = (offset) => {
    let i = 0;
    while (offset > texts[i].length) offset -= texts[i++].length;
    return [i, offset];
  };
  return matches(texts.join("")).map(([from, to, number]) => [at(from), at(to), number]);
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
