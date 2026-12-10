"use client";

import { txUrl } from "@aevum-kit/aevum";
import type { Hash } from "viem";
import { useNetwork } from "@/lib/network";
import { short } from "@/lib/order";

/** Shows the result of the last action: a plain error, or the confirmed transaction with an explorer link. */
export function TxNotice({ error, done }: { error: string | null; done: { label: string; hash: Hash } | null }) {
  const { net } = useNetwork();
  if (error) {
    return (
      <div className="notice bad" role="alert">
        <strong>Didn&apos;t go through</strong>
        <span>{error}</span>
      </div>
    );
  }
  if (done) {
    return (
      <div className="notice good" role="status">
        <div className="row-between">
          <strong>{done.label}: confirmed</strong>
          {net.hasExplorer ? (
            <a href={txUrl(done.hash)} target="_blank" rel="noreferrer">
              Explorer ↗
            </a>
          ) : (
            <span className="mono">{short(done.hash)}</span>
          )}
        </div>
      </div>
    );
  }
  return null;
}
