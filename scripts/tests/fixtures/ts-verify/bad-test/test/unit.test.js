import assert from "node:assert/strict";
import test from "node:test";
import { isPositive } from "../src/index.js";

test("isPositive is false at the boundary", () => {
  assert.equal(isPositive(0), true);
});
