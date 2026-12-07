// Prints the userscript's answer as JSON, for pr_colour_spec to check against the Lua:
//   node tests/userscript.js colour <number>...   the colour of each number
//   node tests/userscript.js drawing <splittable> <element text> <text>...   how to draw texts in an element
//   node tests/userscript.js matches <text>       the PR numbers in text
//   node tests/userscript.js plan <text>...       how to draw texts read as one with pills
//   node tests/userscript.js whole <text>...      the PR number that is the whole of each text, or null

const { colour, drawing, matches, plan, whole } = require("../userscript/nitpick-pr-colour.user.js");

async function main([command, ...args]) {
  const answer = {
    colour: () => Promise.all(args.map((n) => colour(Number(n)))),
    drawing: () => drawing(args.slice(2), () => args[1], args[0] === "true") ?? null,
    matches: () => matches(args[0]),
    plan: () => plan(args),
    whole: () => args.map((t) => whole(t) ?? null),
  }[command];
  if (!answer) throw new Error(`unknown command: ${command}`);
  console.log(JSON.stringify(await answer()));
}

main(process.argv.slice(2)).catch((err) => {
  console.error(err.message);
  process.exit(1);
});
