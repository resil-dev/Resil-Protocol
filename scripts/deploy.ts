/**
 * Resil Protocol — Movement M2 (Bardock) testnet deployment demo.
 *
 * Prerequisites: Node 20+, Move CLI on PATH, `.env` with PRIVATE_KEY.
 *
 * 1) `build-publish-payload` with `resil = deployer`
 * 2) Publish (runs init: FeeConfig via liquidity_pool, dummy coins via test_utils)
 * 3) create_pool, mint, register_lp, add_liquidity_from_balance
 *
 * FeeConfig needs no extra tx — see `liquidity_pool::init_module`.
 */
import "dotenv/config";

import path from "node:path";
import { fileURLToPath } from "node:url";

import { Account, Aptos, AptosConfig, Ed25519PrivateKey, Network } from "@aptos-labs/ts-sdk";

import { compilePublishPayload, readPublishPayload } from "./utils/move-build.js";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.join(__dirname, "..");
const PUBLISH_JSON = path.join(REPO_ROOT, "publish_payload.json");

const DEFAULT_RPC = "https://testnet.movementnetwork.xyz/v1";
const DEFAULT_FAUCET = "https://faucet.testnet.movementnetwork.xyz";

function requireEnv(name: string): string {
  const v = process.env[name];
  if (!v?.trim()) throw new Error(`Missing required env var: ${name}`);
  return v.trim();
}

function loadSignerAccount(): Account {
  const raw = requireEnv("PRIVATE_KEY").replace(/^0x/i, "");
  const pk = new Ed25519PrivateKey(raw);
  return Account.fromPrivateKey({ privateKey: pk });
}

function typ(moduleAddr: string, struct: string): string {
  return `${moduleAddr}::test_utils::${struct}`;
}

async function submit(
  aptos: Aptos,
  signer: Account,
  label: string,
  payload: {
    function: string;
    typeArguments?: string[];
    functionArguments?: unknown[];
  },
): Promise<void> {
  const txn = await aptos.transaction.build.simple({
    sender: signer.accountAddress,
    data: {
      function: payload.function as `${string}::${string}::${string}`,
      typeArguments: payload.typeArguments ?? [],
      /* eslint-disable @typescript-eslint/no-explicit-any -- SDK Move arg typing */
      functionArguments: (payload.functionArguments ?? []) as any,
    },
  });
  const res = await aptos.signAndSubmitTransaction({ signer, transaction: txn });
  await aptos.waitForTransaction({ transactionHash: res.hash });
  console.log(`  ✓ ${label}\n    hash: ${res.hash}`);
}

async function maybeFund(aptos: Aptos, address: string): Promise<void> {
  if (process.env.SKIP_FAUCET === "1") {
    console.log("  SKIP_FAUCET=1 — skipping\n");
    return;
  }
  const amount = Number(process.env.FAUCET_AMOUNT ?? 200_000_000);
  try {
    console.log("  Requesting testnet faucet…");
    await aptos.fundAccount({ accountAddress: address, amount });
    console.log("  ✓ Faucet ok");
  } catch (e) {
    console.warn("  ⚠ Faucet failed (ok if already funded):", (e as Error).message);
  }
}

async function main(): Promise<void> {
  const signer = loadSignerAccount();
  const moduleAddr = signer.accountAddress.toString();

  const rpc = process.env.MOVEMENT_RPC_URL ?? DEFAULT_RPC;
  const faucet = process.env.MOVEMENT_FAUCET_URL ?? DEFAULT_FAUCET;

  const aptos = new Aptos(
    new AptosConfig({
      network: Network.TESTNET,
      fullnode: rpc,
      faucet,
    }),
  );

  console.log("\n── Resil Protocol · Movement M2 deploy ──\n");
  console.log(`RPC:       ${rpc}`);
  console.log(`Faucet:    ${faucet}`);
  console.log(`Publisher: ${moduleAddr}\n`);

  await maybeFund(aptos, moduleAddr);

  if (process.env.SKIP_PUBLISH !== "1") {
    console.log("→ Building publish payload (Move CLI)…");
    compilePublishPayload(REPO_ROOT, PUBLISH_JSON, [{ name: "resil", address: signer.accountAddress }]);
    const { metadataBytes, byteCode } = readPublishPayload(PUBLISH_JSON);
    console.log("→ Publishing package…");
    const publishTxn = await aptos.publishPackageTransaction({
      account: signer.accountAddress,
      metadataBytes,
      moduleBytecode: byteCode,
    });
    const pubRes = await aptos.signAndSubmitTransaction({ signer, transaction: publishTxn });
    await aptos.waitForTransaction({ transactionHash: pubRes.hash });
    console.log(`  ✓ Published\n    hash: ${pubRes.hash}\n`);
  } else {
    console.log("SKIP_PUBLISH=1 — using existing on-chain modules\n");
  }

  const fakeBtc = typ(moduleAddr, "FakeBTC");
  const fakeUsdt = typ(moduleAddr, "FakeUSDT");

  console.log("→ Demo transactions\n");
  console.log(
    "  FeeConfig: initialized in liquidity_pool::init_module (default 30 bps / 0.3%).\n",
  );

  await submit(aptos, signer, "create_pool<FakeBTC, FakeUSDT>", {
    function: `${moduleAddr}::liquidity_pool::create_pool`,
    typeArguments: [fakeBtc, fakeUsdt],
    functionArguments: [],
  });

  await submit(aptos, signer, "register_fake_coins", {
    function: `${moduleAddr}::test_utils::register_fake_coins`,
    functionArguments: [],
  });

  const btcAmount = BigInt(process.env.INITIAL_FAKE_BTC_RAW ?? "1000000000");
  const usdtAmount = BigInt(process.env.INITIAL_FAKE_USDT_RAW ?? "500000000000000");

  if (btcAmount <= 0n || usdtAmount <= 0n) throw new Error("INITIAL_*_RAW must be positive");

  await submit(aptos, signer, `mint_fake_btc (${btcAmount})`, {
    function: `${moduleAddr}::test_utils::mint_fake_btc`,
    functionArguments: [signer.accountAddress, Number(btcAmount)],
  });

  await submit(aptos, signer, `mint_fake_usdt (${usdtAmount})`, {
    function: `${moduleAddr}::test_utils::mint_fake_usdt`,
    functionArguments: [signer.accountAddress, Number(usdtAmount)],
  });

  await submit(aptos, signer, "register_lp<FakeBTC, FakeUSDT>", {
    function: `${moduleAddr}::liquidity_pool::register_lp`,
    typeArguments: [fakeBtc, fakeUsdt],
    functionArguments: [],
  });

  await submit(aptos, signer, "add_liquidity_from_balance (seed)", {
    function: `${moduleAddr}::liquidity_pool::add_liquidity_from_balance`,
    typeArguments: [fakeBtc, fakeUsdt],
    functionArguments: [Number(btcAmount), Number(usdtAmount)],
  });

  console.log("\n── Complete ──\n");
  console.log(`LP pair type args:  ${fakeBtc}, ${fakeUsdt}`);
  console.log(`Module address:     ${moduleAddr}\n`);
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
