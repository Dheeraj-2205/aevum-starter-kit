import { parseAbi, type Address, type Hex } from "viem";

/** ABI of contracts/src/AgentAllowance.sol. */
export const agentAllowanceAbi = parseAbi([
  "struct Agent { address owner; uint64 expiresAt; bool revoked; uint128 perTxLimit; uint128 dailyLimit; uint128 spentToday; uint64 day; }",
  "function token() view returns (address)",
  "function balanceOf(address owner) view returns (uint256)",
  "function nonces(address agent) view returns (uint256)",
  "function isMerchantAllowed(address agent, address merchant) view returns (bool)",
  "function agentOf(address agent) view returns (Agent)",
  "function remainingToday(address agent) view returns (uint256)",
  "function canSpend(address agent, address merchant, uint256 amount) view returns (bool ok, string reason)",
  "function MAX_SIGNATURE_WINDOW() view returns (uint256)",
  "function deposit(uint256 amount)",
  "function depositWithAuthorization(address from, uint256 amount, uint256 validAfter, uint256 validBefore, bytes32 nonce, uint8 v, bytes32 r, bytes32 s)",
  "function withdraw(uint256 amount)",
  "function createAgent(address agent, string label, uint128 perTxLimit, uint128 dailyLimit, uint64 expiresAt, address[] merchants)",
  "function updateLimits(address agent, uint128 perTxLimit, uint128 dailyLimit, uint64 expiresAt)",
  "function setMerchant(address agent, address merchant, bool allowed)",
  "function revoke(address agent)",
  "function spend(address merchant, uint256 amount, bytes32 ref)",
  "function spendWithSig(address agent, address merchant, uint256 amount, bytes32 ref, uint256 deadline, bytes signature)",
  "event Deposited(address indexed owner, uint256 amount)",
  "event Withdrawn(address indexed owner, uint256 amount)",
  "event AgentCreated(address indexed owner, address indexed agent, string label, uint256 perTxLimit, uint256 dailyLimit, uint256 expiresAt)",
  "event LimitsUpdated(address indexed agent, uint256 perTxLimit, uint256 dailyLimit, uint256 expiresAt)",
  "event MerchantSet(address indexed agent, address indexed merchant, bool allowed)",
  "event Revoked(address indexed owner, address indexed agent)",
  "event Spent(address indexed agent, address indexed owner, address indexed merchant, uint256 amount, bytes32 ref)",
  "error ZeroAddress()",
  "error ZeroAmount()",
  "error InvalidLimits()",
  "error InvalidExpiry()",
  "error AgentExists(address agent)",
  "error UnknownAgent(address agent)",
  "error NotAgentOwner(address agent)",
  "error AgentRevoked(address agent)",
  "error AgentExpired(address agent)",
  "error MerchantNotAllowed(address merchant)",
  "error OverPerTxLimit(uint256 amount, uint256 limit)",
  "error OverDailyLimit(uint256 amount, uint256 remaining)",
  "error InsufficientBalance(uint256 available, uint256 needed)",
  "error SignatureExpired()",
  "error DeadlineTooFar()",
  "error InvalidSignature()",
]);

/** EIP-712 types of the message an agent key signs for `spendWithSig`. Must match SPEND_TYPEHASH. */
export const spendTypes = {
  Spend: [
    { name: "agent", type: "address" },
    { name: "merchant", type: "address" },
    { name: "amount", type: "uint256" },
    { name: "ref", type: "bytes32" },
    { name: "nonce", type: "uint256" },
    { name: "deadline", type: "uint256" },
  ],
} as const;

export interface SpendMessage {
  agent: Address;
  merchant: Address;
  amount: bigint;
  /** Your own reference for the payment (an order or API request id). */
  ref: Hex;
  /** Must be `nonces(agent)` right now. */
  nonce: bigint;
  /** Unix seconds; at most MAX_SIGNATURE_WINDOW (1 hour) from now. */
  deadline: bigint;
}

/**
 * Typed data for `signTypedData` (viem / wagmi).
 *
 *   const sig = await agentAccount.signTypedData(spendTypedData(chainId, allowanceAddress, message))
 */
export function spendTypedData(chainId: number, allowance: Address, message: SpendMessage) {
  return {
    domain: { name: "AgentAllowance", version: "1", chainId, verifyingContract: allowance },
    types: spendTypes,
    primaryType: "Spend" as const,
    message,
  };
}
