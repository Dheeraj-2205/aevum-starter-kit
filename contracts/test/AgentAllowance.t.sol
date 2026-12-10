// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AgentAllowance} from "../src/AgentAllowance.sol";
import {MockUSD8} from "../src/mocks/MockUSD8.sol";
import {Signing} from "./Signing.sol";

contract AgentAllowanceTest is Test {
    MockUSD8 token;
    AgentAllowance vault;

    address owner;
    uint256 ownerKey;
    address agent;
    uint256 agentKey;
    address dataApi = makeAddr("dataApi");
    address llmApi = makeAddr("llmApi");
    address hacker = makeAddr("hacker");
    address relayer = makeAddr("relayer");
    address stranger = makeAddr("stranger");

    // The demo numbers: 0.10 per payment, 0.50 per day (tUSD8 has 6 decimals).
    uint128 constant PER_TX = 100_000;
    uint128 constant DAILY = 500_000;
    uint256 constant DEPOSIT = 2_000_000; // 2 tUSD8
    bytes32 constant REF = keccak256("request-1");

    function setUp() public {
        vm.warp(1_764_000_000); // a fixed, realistic timestamp
        (owner, ownerKey) = makeAddrAndKey("owner");
        (agent, agentKey) = makeAddrAndKey("agent");

        token = new MockUSD8();
        vault = new AgentAllowance(IERC20(address(token)));
        token.mint(owner, 10_000_000);

        vm.startPrank(owner);
        token.approve(address(vault), DEPOSIT);
        vault.deposit(DEPOSIT);
        vault.createAgent(agent, "Research Agent", PER_TX, DAILY, uint64(block.timestamp + 7 days), _merchants());
        vm.stopPrank();
    }

    function _merchants() internal view returns (address[] memory m) {
        m = new address[](2);
        m[0] = dataApi;
        m[1] = llmApi;
    }

    // ---------- deposit / withdraw ----------

    function test_deposit_creditsOwner() public view {
        assertEq(vault.balanceOf(owner), DEPOSIT);
        assertEq(token.balanceOf(address(vault)), DEPOSIT);
    }

    function test_deposit_revertsOnZero() public {
        vm.prank(owner);
        vm.expectRevert(AgentAllowance.ZeroAmount.selector);
        vault.deposit(0);
    }

    function test_withdraw_returnsFunds() public {
        uint256 before = token.balanceOf(owner);
        vm.prank(owner);
        vault.withdraw(500_000);
        assertEq(token.balanceOf(owner), before + 500_000);
        assertEq(vault.balanceOf(owner), DEPOSIT - 500_000);
    }

    function test_withdraw_cannotTakeMoreThanBalance() public {
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(AgentAllowance.InsufficientBalance.selector, DEPOSIT, DEPOSIT + 1));
        vault.withdraw(DEPOSIT + 1);
    }

    function test_withdraw_strangerHasNothing() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(AgentAllowance.InsufficientBalance.selector, 0, 1));
        vault.withdraw(1);
    }

    function test_depositWithAuthorization_gasless() public {
        bytes32 nonce = keccak256("deposit-1");
        Signing.Auth memory a = Signing.Auth({
            from: owner,
            to: address(vault),
            value: 1_000_000,
            validAfter: 0,
            validBefore: block.timestamp + 1 hours,
            nonce: nonce
        });
        (uint8 v, bytes32 r, bytes32 s) = Signing.signReceive(vm, ownerKey, token.DOMAIN_SEPARATOR(), a);

        vm.prank(relayer); // someone else submits; the owner pays no gas
        vault.depositWithAuthorization(owner, 1_000_000, 0, a.validBefore, nonce, v, r, s);
        assertEq(vault.balanceOf(owner), DEPOSIT + 1_000_000);
        assertEq(vault.balanceOf(relayer), 0);
    }

    // ---------- createAgent / manage ----------

    function test_createAgent_storesPolicy() public view {
        AgentAllowance.Agent memory a = vault.agentOf(agent);
        assertEq(a.owner, owner);
        assertEq(a.perTxLimit, PER_TX);
        assertEq(a.dailyLimit, DAILY);
        assertFalse(a.revoked);
        assertTrue(vault.isMerchantAllowed(agent, dataApi));
        assertTrue(vault.isMerchantAllowed(agent, llmApi));
        assertFalse(vault.isMerchantAllowed(agent, hacker));
    }

    function test_createAgent_rejectsReusedKey() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(AgentAllowance.AgentExists.selector, agent));
        vault.createAgent(agent, "x", PER_TX, DAILY, uint64(block.timestamp + 1 days), _merchants());
    }

    function test_createAgent_rejectsBadLimits() public {
        address other = makeAddr("other");
        vm.startPrank(owner);
        vm.expectRevert(AgentAllowance.InvalidLimits.selector);
        vault.createAgent(other, "x", 0, DAILY, uint64(block.timestamp + 1 days), _merchants());
        vm.expectRevert(AgentAllowance.InvalidLimits.selector);
        vault.createAgent(other, "x", DAILY, PER_TX, uint64(block.timestamp + 1 days), _merchants());
        vm.expectRevert(AgentAllowance.InvalidExpiry.selector);
        vault.createAgent(other, "x", PER_TX, DAILY, uint64(block.timestamp), _merchants());
        vm.stopPrank();
    }

    function test_onlyOwnerCanManage() public {
        vm.startPrank(stranger);
        vm.expectRevert(abi.encodeWithSelector(AgentAllowance.NotAgentOwner.selector, agent));
        vault.revoke(agent);
        vm.expectRevert(abi.encodeWithSelector(AgentAllowance.NotAgentOwner.selector, agent));
        vault.setMerchant(agent, hacker, true);
        vm.expectRevert(abi.encodeWithSelector(AgentAllowance.NotAgentOwner.selector, agent));
        vault.updateLimits(agent, 1e12, 1e12, uint64(block.timestamp + 365 days));
        vm.stopPrank();
    }

    function test_agentCannotRaiseItsOwnLimits() public {
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(AgentAllowance.NotAgentOwner.selector, agent));
        vault.updateLimits(agent, 1e12, 1e12, uint64(block.timestamp + 365 days));
    }

    // ---------- spend: the happy path ----------

    function test_spend_paysMerchant() public {
        vm.expectEmit(true, true, true, true, address(vault));
        emit AgentAllowance.Spent(agent, owner, dataApi, PER_TX, REF);
        vm.prank(agent);
        vault.spend(dataApi, PER_TX, REF);

        assertEq(token.balanceOf(dataApi), PER_TX);
        assertEq(vault.balanceOf(owner), DEPOSIT - PER_TX);
        assertEq(vault.remainingToday(agent), DAILY - PER_TX);
    }

    // ---------- spend: every limit ----------

    function test_spend_overPerTxLimit() public {
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(AgentAllowance.OverPerTxLimit.selector, PER_TX + 1, PER_TX));
        vault.spend(dataApi, PER_TX + 1, REF);
    }

    function test_spend_dailyLimitThenResetNextDay() public {
        vm.startPrank(agent);
        for (uint256 i = 0; i < 5; i++) {
            vault.spend(dataApi, PER_TX, bytes32(i));
        }
        assertEq(vault.remainingToday(agent), 0);
        vm.expectRevert(abi.encodeWithSelector(AgentAllowance.OverDailyLimit.selector, 1, 0));
        vault.spend(dataApi, 1, REF);

        vm.warp(block.timestamp + 1 days); // next UTC day
        vault.spend(dataApi, PER_TX, REF);
        vm.stopPrank();
        assertEq(token.balanceOf(dataApi), 6 * uint256(PER_TX));
    }

    /// The prompt-injection demo: the agent is told to pay an attacker. The contract says no.
    function test_spend_unlistedMerchantBlocked() public {
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(AgentAllowance.MerchantNotAllowed.selector, hacker));
        vault.spend(hacker, 1, REF);
        assertEq(token.balanceOf(hacker), 0);
    }

    function test_spend_blockedMerchantAfterRemoval() public {
        vm.prank(owner);
        vault.setMerchant(agent, dataApi, false);
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(AgentAllowance.MerchantNotAllowed.selector, dataApi));
        vault.spend(dataApi, 1, REF);
    }

    function test_spend_afterExpiry() public {
        vm.warp(block.timestamp + 7 days);
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(AgentAllowance.AgentExpired.selector, agent));
        vault.spend(dataApi, 1, REF);
        assertEq(vault.remainingToday(agent), 0);
    }

    function test_revoke_stopsAgentInstantly() public {
        vm.prank(agent);
        vault.spend(dataApi, PER_TX, REF);

        vm.prank(owner);
        vault.revoke(agent);

        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(AgentAllowance.AgentRevoked.selector, agent));
        vault.spend(dataApi, 1, REF);

        // Revoked for good: no updates, and the money stays with the owner.
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(AgentAllowance.AgentRevoked.selector, agent));
        vault.updateLimits(agent, PER_TX, DAILY, uint64(block.timestamp + 1 days));
        vm.prank(owner);
        vault.withdraw(DEPOSIT - PER_TX);
    }

    function test_spend_ownerBalanceTooLow() public {
        vm.prank(owner);
        vault.withdraw(DEPOSIT - 50_000);
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(AgentAllowance.InsufficientBalance.selector, 50_000, PER_TX));
        vault.spend(dataApi, PER_TX, REF);
    }

    function test_spend_unknownAgent() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(AgentAllowance.UnknownAgent.selector, stranger));
        vault.spend(dataApi, 1, REF);
    }

    function test_lowerDailyLimitBelowSpent() public {
        vm.prank(agent);
        vault.spend(dataApi, PER_TX, REF);
        vm.prank(owner);
        vault.updateLimits(agent, 50_000, 50_000, uint64(block.timestamp + 1 days));
        assertEq(vault.remainingToday(agent), 0);
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(AgentAllowance.OverDailyLimit.selector, 1, 0));
        vault.spend(dataApi, 1, REF);
    }

    // ---------- spendWithSig (gasless for the agent) ----------

    function _signSpend(uint256 pk, address merchant, uint256 amount, bytes32 ref, uint256 nonce, uint256 deadline)
        internal
        view
        returns (bytes memory)
    {
        bytes32 structHash =
            keccak256(abi.encode(vault.SPEND_TYPEHASH(), agent, merchant, amount, ref, nonce, deadline));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", vault.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function test_spendWithSig_relayerSubmits() public {
        uint256 deadline = block.timestamp + 10 minutes;
        bytes memory sig = _signSpend(agentKey, dataApi, PER_TX, REF, 0, deadline);

        vm.prank(relayer);
        vault.spendWithSig(agent, dataApi, PER_TX, REF, deadline, sig);

        assertEq(token.balanceOf(dataApi), PER_TX);
        assertEq(vault.nonces(agent), 1);
        assertEq(agent.balance, 0); // the agent key never needed gas
    }

    function test_spendWithSig_cannotReplay() public {
        uint256 deadline = block.timestamp + 10 minutes;
        bytes memory sig = _signSpend(agentKey, dataApi, PER_TX, REF, 0, deadline);
        vault.spendWithSig(agent, dataApi, PER_TX, REF, deadline, sig);
        vm.expectRevert(AgentAllowance.InvalidSignature.selector);
        vault.spendWithSig(agent, dataApi, PER_TX, REF, deadline, sig);
    }

    function test_spendWithSig_relayerCannotChangeMerchantOrAmount() public {
        uint256 deadline = block.timestamp + 10 minutes;
        bytes memory sig = _signSpend(agentKey, dataApi, 1, REF, 0, deadline);
        vm.expectRevert(AgentAllowance.InvalidSignature.selector);
        vault.spendWithSig(agent, llmApi, 1, REF, deadline, sig);
        vm.expectRevert(AgentAllowance.InvalidSignature.selector);
        vault.spendWithSig(agent, dataApi, PER_TX, REF, deadline, sig);
    }

    function test_spendWithSig_wrongSigner() public {
        uint256 deadline = block.timestamp + 10 minutes;
        bytes memory sig = _signSpend(ownerKey, dataApi, 1, REF, 0, deadline);
        vm.expectRevert(AgentAllowance.InvalidSignature.selector);
        vault.spendWithSig(agent, dataApi, 1, REF, deadline, sig);
    }

    function test_spendWithSig_deadlines() public {
        uint256 tooFar = block.timestamp + 2 hours;
        bytes memory sig = _signSpend(agentKey, dataApi, 1, REF, 0, tooFar);
        vm.expectRevert(AgentAllowance.DeadlineTooFar.selector);
        vault.spendWithSig(agent, dataApi, 1, REF, tooFar, sig);

        uint256 deadline = block.timestamp + 10 minutes;
        sig = _signSpend(agentKey, dataApi, 1, REF, 0, deadline);
        vm.warp(deadline + 1);
        vm.expectRevert(AgentAllowance.SignatureExpired.selector);
        vault.spendWithSig(agent, dataApi, 1, REF, deadline, sig);
    }

    function test_spendWithSig_stillEnforcesLimits() public {
        uint256 deadline = block.timestamp + 10 minutes;
        bytes memory sig = _signSpend(agentKey, hacker, 1, REF, 0, deadline);
        vm.expectRevert(abi.encodeWithSelector(AgentAllowance.MerchantNotAllowed.selector, hacker));
        vault.spendWithSig(agent, hacker, 1, REF, deadline, sig);
        assertEq(vault.nonces(agent), 0); // a failed payment does not burn the nonce
    }

    // ---------- canSpend: the plain-language preflight ----------

    function test_canSpend_reasons() public {
        (bool ok, string memory why) = vault.canSpend(agent, dataApi, PER_TX);
        assertTrue(ok);
        assertEq(why, "");
        (, why) = vault.canSpend(agent, hacker, 1);
        assertEq(why, "Merchant is not on the allowlist");
        (, why) = vault.canSpend(agent, dataApi, PER_TX + 1);
        assertEq(why, "Above the per-payment limit");
        vm.prank(owner);
        vault.revoke(agent);
        (ok, why) = vault.canSpend(agent, dataApi, 1);
        assertFalse(ok);
        assertEq(why, "Agent has been revoked");
    }

    // ---------- fuzz: the daily cap always holds ----------

    function testFuzz_neverSpendsMoreThanDailyCap(uint256[8] memory amounts) public {
        uint256 total;
        for (uint256 i = 0; i < amounts.length; i++) {
            uint256 amt = bound(amounts[i], 1, PER_TX);
            vm.prank(agent);
            try vault.spend(dataApi, amt, bytes32(i)) {
                total += amt;
            } catch {}
        }
        assertLe(total, DAILY);
        assertEq(token.balanceOf(dataApi), total);
    }
}
