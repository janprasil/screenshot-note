import assert from "node:assert/strict";
import test from "node:test";
import { buildArgs, compareVersions, outcomeMessage, parseFolders, supportsCLI } from "./cli.ts";

test("versions", () => {
  assert.ok(compareVersions("4.10.0", "4.9.1") > 0);
  assert.equal(compareVersions("4.10.0-rc.1", "4.10.0"), 0);
  assert.ok(compareVersions("4.9", "4.10.0") < 0);
  assert.equal(supportsCLI("production", "4.9.1"), false);
  assert.equal(supportsCLI("production", undefined), false);
  assert.equal(supportsCLI("production", "4.10.0"), true);
  assert.equal(supportsCLI("local", "4.4.0"), true);
});

test("arguments", () => {
  assert.deepEqual(buildArgs("area", {}), ["--capture"]);
  assert.deepEqual(buildArgs("fullscreen", { folder: "f1", title: "  Bug ", note: " ", saveNow: true }), [
    "--capture",
    "--fullscreen",
    "--folder",
    "f1",
    "--title",
    "Bug",
    "--save-now",
  ]);
  assert.deepEqual(buildArgs("record", { seconds: "10", immediate: true, note: "--title x" }), [
    "--record",
    "--seconds",
    "10",
    "--immediate",
    "--note",
    "--title x",
  ]);
  // Recording-only options never reach a capture.
  assert.deepEqual(buildArgs("area", { seconds: "10", immediate: true }), ["--capture"]);
});

test("folders and outcomes", () => {
  assert.deepEqual(parseFolders('[{"id":"a","name":"Bugs"},{"id":"","name":"x"},{"name":"y"}]'), [
    { id: "a", name: "Bugs" },
  ]);
  assert.deepEqual(parseFolders("{}"), []);
  assert.equal(outcomeMessage(2, "area", false, ""), undefined);
  assert.equal(outcomeMessage(0, "area", true, ""), "Screenshot saved");
  assert.equal(outcomeMessage(69, "area", false, "screenshot-note: Quit and reopen it.\n"), "Quit and reopen it.");
  assert.equal(outcomeMessage(1, "record", false, ""), "Recording failed");
});
