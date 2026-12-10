/**
 * An AI agent paying a merchant from its owner's AgentAllowance vault.
 *   1. Ask the contract first (`canSpend`): if the payment would break a rule, stop with the reason.
 *   2. Gasless (RELAYER_KEY set): the agent key signs an EIP-712 `Spend`, the relayer submits
 *      `spendWithSig` and pays the gas. The agent key needs no tQDAY.
 *      Direct (no RELAYER_KEY): the agent key calls `spend` itself and pays the gas.
 *
 *   pnpm example agent                                  # pays 0.10 to MERCHANT
 *   AMOUNT=0.05 MERCHANT=0x... pnpm example agent
 */
import {
  BaseError,
  ContractFunctionRevertedError,
  createWalletClient,
  formatUnits,
  http,
  keccak256,
  parseUnits,
  toHex,
  type Hex,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { aevumTestnet, agentAllowanceAbi, erc20Abi, isAnvilAccount, spendTypedData, txUrl } from "@aevum-kit/aevum";
import { connect, requiredAddress, requiredKey } from "./env";

const { client, chain, rpcUrl } = await connect();
const allowance = requiredAddress("ALLOWANCE_ADDRESS");
const merchant = requiredAddress("MERCHANT");
const agent = privateKeyToAccount(requiredKey("AGENT_KEY"));
const relayerKey = process.env.RELAYER_KEY?.trim();

// anvil's keys are public: on the real testnet anyone could sign as this agent.
if (chain.id === aevumTestnet.id && isAnvilAccount(agent.address)) {
  console.error("AGENT_KEY is a public anvil key. On Aevum testnet use a fresh key of your own.");
  process.exit(1);
}

const token = await client.readContract({ address: allowance, abi: agentAllowanceAbi, functionName: "token" });
const decimals = await client.readContract({ address: token, abi: erc20Abi, functionName: "decimals" });
const amount = parseUnits(process.env.AMOUNT ?? "0.10", decimals);
const ref: Hex = keccak256(toHex(process.env.REF ?? `agent-${Date.now()}-${Math.random()}`));
const fmt = (v: bigint) => `${formatUnits(v, decimals)} tUSD8`;

console.log(`Agent ${agent.address} wants to pay ${fmt(amount)} to ${merchant}`);

// 1. Ask first. canSpend returns the same rule the contract would enforce, in plain words.
const [ok, reason] = await client.readContract({
  address: allowance,
  abi: agentAllowanceAbi,
  functionName: "canSpend",
  args: [agent.address, merchant, amount],
});
if (!ok) {
  console.error(`Refused by the contract: ${reason}`);
  process.exit(1);
}

let hash: Hex;
try {
  if (relayerKey) {
    // 2a. Gasless: sign off-chain, the relayer submits.
    const relayer = createWalletClient({
      account: privateKeyToAccount(requiredKey("RELAYER_KEY")),
      chain,
      transport: http(rpcUrl),
    });
    const nonce = await client.readContract({ address: allowance, abi: agentAllowanceAbi, functionName: "nonces", args: [agent.address] });
    const deadline = BigInt(Math.floor(Date.now() / 1000) + 10 * 60); // 10 minutes
    const signature = await agent.signTypedData(
      spendTypedData(chain.id, allowance, { agent: agent.address, merchant, amount, ref, nonce, deadline }),
    );
    console.log(`Signed Spend (nonce ${nonce}). Relayer ${relayer.account.address} submits it.`);

    const call = {
      account: relayer.account,
      address: allowance,
      abi: agentAllowanceAbi,
      functionName: "spendWithSig",
      args: [agent.address, merchant, amount, ref, deadline, signature],
    } as const;
    await client.simulateContract(call); // fails here, not on chain, if anything is wrong
    hash = await relayer.writeContract({ ...call, type: "legacy" });
  } else {
    // 2b. Direct: the agent key pays its own gas.
    const wallet = createWalletClient({ account: agent, chain, transport: http(rpcUrl) });
    const call = {
      account: agent,
      address: allowance,
      abi: agentAllowanceAbi,
      functionName: "spend",
      args: [merchant, amount, ref],
    } as const;
    await client.simulateContract(call);
    hash = await wallet.writeContract({ ...call, type: "legacy" });
  }
} catch (err) {
  // The state can change between canSpend and sending (another payment, a revoke). Show the rule.
  const revert = err instanceof BaseError ? err.walk((e) => e instanceof ContractFunctionRevertedError) : null;
  if (revert instanceof ContractFunctionRevertedError) {
    console.error(`Refused by the contract: ${revert.data?.errorName ?? revert.shortMessage}`);
    process.exit(1);
  }
  throw err;
}

const receipt = await client.waitForTransactionReceipt({ hash });
const left = await client.readContract({ address: allowance, abi: agentAllowanceAbi, functionName: "remainingToday", args: [agent.address] });

console.log(`Paid: ${receipt.status} in block ${receipt.blockNumber}`);
console.log(chain.id === aevumTestnet.id ? txUrl(hash) : `tx ${hash}`);
console.log(`Left to spend today: ${fmt(left)}`);
