// The timeline's APPLY row shows the complainant whenever someone else recorded
// the filing: the chatbot's service account, the citizen portal's adapter, or a
// reception officer filing on a citizen's behalf.
// Run from digit-ui-esbuild/:  node --test tests/pgr.apply-row-filer.test.js

const { test } = require("node:test");
const assert = require("node:assert/strict");
const path = require("path");
const fs = require("fs");
const os = require("os");
const esbuild = require("esbuild");

const ENTRY = path.join(__dirname, "../products/pgr/src/utils/applyRowFiler.js");
const OUT = path.join(os.tmpdir(), `applyRowFiler.cjs.${process.pid}.js`);
esbuild.buildSync({ entryPoints: [ENTRY], bundle: true, format: "cjs", platform: "neutral", outfile: OUT });
process.on("exit", () => {
  try {
    fs.unlinkSync(OUT);
  } catch {
    // Best effort; the temp file is process-scoped.
  }
});
const { applyRowFiler } = require(OUT);

const COMPLAINANT_UUID = "citizen-uuid";
const complainant = { uuid: COMPLAINANT_UUID, name: "Ana Macuácua", mobileNumber: "841234567" };
const isComplainant = (person) => person?.uuid === COMPLAINANT_UUID;
const context = (overrides = {}) => ({
  complainant,
  complainantUuid: COMPLAINANT_UUID,
  isComplainant,
  citizenLabel: "Cidadão",
  ...overrides,
});

const apply = (assigner) => ({ action: "APPLY", assigner });
const bot = { uuid: "chatbot-uuid", name: "CHATBOT" };
const adapter = { uuid: "portal-adapter-uuid", name: "Portal Cidadão" };
const clerk = { uuid: "reception-uuid", name: "Clerk" };

test("a chatbot filing shows the complainant, not the bot account", () => {
  assert.deepEqual(applyRowFiler(apply(bot), context()), { ...complainant, uuid: COMPLAINANT_UUID });
});

test("a citizen portal filing shows the complainant, not the adapter account", () => {
  assert.deepEqual(applyRowFiler(apply(adapter), context()), { ...complainant, uuid: COMPLAINANT_UUID });
});

test("a reception officer filing on a citizen's behalf shows the complainant, not the clerk", () => {
  assert.deepEqual(applyRowFiler(apply(clerk), context()), { ...complainant, uuid: COMPLAINANT_UUID });
});

test("a redacted complainant name falls back to the citizen label", () => {
  const filer = applyRowFiler(apply(bot), context({ complainant: { mobileNumber: "*****4567" } }));
  assert.deepEqual(filer, { mobileNumber: "*****4567", name: "Cidadão", uuid: COMPLAINANT_UUID });
});

test("only the APPLY row is substituted", () => {
  for (const action of ["ASSIGN", "COMMENT", "RESOLVE", "REOPEN"]) {
    assert.equal(applyRowFiler({ action, assigner: clerk }, context()), null, action);
  }
});

test("an APPLY already showing the complainant is left alone", () => {
  assert.equal(applyRowFiler(apply({ uuid: COMPLAINANT_UUID, name: "Ana" }), context()), null);
});

test("an APPLY with no recorded actor, or no known complainant, is left alone", () => {
  assert.equal(applyRowFiler(apply(null), context()), null);
  assert.equal(applyRowFiler(apply({ name: "no uuid" }), context()), null);
  assert.equal(applyRowFiler(apply(bot), context({ complainantUuid: null })), null);
});
