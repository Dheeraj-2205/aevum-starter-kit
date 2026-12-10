"use client";

import { AgentList } from "@/components/agents/AgentList";
import { CreateAgentForm } from "@/components/agents/CreateAgentForm";
import { useAllowance } from "@/components/agents/useAllowance";
import { VaultCard } from "@/components/agents/VaultCard";
import { useNetwork } from "@/lib/network";

export default function AgentsPage() {
  const { net } = useNetwork();
  const vault = useAllowance();

  return (
    <main className="shell">
      <div className="page-head">
        <div>
          <p className="eyebrow">Agent Allowance · AgentAllowance.sol</p>
          <h1>Your agents</h1>
          <p className="lede">
            Give an AI agent a budget it can spend on its own. The contract checks every payment against its limits, and you can switch it
            off with one click.
          </p>
        </div>
      </div>

      {!vault.address ? (
        <div className="card empty">
          No AgentAllowance configured for {net.label}. Run <code>make deploy-allowance-{net.key}</code>, then set{" "}
          <code>NEXT_PUBLIC_ALLOWANCE_{net.key.toUpperCase()}</code> in <code>web/.env.local</code>.
        </div>
      ) : vault.missing ? (
        <div className="card empty">
          No AgentAllowance at {vault.address} on {net.label}. Check the address in <code>web/.env.local</code> (a restarted fork
          forgets its contracts: deploy again).
        </div>
      ) : (
        <div className="agents-layout">
          <AgentList />
          <div className="stack">
            <VaultCard />
            <CreateAgentForm />
          </div>
        </div>
      )}
    </main>
  );
}
