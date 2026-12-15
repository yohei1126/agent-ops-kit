import { readdirSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";

const roots = ["src", "test", "scripts"];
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
  const text = readFileSync(path, "utf8");
  if (!text.endsWith("\n")) failures.push(`${path}: missing final newline`);
  if (/\r/.test(text)) failures.push(`${path}: carriage return`);
  text.split("\n").forEach((line, index) => {
    if (/[ \t]+$/.test(line)) failures.push(`${path}:${index + 1}: trailing whitespace`);
  });
}

for (const root of roots) walk(root);
if (failures.length > 0) {
  console.error(failures.join("\n"));
  process.exit(1);
}
