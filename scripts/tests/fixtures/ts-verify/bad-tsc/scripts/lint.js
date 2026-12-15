import { readdirSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";

const roots = ["src", "test"];
/** @type {string[]} */
const failures = [];

/** @param {string} dir Directory to scan. */
function walk(dir) {
  for (const entry of readdirSync(dir)) {
    const path = join(dir, entry);
    if (statSync(path).isDirectory()) {
      walk(path);
    } else if (path.endsWith(".js")) {
      check(path);
    }
  }
}

/** @param {string} path File to check. */
function check(path) {
  const lines = readFileSync(path, "utf8").split("\n");
  lines.forEach((line, index) => {
    if (line.includes("\t")) failures.push(`${path}:${index + 1}: tab indentation`);
    if (/[^=]==[^=]/.test(line) || /[^=!]!=[^=]/.test(line)) {
      failures.push(`${path}:${index + 1}: use strict equality`);
    }
  });
}

for (const root of roots) walk(root);
if (failures.length > 0) {
  console.error(failures.join("\n"));
  process.exit(1);
}
