/**
 * Resil Protocol — TypeScript integration snippet (@aptos-labs/ts-sdk)
 *
 * Drop-in helpers for quotes, on-chain reserves, and swap transaction payloads.
 * Assumes the package is published with named address `resil` = `protocolAddress` (same as `scripts/deploy.ts`).
 *
 * Prerequisites: `@aptos-labs/ts-sdk`, pool created with canonical type order (CoinA < CoinB structurally).
 */
import type { Aptos, AccountAddress, MoveValue } from "@aptos-labs/ts-sdk";

/** Swap path: fixed `CoinA` / `CoinB` order as used by `create_pool` / `Pool<CoinA, CoinB>`. */
export type SwapDirection = "a_to_b" | "b_to_a";

export type ResilPoolReserves = {
  /** Raw units of CoinA in the pool. */
  reserveA: bigint;
  /** Raw units of CoinB in the pool. */
  reserveB: bigint;
  /** Total LP shares (`u128` on-chain). */
  totalLpShares: bigint;
  /** Virtual minimum liquidity locked at first mint. */
  lockedLp: bigint;
};

/** Payload fragment accepted by `aptos.transaction.build.simple({ data: ... })`. */
export type SwapPayloadData = {
  function: `${string}::${string}::${string}`;
  typeArguments: string[];
  functionArguments: (string | number | boolean)[] | undefined;
};

const BPS = 10_000n;

/** Normalize view return values: u64 often number; u128 may be string or number from JSON. */
function asBigInt(v: MoveValue): bigint {
  if (typeof v === "bigint") return v;
  if (typeof v === "number") return BigInt(v);
  if (typeof v === "string") return BigInt(v);
  throw new Error(`Unsupported Move value for bigint: ${typeof v}`);
}

function asU64Number(v: MoveValue): number {
  const n = asBigInt(v);
  if (n > BigInt(Number.MAX_SAFE_INTEGER)) {
    throw new Error("u64 exceeds JS safe integer; keep path in bigint end-to-end");
  }
  return Number(n);
}

/**
 * On-chain reserves + LP accounting (`liquidity_pool::get_reserves`).
 * Gas-free view call — use for UI, routing, and quote inputs.
 */
export async function fetchPoolReserves(
  aptos: Aptos,
  params: {
    protocolAddress: string;
    /** Full type tag, e.g. `${addr}::test_utils::FakeBTC` */
    typeTagCoinA: string;
    typeTagCoinB: string;
  },
): Promise<ResilPoolReserves> {
  const { protocolAddress, typeTagCoinA, typeTagCoinB } = params;
  const fn = `${protocolAddress}::liquidity_pool::get_reserves` as const;

  const [ra, rb, totalShares, locked] = await aptos.view<[MoveValue, MoveValue, MoveValue, MoveValue]>({
    payload: {
      function: fn,
      typeArguments: [typeTagCoinA, typeTagCoinB],
      functionArguments: [],
    },
  });

  return {
    reserveA: asBigInt(ra),
    reserveB: asBigInt(rb),
    totalLpShares: asBigInt(totalShares),
    lockedLp: asBigInt(locked),
  };
}

/**
 * Off-chain quote mirroring the contract: input fee (`fee::amount_after_swap_fee`) then
 * `liquidity_pool::get_amount_out`. Matches on-chain rounding; re-read fee if governance changes mid-block.
 */
export async function getQuote(
  aptos: Aptos,
  params: {
    protocolAddress: string;
    typeTagCoinA: string;
    typeTagCoinB: string;
    /** Raw amount of the input coin (before pool fee). */
    amountIn: bigint;
    direction: SwapDirection;
  },
): Promise<{
  amountOut: bigint;
  feeBps: number;
  amountInAfterFee: bigint;
}> {
  const { protocolAddress, typeTagCoinA, typeTagCoinB, amountIn, direction } = params;
  if (amountIn <= 0n) throw new Error("amountIn must be positive");

  const [feeBpsRaw] = await aptos.view<[MoveValue]>({
    payload: {
      function: `${protocolAddress}::fee::swap_fee_bps`,
      typeArguments: [],
      functionArguments: [],
    },
  });
  const feeBps = asU64Number(feeBpsRaw);

  const amountInNum = amountIn > BigInt(Number.MAX_SAFE_INTEGER) ? String(amountIn) : Number(amountIn);

  const [afterFeeRaw] = await aptos.view<[MoveValue]>({
    payload: {
      function: `${protocolAddress}::fee::amount_after_swap_fee`,
      typeArguments: [],
      functionArguments: [amountInNum, feeBps],
    },
  });
  const amountInAfterFee = asBigInt(afterFeeRaw);

  const { reserveA, reserveB } = await fetchPoolReserves(aptos, {
    protocolAddress,
    typeTagCoinA,
    typeTagCoinB,
  });

  const reserveIn = direction === "a_to_b" ? reserveA : reserveB;
  const reserveOut = direction === "a_to_b" ? reserveB : reserveA;

  const afterFeeForView =
    amountInAfterFee > BigInt(Number.MAX_SAFE_INTEGER) ? String(amountInAfterFee) : Number(amountInAfterFee);
  const rin = reserveIn > BigInt(Number.MAX_SAFE_INTEGER) ? String(reserveIn) : Number(reserveIn);
  const rout = reserveOut > BigInt(Number.MAX_SAFE_INTEGER) ? String(reserveOut) : Number(reserveOut);

  const [outRaw] = await aptos.view<[MoveValue]>({
    payload: {
      function: `${protocolAddress}::liquidity_pool::get_amount_out`,
      typeArguments: [],
      functionArguments: [afterFeeForView, rin, rout],
    },
  });

  return {
    amountOut: asBigInt(outRaw),
    feeBps,
    amountInAfterFee,
  };
}

/**
 * Build data for a user-signed swap that pulls the input coin from the sender’s balance and credits the output.
 * Uses `swap_exact_*_from_balance` entry functions (same pattern as `add_liquidity_from_balance`).
 *
 * Integrate:
 * ```ts
 * const data = createSwapPayload({ ... });
 * const tx = await aptos.transaction.build.simple({
 *   sender: signer.accountAddress,
 *   data,
 * });
 * await aptos.signAndSubmitTransaction({ signer, transaction: tx });
 * ```
 */
export function createSwapPayload(params: {
  protocolAddress: string;
  typeTagCoinA: string;
  typeTagCoinB: string;
  /** Raw input amount to withdraw and swap. */
  amountIn: number;
  /** Minimum output (slippage); must be strictly positive on-chain. Use `getQuote` plus `minOutWithSlippageBps` (bumps dust to at least 1). */
  minOut: number;
  direction: SwapDirection;
}): SwapPayloadData {
  const { protocolAddress, typeTagCoinA, typeTagCoinB, amountIn, minOut, direction } = params;

  const fn =
    direction === "a_to_b"
      ? (`${protocolAddress}::liquidity_pool::swap_exact_a_for_b_from_balance` as const)
      : (`${protocolAddress}::liquidity_pool::swap_exact_b_for_a_from_balance` as const);

  return {
    function: fn,
    typeArguments: [typeTagCoinA, typeTagCoinB],
    functionArguments: [amountIn, minOut],
  };
}

/**
 * Optional: slippage helper from a bigint quote (e.g. 50 = 0.5% tolerance → minOut = 99.5% of quote).
 */
export function minOutWithSlippageBps(amountOut: bigint, slippageBps: bigint): bigint {
  if (slippageBps < 0n || slippageBps > BPS) throw new Error("slippageBps must be in [0, 10000]");
  const raw = (amountOut * (BPS - slippageBps)) / BPS;
  // On-chain `swap_*` requires min_out > 0; bump dust quotes so txs do not abort.
  if (amountOut > 0n && raw < 1n) return 1n;
  return raw;
}

/** Example wiring (comment-only run — set addresses to your deployment). */
export async function exampleMain(aptos: Aptos, signerAddress: AccountAddress): Promise<void> {
  const protocolAddress = signerAddress.toString();
  const coinA = `${protocolAddress}::test_utils::FakeBTC`;
  const coinB = `${protocolAddress}::test_utils::FakeUSDT`;

  const reserves = await fetchPoolReserves(aptos, { protocolAddress, typeTagCoinA: coinA, typeTagCoinB: coinB });
  console.log("reserves A/B:", reserves.reserveA, reserves.reserveB);

  const quote = await getQuote(aptos, {
    protocolAddress,
    typeTagCoinA: coinA,
    typeTagCoinB: coinB,
    amountIn: 1_000_000n,
    direction: "a_to_b",
  });
  const minOut = minOutWithSlippageBps(quote.amountOut, 50n); // 0.5%

  if (minOut > BigInt(Number.MAX_SAFE_INTEGER)) {
    throw new Error("example: minOut exceeds safe integer; pass bigint path via your own payload builder");
  }

  const minOutNum = Number(minOut);
  if (minOutNum < 1) throw new Error("example: minOut must be >= 1 for on-chain swaps");

  const swapData = createSwapPayload({
    protocolAddress,
    typeTagCoinA: coinA,
    typeTagCoinB: coinB,
    amountIn: 1_000_000,
    minOut: minOutNum,
    direction: "a_to_b",
  });
  console.log("swap payload:", swapData);
}
