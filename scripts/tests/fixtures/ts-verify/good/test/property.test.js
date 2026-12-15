import assert from "node:assert/strict";
import test from "node:test";
import fc from "fast-check";
import { isPositive } from "../src/index.js";

test("isPositive matches the integer sign", () => {
  fc.assert(
    fc.property(fc.integer(), (value) => {
      assert.equal(isPositive(value), value > 0);
    }),
  );
});
