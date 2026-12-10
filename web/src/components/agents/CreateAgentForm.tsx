"use client";

import { agentAllowanceAbi } from "@aevum-kit/aevum";
import { useQueryClient } from "@tanstack/react-query";
import { useState } from "react";
import { getAddress, isAddress, parseUnits, type Address } from "viem";
import { useAccount, useConfig } from "wagmi";
import { simulateContract, writeContract } from "wagmi/actions";
import { TxNotice } from "./TxNotice";
import { useAllowance, useTx } from "./useAllowance";

const EXPIRY_OPTIONS = [
  { days: 1, label: "1 day" },
  { days: 7, label: "7 days" },
  { days: 30, label: "30 days" },
];

function toUnits(text: string, decimals: number): bigint | null {
  try {
    const v = parseUnits(text.trim(), decimals);
    return v > 0n ? v : null;
  } catch {
    return null;
  }
}

/** Give a new agent key a budget: per-payment cap, daily cap, expiry, and the merchants it may pay. */
export function CreateAgentForm() {
  const config = useConfig();
  const queryClient = useQueryClient();
  const { address: owner } = useAccount();
  const vault = useAllowance();
  const tx = useTx();

  const [label, setLabel] = useState("Research Agent");
  const [agentText, setAgentText] = useState("");
  const [perTxText, setPerTxText] = useState("0.10");
  const [dailyText, setDailyText] = useState("0.50");
  const [days, setDays] = useState(7);
  const [merchantsText, setMerchantsText] = useState("");

  // Check every field here, so the user sees what's wrong before the wallet opens.
  const agent = isAddress(agentText.trim()) ? getAddress(agentText.trim()) : null;
  const perTx = toUnits(perTxText, vault.token.decimals);
  const daily = toUnits(dailyText, vault.token.decimals);
  const merchantLines = merchantsText.split(/[\s,]+/).filter(Boolean);
  const badMerchant = merchantLines.find((m) => !isAddress(m));
  const merchants: Address[] = [...new Set(merchantLines.filter((m) => isAddress(m)).map((m) => getAddress(m)))];

  const problem = (() => {
    if (!agentText.trim()) return "Paste the agent's address.";
    if (!agent) return "The agent address isn't a valid address.";
    if (owner && agent === getAddress(owner)) return "Use a separate key for the agent, not your own wallet.";
    if (!perTx) return "Set a per-payment limit above zero.";
    if (!daily) return "Set a daily limit above zero.";
    if (daily < perTx) return "The daily limit can't be lower than the per-payment limit.";
    if (badMerchant) return `"${badMerchant}" isn't a valid merchant address.`;
    if (merchants.length === 0) return "Add at least one merchant the agent may pay.";
    return null;
  })();
  const busy = Boolean(tx.busy);
  const ready = Boolean(owner && vault.address);

  async function create() {
    if (!owner || !vault.address || problem || !agent || !perTx || !daily) return;
    const expiresAt = BigInt(Math.floor(Date.now() / 1000) + days * 86_400);
    const ok = await tx.run(`Created ${label.trim() || "agent"}`, async () => {
      const { request } = await simulateContract(config, {
        account: owner,
        address: vault.address!,
        abi: agentAllowanceAbi,
        functionName: "createAgent",
        args: [agent, label.trim(), perTx, daily, expiresAt, merchants],
        chainId: vault.chainId,
      });
      return writeContract(config, request);
    });
    if (ok) {
      setAgentText("");
      queryClient.invalidateQueries({ queryKey: ["agents"] });
    }
  }

  return (
    <section className="card stack" aria-label="Create agent">
      <div>
        <h2>New agent</h2>
        <p className="sub">The contract enforces these limits on every payment. The agent can&apos;t change them.</p>
      </div>

      <label className="form-field">
        <span>Name</span>
        <input className="field" value={label} maxLength={40} onChange={(e) => setLabel(e.target.value)} disabled={busy} />
      </label>
      <label className="form-field">
        <span>Agent address</span>
        <input
          className="field"
          placeholder="0x… (the address of AGENT_KEY)"
          value={agentText}
          onChange={(e) => {
            setAgentText(e.target.value);
            tx.clear();
          }}
          disabled={busy}
          spellCheck={false}
        />
      </label>
      <div className="form-grid">
        <label className="form-field">
          <span>Per payment ({vault.token.symbol})</span>
          <input className="field" inputMode="decimal" value={perTxText} onChange={(e) => setPerTxText(e.target.value)} disabled={busy} />
        </label>
        <label className="form-field">
          <span>Per day ({vault.token.symbol})</span>
          <input className="field" inputMode="decimal" value={dailyText} onChange={(e) => setDailyText(e.target.value)} disabled={busy} />
        </label>
      </div>
      <div className="form-field">
        <span>Expires after</span>
        <div className="net-switch" role="radiogroup" aria-label="Expiry">
          {EXPIRY_OPTIONS.map((o) => (
            <button key={o.days} type="button" role="radio" aria-checked={days === o.days} disabled={busy} onClick={() => setDays(o.days)}>
              {o.label}
            </button>
          ))}
        </div>
      </div>
      <label className="form-field">
        <span>Merchants it may pay (one address per line)</span>
        <textarea
          className="field"
          rows={3}
          placeholder={"0x… data API\n0x… LLM API"}
          value={merchantsText}
          onChange={(e) => setMerchantsText(e.target.value)}
          disabled={busy}
          spellCheck={false}
        />
      </label>

      {problem && (agentText || merchantsText) && <p className="form-hint">{problem}</p>}
      <TxNotice error={tx.error} done={tx.done} />
      <button type="button" className="btn big block" disabled={!ready || Boolean(problem) || busy} onClick={create}>
        {busy ? "Check your wallet…" : "Create agent"}
      </button>
      <p className="fine">Any address not in the list is refused, even if a prompt tells the agent to pay it.</p>
    </section>
  );
}
