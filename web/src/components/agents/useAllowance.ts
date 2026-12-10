"use client";

import { agentAllowanceAbi, erc20Abi } from "@aevum-kit/aevum";
import { useState } from "react";
import { formatUnits, type Hash } from "viem";
import { useConfig, useReadContract, useReadContracts } from "wagmi";
import { waitForTransactionReceipt } from "wagmi/actions";
import { explain } from "@/lib/errors";
import { useNetwork } from "@/lib/network";

/** How often the Agents page re-reads the chain. Aevum has no WebSocket RPC, so we poll. */
export const POLL_MS = 8_000;

/** The AgentAllowance vault on the current network, and the token it holds. */
export function useAllowance() {
  const { net } = useNetwork();
  const chainId = net.chain.id;
  const address = net.allowance;

  const tokenRead = useReadContract({
    address,
    abi: agentAllowanceAbi,
    functionName: "token",
    chainId,
    query: { enabled: Boolean(address) },
  });
  const tokenAddress = tokenRead.data;
  const meta = useReadContracts({
    contracts: tokenAddress
      ? [
          { address: tokenAddress, abi: erc20Abi, functionName: "decimals", chainId },
          { address: tokenAddress, abi: erc20Abi, functionName: "symbol", chainId },
        ]
      : [],
    query: { enabled: Boolean(tokenAddress) },
  });
  const decimals = (meta.data?.[0]?.result as number | undefined) ?? 6;
  const symbol = (meta.data?.[1]?.result as string | undefined) ?? "tUSD8";

  return {
    address,
    chainId,
    /** True when the configured address has no AgentAllowance (wrong address or wrong network). */
    missing: Boolean(address) && tokenRead.isError,
    token: { address: tokenAddress, decimals, symbol },
    /** "1.5" → "1.50 tUSD8" */
    fmt: (v: bigint | undefined) => (v === undefined ? "—" : `${Number(formatUnits(v, decimals)).toFixed(2)} ${symbol}`),
  };
}

/**
 * Runs one wallet action (which may send more than one transaction) and keeps its state for the UI:
 * which action is busy, the plain-language error, and the last confirmed transaction.
 */
export function useTx() {
  const config = useConfig();
  const { net } = useNetwork();
  const [busy, setBusy] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [done, setDone] = useState<{ label: string; hash: Hash } | null>(null);

  async function run(label: string, send: () => Promise<Hash>): Promise<boolean> {
    setBusy(label);
    setError(null);
    setDone(null);
    try {
      const hash = await send();
      const receipt = await waitForTransactionReceipt(config, { hash, chainId: net.chain.id });
      if (receipt.status !== "success") throw new Error("The transaction reverted on chain. Nothing changed.");
      setDone({ label, hash });
      return true;
    } catch (e) {
      setError(explain(e));
      return false;
    } finally {
      setBusy(null);
    }
  }

  return { run, busy, error, done, clear: () => (setError(null), setDone(null)) };
}
