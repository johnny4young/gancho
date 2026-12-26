import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { runGancho } from "../src/cli.ts";

test("runGancho pipes large (>256 KB) UTF-8 payloads over stdin without argv content", async () => {
  const dir = mkdtempSync(join(tmpdir(), "gancho-vscode-test-"));
  const outPath = join(dir, "captured.txt");
  const payload = "export const value = 'café 🚀';\n".repeat(10_000);
  assert.ok(Buffer.byteLength(payload, "utf8") > 256 * 1024);

  try {
    const script = `
      const fs = require("node:fs");
      let data = "";
      process.stdin.setEncoding("utf8");
      process.stdin.on("data", (chunk) => { data += chunk; });
      process.stdin.on("end", () => {
        fs.writeFileSync(process.argv[1], JSON.stringify({ argv: process.argv.slice(2), data }));
      });
    `;
    await runGancho(process.execPath, ["-e", script, outPath, "save", "--title", "test.ts"], payload);
    const parsed = JSON.parse(readFileSync(outPath, "utf8"));
    assert.deepEqual(parsed.argv, ["save", "--title", "test.ts"]);
    assert.ok(!parsed.argv.includes("--content-base64"));
    assert.equal(parsed.data, payload);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("runGancho handles early child exit without unhandled EPIPE on large stdin", async () => {
  const payload = "x".repeat(512 * 1024);
  await assert.rejects(
    runGancho(process.execPath, ["-e", "process.exit(2)"], payload),
    (err) => err && err.code === 2,
  );
});
