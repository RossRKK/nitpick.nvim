// Prints the userscript's answer as JSON, for pr_colour_spec to check against the Lua:
//   node tests/userscript.js colour <number>...   the colour of each number
//   node tests/userscript.js matches <text>       the PR numbers in text
//   node tests/userscript.js spans <text>...      the PR numbers across texts read as one

const { colour, matches, spans } = require("../userscript/nitpick-pr-colour.user.js");

async function main([command, ...args]) {
  const answer = {
    colour: () => Promise.all(args.map((n) => colour(Number(n)))),
    matches: () => matches(args[0]),
    spans: () => spans(args),
  }[command];
  if (!answer) throw new Error(`unknown command: ${command}`);
  console.log(JSON.stringify(await answer()));
}

main(process.argv.slice(2)).catch((err) => {
  console.error(err.message);
  process.exit(1);
});
