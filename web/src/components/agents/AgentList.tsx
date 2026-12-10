"use client";

import { addressUrl, agentAllowanceAbi, getLogsChunked } from "@aevum-kit/aevum";
import { useQuery, useQueryClient } from "@tanstack/react-query";
import { useState } from "react";
import { getAbiItem, type Address, type PublicClient } from "viem";
import { useAccount, useConfig, usePublicClient } from "wagmi";
import { simulateContract, writeContract } from "wagmi/actions";
import { useNetwork } from "@/lib/network";
import { short } from "@/lib/order";
import { TxNotice } from "./TxNotice";
import { POLL_MS, useAllowance, useTx } from "./useAllowance";

/** Without a configured deploy block, look this far back for AgentCreated events. */
const FALLBACK_BLOCKS = 20_000n;

interface AgentInfo {
  agent: Address;
  label: string;
  merchants: Address[];
}

/** All agents the connected owner created, with their live limits and today's spending. */
export function AgentList() {
  const { net } = useNetwork();
  const { address: owner } = useAccount();
  const client = usePublicClient({ chainId: net.chain.id }) as PublicClient | undefined;
  const vault = useAllowance();

  // 1. Which agents exist, read once from events (AgentCreated + MerchantSet).
  //    Events are the contract's audit trail: the app needs no database.
  const list = useQuery({
    queryKey: ["agents", net.chain.id, vault.address, owner],
    enabled: Boolean(client && vault.address && owner),
    queryFn: async (): Promise<AgentInfo[]> => {
      const head = await client!.getBlockNumber();
      const fromBlock = net.allowanceBlock ?? (head > FALLBACK_BLOCKS ? head - FALLBACK_BLOCKS : 0n);
      const created = await getLogsChunked(client!, {
        address: vault.address!,
        event: getAbiItem({ abi: agentAllowanceAbi, name: "AgentCreated" }),
        args: { owner },
        fromBlock,
        toBlock: head,
      });
      if (created.length === 0) return [];
      const merchantLogs = await getLogsChunked(client!, {
        address: vault.address!,
        event: getAbiItem({ abi: agentAllowanceAbi, name: "MerchantSet" }),
        fromBlock,
        toBlock: head,
      });
      return created
        .map((log) => {
          const agent = log.args.agent!;
          // Replay the allow/block events in order: the last one for each merchant wins.
          const allowed = new Map<Address, boolean>();
          for (const m of merchantLogs) if (m.args.agent === agent) allowed.set(m.args.merchant!, m.args.allowed!);
          return {
            agent,
            label: log.args.label || "Agent",
            merchants: [...allowed].filter(([, ok]) => ok).map(([m]) => m),
          };
        })
        .reverse(); // newest first
    },
  });

  // 2. Each agent's live state, polled: limits, spent today, revoked/expired.
  const agents = list.data ?? [];
  const state = useQuery({
    queryKey: ["agent-state", net.chain.id, vault.address, agents.map((a) => a.agent).join()],
    enabled: Boolean(client && vault.address && agents.length),
    refetchInterval: POLL_MS,
    queryFn: async () => {
      const block = await client!.getBlock();
      const today = block.timestamp / 86_400n;
      const rows = await Promise.all(
        agents.map((a) =>
          client!.readContract({ address: vault.address!, abi: agentAllowanceAbi, functionName: "agentOf", args: [a.agent] }),
        ),
      );
      return { now: block.timestamp, rows: rows.map((r) => ({ ...r, spentToday: r.day === today ? r.spentToday : 0n })) };
    },
  });

  if (!owner) return <div className="card empty">Connect your wallet to see your agents.</div>;
  if (list.isLoading) return <div className="card empty">Reading your agents from the chain…</div>;
  if (list.isError) return <div className="card empty">Couldn&apos;t read events from the RPC. Reload to try again.</div>;
  if (agents.length === 0) {
    return (
      <div className="card empty">
        No agents yet. Create one with the form: it gets its own limits, and you can revoke it at any time.
      </div>
    );
  }

  return (
    <div className="stack">
      {agents.map((a, i) => (
        <AgentCard key={a.agent} info={a} live={state.data?.rows[i]} now={state.data?.now} />
      ))}
      {!net.allowanceBlock && (
        <p className="fine">
          Showing agents from the last {FALLBACK_BLOCKS.toLocaleString("en-US")} blocks. Set NEXT_PUBLIC_ALLOWANCE_BLOCK_{net.key.toUpperCase()} to
          read from the deploy block.
        </p>
      )}
    </div>
  );
}

type Live = { revoked: boolean; expiresAt: bigint; perTxLimit: bigint; dailyLimit: bigint; spentToday: bigint };

function AgentCard({ info, live, now }: { info: AgentInfo; live?: Live; now?: bigint }) {
  const config = useConfig();
  const queryClient = useQueryClient();
  const { net } = useNetwork();
  const { address: owner } = useAccount();
  const vault = useAllowance();
  const tx = useTx();
  // Two clicks to revoke, instead of a browser confirm() dialog.
  const [confirming, setConfirming] = useState(false);

  const expired = live && now !== undefined && now >= live.expiresAt;
  const status = !live ? null : live.revoked ? "Revoked" : expired ? "Expired" : "Active";
  const pct = live && live.dailyLimit > 0n ? Number((live.spentToday * 100n) / live.dailyLimit) : 0;
  const daysLeft = live && now !== undefined && !expired ? Math.ceil(Number(live.expiresAt - now) / 86_400) : 0;

  async function revoke() {
    if (!owner || !vault.address) return;
    setConfirming(false);
    const ok = await tx.run(`Revoked ${info.label}`, async () => {
      const { request } = await simulateContract(config, {
        account: owner,
        address: vault.address!,
        abi: agentAllowanceAbi,
        functionName: "revoke",
        args: [info.agent],
        chainId: vault.chainId,
      });
      return writeContract(config, request);
    });
    if (ok) queryClient.invalidateQueries({ queryKey: ["agent-state"] });
  }

  return (
    <section className={`card stack agent-card ${status === "Active" ? "" : "inactive"}`} aria-label={info.label}>
      <div className="check-top" style={{ alignItems: "center" }}>
        <div>
          <h2>{info.label}</h2>
          {net.hasExplorer ? (
            <a className="mono fine" href={addressUrl(info.agent)} target="_blank" rel="noreferrer">
              {short(info.agent)}
            </a>
          ) : (
            <span className="mono fine">{short(info.agent)}</span>
          )}
        </div>
        {status && (
          <span className={`status-pill ${status === "Active" ? "good" : status === "Expired" ? "warn" : "bad"}`}>
            <span className={`dot ${status === "Active" ? "" : "bad"}`} aria-hidden="true" />
            {status}
          </span>
        )}
      </div>

      <div className="stack" style={{ gap: 8 }}>
        <div className="line">
          <span>Spent today</span>
          <span className="num">
            {live ? `${vault.fmt(live.spentToday)} / ${vault.fmt(live.dailyLimit)}` : "…"}
          </span>
        </div>
        <div
          className={`progress ${pct >= 100 ? "full" : ""}`}
          role="progressbar"
          aria-valuemin={0}
          aria-valuemax={100}
          aria-valuenow={pct}
          aria-label="Daily limit used"
        >
          <span style={{ width: `${Math.min(pct, 100)}%` }} />
        </div>
      </div>

      <dl className="kv">
        <dt>Per payment</dt>
        <dd>{live ? vault.fmt(live.perTxLimit) : "…"}</dd>
        <dt>Expires</dt>
        <dd>
          {live ? new Date(Number(live.expiresAt) * 1000).toLocaleString() : "…"}
          {status === "Active" ? ` (in ${daysLeft} day${daysLeft === 1 ? "" : "s"})` : ""}
        </dd>
        <dt>Merchants</dt>
        <dd>
          {info.merchants.length === 0
            ? "none"
            : info.merchants.map((m) => (
                <span key={m} className="merchant">
                  {short(m)}
                </span>
              ))}
        </dd>
      </dl>

      <TxNotice error={tx.error} done={tx.done} />
      {status === "Active" && (
        <div className="btn-row">
          {confirming ? (
            <>
              <button type="button" className="btn danger" disabled={Boolean(tx.busy)} onClick={revoke}>
                Yes, revoke now
              </button>
              <button type="button" className="btn ghost" onClick={() => setConfirming(false)}>
                Cancel
              </button>
            </>
          ) : (
            <button type="button" className="btn secondary" disabled={Boolean(tx.busy)} onClick={() => setConfirming(true)}>
              {tx.busy ? "Check your wallet…" : "Revoke"}
            </button>
          )}
        </div>
      )}
      {confirming && <p className="fine">The agent can&apos;t pay again after this. Your vault balance stays yours.</p>}
    </section>
  );
}
