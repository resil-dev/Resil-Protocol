import { spawnSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";

import type { AccountAddress } from "@aptos-labs/ts-sdk";

function detectCli(): string {
  for (const bin of ["movement", "aptos"]) {
    const r = spawnSync(bin, ["--version"], { encoding: "utf8" });
    if (r.status === 0) return bin;
  }
  throw new Error(
    "No Move CLI found. Install Movement or Aptos CLI so `movement` or `aptos` is on PATH (or set MOVE_CLI).",
  );
}

/**
 * Compile the package and write Aptos publish payload JSON (mirrors aptos-ts-sdk example flow).
 */
export function compilePublishPayload(
  packageDir: string,
  outputFile: string,
  namedAddresses: Array<{ name: string; address: AccountAddress }>,
): void {
  const cli = process.env.MOVE_CLI ?? detectCli();
  const addressArg = namedAddresses.map(({ name, address }) => `${name}=${address.toString()}`).join(",");
  const out = path.isAbsolute(outputFile) ? outputFile : path.join(packageDir, outputFile);

  const r = spawnSync(
    cli,
    [
      "move",
      "build-publish-payload",
      "--json-output-file",
      out,
      "--package-dir",
      packageDir,
      "--named-addresses",
      addressArg,
      "--assume-yes",
    ],
    { stdio: "inherit", encoding: "utf8" },
  );
  if (r.error) throw r.error;
  if (r.status !== 0) throw new Error("`move build-publish-payload` failed");
}

export function readPublishPayload(filePath: string): {
  metadataBytes: string;
  byteCode: string[];
} {
  const jsonData = JSON.parse(fs.readFileSync(filePath, "utf8")) as {
    args: Array<{ value: string } | { value: string[] }>;
  };
  const metadataBytes = jsonData.args[0].value as string;
  const byteCode = jsonData.args[1].value as string[];
  return { metadataBytes, byteCode };
}
