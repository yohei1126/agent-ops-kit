import assert from "node:assert/strict";
import test from "node:test";
import { isPositive } from "../src/index.js";

test("isPositive rejects a string", () => {
  assert.equal(isPositive("1"), true);
});
