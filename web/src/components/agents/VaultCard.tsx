"use client";

import { agentAllowanceAbi, erc20Abi } from "@aevum-kit/aevum";
import { useQueryClient } from "@tanstack/react-query";
import { useState } from "react";
import { parseUnits } from "viem";
import { useAccount, useConfig, useReadContract } from "wagmi";
import { readContract, simulateContract, waitForTransactionReceipt, writeContract } from "wagmi/actions";
import { TxNotice } from "./TxNotice";
import { POLL_MS, useAllowance, useTx } from "./useAllowance";

/** The owner's money in the vault: what all their agents spend from. */
export function VaultCard() {
  const config = useConfig();
  const queryClient = useQueryClient();
  const { address: owner } = useAccount();
  const vault = useAllowance();
  const tx = useTx();
  const [amountText, setAmountText] = useState("1");

  const ready = Boolean(owner && vault.address && vault.token.address);
  const inVault = useReadContract({
    address: vault.address,
    abi: agentAllowanceAbi,
    functionName: "balanceOf",
    args: owner ? [owner] : undefined,
    chainId: vault.chainId,
    query: { enabled: ready, refetchInterval: POLL_MS },
  });
  const inWallet = useReadContract({
    address: vault.token.address,
    abi: erc20Abi,
    functionName: "balanceOf",
    args: owner ? [owner] : undefined,
    chainId: vault.chainId,
    query: { enabled: ready, refetchInterval: POLL_MS },
  });

  let amount: bigint | null = null;
  try {
    amount = parseUnits(amountText.trim() || "0", vault.token.decimals);
  } catch {
    amount = null;
  }
  const validAmount = amount !== null && amount > 0n;
  const busy = Boolean(tx.busy);

  async function deposit() {
    if (!owner || !vault.address || !vault.token.address || !amount) return;
    const ok = await tx.run(`Deposited ${vault.fmt(amount)}`, async () => {
      // 1. Approve exactly this amount (never unlimited), only if the current approval is too low.
      const allowance = await readContract(config, {
        address: vault.token.address!,
        abi: erc20Abi,
        functionName: "allowance",
        args: [owner, vault.address!],
        chainId: vault.chainId,
      });
      if (allowance < amount!) {
        const approveHash = await writeContract(config, {
          address: vault.token.address!,
          abi: erc20Abi,
          functionName: "approve",
          args: [vault.address!, amount!],
          chainId: vault.chainId,
        });
        await waitForTransactionReceipt(config, { hash: approveHash, chainId: vault.chainId });
      }
      // 2. Deposit. Simulate first so a revert shows its reason before the wallet asks for gas.
      const { request } = await simulateContract(config, {
        account: owner,
        address: vault.address!,
        abi: agentAllowanceAbi,
        functionName: "deposit",
        args: [amount!],
        chainId: vault.chainId,
      });
      return writeContract(config, request);
    });
    if (ok) queryClient.invalidateQueries();
  }

  async function withdraw(all: boolean) {
    if (!owner || !vault.address) return;
    const value = all ? inVault.data : amount;
    if (!value) return;
    const ok = await tx.run(`Withdrew ${vault.fmt(value)}`, async () => {
      const { request } = await simulateContract(config, {
        account: owner,
        address: vault.address!,
        abi: agentAllowanceAbi,
        functionName: "withdraw",
        args: [value],
        chainId: vault.chainId,
      });
      return writeContract(config, request);
    });
    if (ok) queryClient.invalidateQueries();
  }

  return (
    <section className="card stack" aria-label="Vault">
      <div>
        <h2>Vault</h2>
        <p className="sub">Your agents pay from this balance. Only you can withdraw it.</p>
      </div>
      <div className="vault-balance">
        <span className="total">{vault.fmt(inVault.data)}</span>
        <span className="fine">in wallet: {vault.fmt(inWallet.data)}</span>
      </div>

      <label className="form-field">
        <span>Amount ({vault.token.symbol})</span>
        <input
          className="field"
          inputMode="decimal"
          value={amountText}
          onChange={(e) => {
            setAmountText(e.target.value);
            tx.clear();
          }}
          disabled={busy}
        />
      </label>
      <div className="btn-row">
        <button type="button" className="btn" disabled={!ready || !validAmount || busy} onClick={deposit}>
          {tx.busy?.startsWith("Deposited") ? "Check your wallet…" : "Deposit"}
        </button>
        <button type="button" className="btn secondary" disabled={!ready || !validAmount || busy} onClick={() => withdraw(false)}>
          Withdraw
        </button>
        <button
          type="button"
          className="btn ghost"
          disabled={!ready || !inVault.data || busy}
          onClick={() => withdraw(true)}
          title="Take everything out of the vault"
        >
          Withdraw all
        </button>
      </div>
      <TxNotice error={tx.error} done={tx.done} />
      <p className="fine">Deposit asks for an approval of exactly this amount first, then the deposit.</p>
    </section>
  );
}
