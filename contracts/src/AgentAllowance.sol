// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

/// @notice EIP-3009 (USDC-style) signed transfers. tUSD8 on Aevum implements this.
interface IERC3009Receive {
    function receiveWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external;
}

/// @title AgentAllowance
/// @notice A stablecoin allowance for AI agents. An owner deposits tUSD8 and gives an agent key a
///         budget: a per-payment cap, a daily cap, an expiry time and a list of merchants it may pay.
///         The agent pays on its own, and this contract refuses anything outside those limits.
///         The owner can revoke an agent at any time, and every action emits an event (the audit trail).
/// @dev Aevum has no supported account abstraction, so the "session key" is a plain EOA whose powers
///      are enforced here. Agents can pay in two ways:
///      1. `spend`: the agent key sends the transaction itself (it needs a little tQDAY for gas).
///      2. `spendWithSig`: the agent key signs an EIP-712 `Spend` message off-chain and anyone
///         (a relayer) submits it, so the agent key needs no gas at all.
///      Daily limits reset at 00:00 UTC (day = block.timestamp / 1 days).
///      Builds on the Aevum Starter Kit (MIT, PQA Labs): same token, same EIP-3009 deposit pattern.
contract AgentAllowance is EIP712, ReentrancyGuard {
    using SafeERC20 for IERC20;

    struct Agent {
        address owner; // who funds and controls this agent; zero = no such agent
        uint64 expiresAt; // unix time; payments at or after it are refused
        bool revoked; // set by `revoke`, permanent
        uint128 perTxLimit; // max amount for one payment (token units, 6 decimals for tUSD8)
        uint128 dailyLimit; // max total per UTC day
        uint128 spentToday; // spent so far in `day`
        uint64 day; // the UTC day `spentToday` belongs to
    }

    /// @notice EIP-712 type the agent key signs for `spendWithSig`.
    bytes32 public constant SPEND_TYPEHASH = keccak256(
        "Spend(address agent,address merchant,uint256 amount,bytes32 ref,uint256 nonce,uint256 deadline)"
    );

    /// @notice A signed spend must be submitted within this window, so a leaked or stuck signature
    ///         can't be held and replayed much later.
    uint256 public constant MAX_SIGNATURE_WINDOW = 1 hours;

    IERC20 public immutable token;

    /// @notice tUSD8 each owner has in the vault, shared by all of that owner's agents.
    mapping(address owner => uint256) public balanceOf;

    /// @notice Next nonce an agent key must sign for `spendWithSig`.
    mapping(address agent => uint256) public nonces;

    /// @notice Merchants each agent is allowed to pay.
    mapping(address agent => mapping(address merchant => bool)) public isMerchantAllowed;

    mapping(address agent => Agent) private _agents;

    event Deposited(address indexed owner, uint256 amount);
    event Withdrawn(address indexed owner, uint256 amount);
    event AgentCreated(
        address indexed owner,
        address indexed agent,
        string label,
        uint256 perTxLimit,
        uint256 dailyLimit,
        uint256 expiresAt
    );
    event LimitsUpdated(address indexed agent, uint256 perTxLimit, uint256 dailyLimit, uint256 expiresAt);
    event MerchantSet(address indexed agent, address indexed merchant, bool allowed);
    event Revoked(address indexed owner, address indexed agent);
    event Spent(
        address indexed agent, address indexed owner, address indexed merchant, uint256 amount, bytes32 ref
    );

    error ZeroAddress();
    error ZeroAmount();
    error InvalidLimits();
    error InvalidExpiry();
    error AgentExists(address agent);
    error UnknownAgent(address agent);
    error NotAgentOwner(address agent);
    error AgentRevoked(address agent);
    error AgentExpired(address agent);
    error MerchantNotAllowed(address merchant);
    error OverPerTxLimit(uint256 amount, uint256 limit);
    error OverDailyLimit(uint256 amount, uint256 remaining);
    error InsufficientBalance(uint256 available, uint256 needed);
    error SignatureExpired();
    error DeadlineTooFar();
    error InvalidSignature();

    constructor(IERC20 token_) EIP712("AgentAllowance", "1") {
        if (address(token_) == address(0)) revert ZeroAddress();
        token = token_;
    }

    // ---------------------------------------------------------------------------------------------
    // Owner: money in and out
    // ---------------------------------------------------------------------------------------------

    /// @notice Add tokens you have approved to this contract to your vault balance.
    function deposit(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        balanceOf[msg.sender] += amount;
        emit Deposited(msg.sender, amount);
        token.safeTransferFrom(msg.sender, address(this), amount);
    }

    /// @notice Deposit with an EIP-3009 `ReceiveWithAuthorization` signed by `from` (no approve
    ///         transaction, and `from` needs no gas if someone else submits it).
    /// @dev `to` in the signed message must be this contract. Only this contract can redeem a
    ///      `receiveWithAuthorization`, so nobody can front-run the signature into a plain transfer.
    ///      The deposit is always credited to `from`, so submitting someone else's signature is harmless.
    function depositWithAuthorization(
        address from,
        uint256 amount,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        IERC3009Receive(address(token)).receiveWithAuthorization(
            from, address(this), amount, validAfter, validBefore, nonce, v, r, s
        );
        balanceOf[from] += amount;
        emit Deposited(from, amount);
    }

    /// @notice Take tokens back out of your vault balance.
    function withdraw(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        uint256 available = balanceOf[msg.sender];
        if (amount > available) revert InsufficientBalance(available, amount);
        balanceOf[msg.sender] = available - amount;
        emit Withdrawn(msg.sender, amount);
        token.safeTransfer(msg.sender, amount);
    }

    // ---------------------------------------------------------------------------------------------
    // Owner: manage agents
    // ---------------------------------------------------------------------------------------------

    /// @notice Give `agent` (an address whose key your AI agent holds) a budget.
    /// @param label A human-readable name, stored only in the event (e.g. "Research Agent").
    /// @param merchants The only addresses this agent may pay. Add more later with `setMerchant`.
    function createAgent(
        address agent,
        string calldata label,
        uint128 perTxLimit,
        uint128 dailyLimit,
        uint64 expiresAt,
        address[] calldata merchants
    ) external {
        if (agent == address(0)) revert ZeroAddress();
        // An agent key is used once: a revoked key can never come back to life.
        if (_agents[agent].owner != address(0)) revert AgentExists(agent);
        _checkLimits(perTxLimit, dailyLimit, expiresAt);

        _agents[agent] = Agent({
            owner: msg.sender,
            expiresAt: expiresAt,
            revoked: false,
            perTxLimit: perTxLimit,
            dailyLimit: dailyLimit,
            spentToday: 0,
            day: 0
        });
        emit AgentCreated(msg.sender, agent, label, perTxLimit, dailyLimit, expiresAt);

        for (uint256 i = 0; i < merchants.length; i++) {
            _setMerchant(agent, merchants[i], true);
        }
    }

    /// @notice Change an agent's caps or expiry. Today's spending so far still counts.
    function updateLimits(address agent, uint128 perTxLimit, uint128 dailyLimit, uint64 expiresAt) external {
        _ownedActive(agent);
        _checkLimits(perTxLimit, dailyLimit, expiresAt);
        Agent storage a = _agents[agent];
        a.perTxLimit = perTxLimit;
        a.dailyLimit = dailyLimit;
        a.expiresAt = expiresAt;
        emit LimitsUpdated(agent, perTxLimit, dailyLimit, expiresAt);
    }

    /// @notice Allow or block one merchant for an agent.
    function setMerchant(address agent, address merchant, bool allowed) external {
        _ownedActive(agent);
        _setMerchant(agent, merchant, allowed);
    }

    /// @notice Stop an agent for good, effective immediately. Its balance stays with you.
    function revoke(address agent) external {
        _ownedActive(agent);
        _agents[agent].revoked = true;
        emit Revoked(msg.sender, agent);
    }

    // ---------------------------------------------------------------------------------------------
    // Agent: pay merchants
    // ---------------------------------------------------------------------------------------------

    /// @notice Pay `merchant` from your owner's vault. The caller is the agent key.
    /// @param ref Your own reference for this payment (an order id, an API request id).
    function spend(address merchant, uint256 amount, bytes32 ref) external nonReentrant {
        _spend(msg.sender, merchant, amount, ref);
    }

    /// @notice Submit a payment the agent key signed off-chain. Anyone can call this (a relayer
    ///         pays the gas); the agent key needs no tQDAY.
    /// @dev The signed nonce must be `nonces(agent)` and is used once. `deadline` must be in the
    ///      future and at most `MAX_SIGNATURE_WINDOW` away.
    function spendWithSig(
        address agent,
        address merchant,
        uint256 amount,
        bytes32 ref,
        uint256 deadline,
        bytes calldata signature
    ) external nonReentrant {
        if (block.timestamp > deadline) revert SignatureExpired();
        if (deadline > block.timestamp + MAX_SIGNATURE_WINDOW) revert DeadlineTooFar();

        uint256 nonce = nonces[agent];
        bytes32 digest = _hashTypedDataV4(
            keccak256(abi.encode(SPEND_TYPEHASH, agent, merchant, amount, ref, nonce, deadline))
        );
        (address signer, ECDSA.RecoverError err,) = ECDSA.tryRecover(digest, signature);
        if (err != ECDSA.RecoverError.NoError || signer != agent) revert InvalidSignature();

        nonces[agent] = nonce + 1;
        _spend(agent, merchant, amount, ref);
    }

    // ---------------------------------------------------------------------------------------------
    // Views for the app and the agent
    // ---------------------------------------------------------------------------------------------

    function agentOf(address agent) external view returns (Agent memory) {
        return _agents[agent];
    }

    /// @notice How much `agent` can still spend today (0 if it can't spend at all).
    function remainingToday(address agent) public view returns (uint256) {
        Agent memory a = _agents[agent];
        if (a.owner == address(0) || a.revoked || block.timestamp >= a.expiresAt) return 0;
        uint256 spent = a.day == _today() ? a.spentToday : 0;
        uint256 left = spent >= a.dailyLimit ? 0 : a.dailyLimit - spent;
        uint256 bal = balanceOf[a.owner];
        return left < bal ? left : bal;
    }

    /// @notice Check a payment before sending it. Returns the plain-language reason it would fail.
    function canSpend(address agent, address merchant, uint256 amount)
        external
        view
        returns (bool ok, string memory reason)
    {
        Agent memory a = _agents[agent];
        if (a.owner == address(0)) return (false, "Unknown agent");
        if (a.revoked) return (false, "Agent has been revoked");
        if (block.timestamp >= a.expiresAt) return (false, "Agent has expired");
        if (!isMerchantAllowed[agent][merchant]) return (false, "Merchant is not on the allowlist");
        if (amount == 0) return (false, "Amount is zero");
        if (amount > a.perTxLimit) return (false, "Above the per-payment limit");
        uint256 spent = a.day == _today() ? a.spentToday : 0;
        if (spent + amount > a.dailyLimit) return (false, "Daily limit reached");
        if (amount > balanceOf[a.owner]) return (false, "Owner balance too low");
        return (true, "");
    }

    // solhint-disable-next-line func-name-mixedcase
    function DOMAIN_SEPARATOR() external view returns (bytes32) {
        return _domainSeparatorV4();
    }

    // ---------------------------------------------------------------------------------------------
    // Internal
    // ---------------------------------------------------------------------------------------------

    function _spend(address agent, address merchant, uint256 amount, bytes32 ref) private {
        Agent storage a = _agents[agent];
        address owner = a.owner;
        if (owner == address(0)) revert UnknownAgent(agent);
        if (a.revoked) revert AgentRevoked(agent);
        if (block.timestamp >= a.expiresAt) revert AgentExpired(agent);
        if (!isMerchantAllowed[agent][merchant]) revert MerchantNotAllowed(merchant);
        if (amount == 0) revert ZeroAmount();
        if (amount > a.perTxLimit) revert OverPerTxLimit(amount, a.perTxLimit);

        uint64 today = _today();
        if (a.day != today) {
            a.day = today;
            a.spentToday = 0;
        }
        uint256 spent = a.spentToday;
        if (spent + amount > a.dailyLimit) {
            // updateLimits can lower the cap below what was already spent today.
            revert OverDailyLimit(amount, spent >= a.dailyLimit ? 0 : a.dailyLimit - spent);
        }

        uint256 available = balanceOf[owner];
        if (amount > available) revert InsufficientBalance(available, amount);

        // Effects before the transfer (checks-effects-interactions).
        // amount <= perTxLimit (uint128), so the cast is safe.
        a.spentToday = uint128(spent + amount);
        balanceOf[owner] = available - amount;
        emit Spent(agent, owner, merchant, amount, ref);

        token.safeTransfer(merchant, amount);
    }

    function _ownedActive(address agent) private view {
        Agent storage a = _agents[agent];
        if (a.owner == address(0)) revert UnknownAgent(agent);
        if (a.owner != msg.sender) revert NotAgentOwner(agent);
        if (a.revoked) revert AgentRevoked(agent);
    }

    function _setMerchant(address agent, address merchant, bool allowed) private {
        if (merchant == address(0) || merchant == address(this)) revert ZeroAddress();
        isMerchantAllowed[agent][merchant] = allowed;
        emit MerchantSet(agent, merchant, allowed);
    }

    function _checkLimits(uint128 perTxLimit, uint128 dailyLimit, uint64 expiresAt) private view {
        if (perTxLimit == 0 || dailyLimit < perTxLimit) revert InvalidLimits();
        if (expiresAt <= block.timestamp) revert InvalidExpiry();
    }

    function _today() private view returns (uint64) {
        return uint64(block.timestamp / 1 days);
    }
}
