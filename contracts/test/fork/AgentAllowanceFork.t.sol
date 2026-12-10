// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AgentAllowance} from "../../src/AgentAllowance.sol";
import {Signing} from "../Signing.sol";

interface ITUSD8 is IERC20 {
    function DOMAIN_SEPARATOR() external view returns (bytes32);
}

/// @notice The whole demo story against the REAL tUSD8 on a local fork of Aevum testnet.
///         No funds needed: `deal` writes a balance into the fork only.
///         Run with: make test-fork
contract AgentAllowanceForkTest is Test {
    ITUSD8 constant TUSD8 = ITUSD8(0x456569838f1d43009A91ebA4263147Afd7233483);

    bytes32 constant SPEND_TYPEHASH = keccak256(
        "Spend(address agent,address merchant,uint256 amount,bytes32 ref,uint256 nonce,uint256 deadline)"
    );

    AgentAllowance vault;
    address owner;
    uint256 ownerKey;
    address agent;
    uint256 agentKey;
    address dataApi = makeAddr("dataApi");
    address llmApi = makeAddr("llmApi");
    address hacker = makeAddr("hacker");
    address relayer = makeAddr("relayer");

    function setUp() public {
        assertEq(block.chainid, 44005, "run with --fork-url aevum");
        (owner, ownerKey) = makeAddrAndKey("owner");
        (agent, agentKey) = makeAddrAndKey("agent");
        vault = new AgentAllowance(TUSD8);
        deal(address(TUSD8), owner, 5e6); // same as the real wallet: 5 tUSD8
    }

    function test_demoStory_realTusd8() public {
        // 1. Owner deposits 1 tUSD8 gaslessly (EIP-3009 signature, a relayer submits it).
        Signing.Auth memory auth = Signing.Auth({
            from: owner,
            to: address(vault),
            value: 1e6,
            validAfter: 0,
            validBefore: block.timestamp + 1 hours,
            nonce: keccak256("deposit-1")
        });
        (uint8 v, bytes32 r, bytes32 s) = Signing.signReceive(vm, ownerKey, TUSD8.DOMAIN_SEPARATOR(), auth);
        vm.prank(relayer);
        vault.depositWithAuthorization(owner, 1e6, 0, auth.validBefore, auth.nonce, v, r, s);
        assertEq(vault.balanceOf(owner), 1e6);

        // 2. Owner creates "Research Agent": 0.10 per payment, 0.50 per day, 2 merchants, 7 days.
        address[] memory merchants = new address[](2);
        merchants[0] = dataApi;
        merchants[1] = llmApi;
        vm.prank(owner);
        vault.createAgent(agent, "Research Agent", 100_000, 500_000, uint64(block.timestamp + 7 days), merchants);

        // 3. Agent pays 5 times (gasless, the relayer submits) until the daily limit is used up.
        for (uint256 i = 0; i < 5; i++) {
            _relaySpend(dataApi, 100_000, bytes32(i));
        }
        assertEq(TUSD8.balanceOf(dataApi), 500_000);
        assertEq(vault.remainingToday(agent), 0);

        // 4. The 6th payment is refused: daily limit.
        (bool ok, string memory reason) = vault.canSpend(agent, dataApi, 100_000);
        assertFalse(ok);
        assertEq(reason, "Daily limit reached");
        bytes memory sig = _sign(dataApi, 100_000, bytes32(uint256(6)));
        vm.expectRevert(abi.encodeWithSelector(AgentAllowance.OverDailyLimit.selector, 100_000, 0));
        vm.prank(relayer);
        vault.spendWithSig(agent, dataApi, 100_000, bytes32(uint256(6)), block.timestamp + 10 minutes, sig);

        // 5. Next day: a prompt-injected payment to a hacker is refused (not on the allowlist).
        vm.warp(block.timestamp + 1 days);
        sig = _sign(hacker, 100_000, "evil");
        vm.expectRevert(abi.encodeWithSelector(AgentAllowance.MerchantNotAllowed.selector, hacker));
        vm.prank(relayer);
        vault.spendWithSig(agent, hacker, 100_000, "evil", block.timestamp + 10 minutes, sig);

        // 6. Owner revokes: the agent's next payment fails.
        vm.prank(owner);
        vault.revoke(agent);
        sig = _sign(llmApi, 100_000, "after-revoke");
        vm.expectRevert(abi.encodeWithSelector(AgentAllowance.AgentRevoked.selector, agent));
        vm.prank(relayer);
        vault.spendWithSig(agent, llmApi, 100_000, "after-revoke", block.timestamp + 10 minutes, sig);

        // 7. Owner withdraws what is left: 1 - 0.5 = 0.5 tUSD8.
        vm.prank(owner);
        vault.withdraw(500_000);
        assertEq(vault.balanceOf(owner), 0);
        assertEq(TUSD8.balanceOf(owner), 4_500_000);
        assertEq(TUSD8.balanceOf(address(vault)), 0);
    }

    function _relaySpend(address merchant, uint256 amount, bytes32 ref) internal {
        bytes memory sig = _sign(merchant, amount, ref);
        vm.prank(relayer);
        vault.spendWithSig(agent, merchant, amount, ref, block.timestamp + 10 minutes, sig);
    }

    /// @dev Signs a Spend for the agent's current nonce, like examples/src/agent.ts will.
    function _sign(address merchant, uint256 amount, bytes32 ref) internal view returns (bytes memory) {
        bytes32 structHash = keccak256(
            abi.encode(
                SPEND_TYPEHASH, agent, merchant, amount, ref, vault.nonces(agent), block.timestamp + 10 minutes
            )
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", vault.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(agentKey, digest);
        return abi.encodePacked(r, s, v);
    }
}
