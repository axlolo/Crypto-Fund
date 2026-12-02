// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {InvestorRegistry} from "../../src/InvestorRegistry.sol";
import {FundToken} from "../../src/FundToken.sol";
import {Fund} from "../../src/Fund.sol";
import {MockUSDC} from "../../src/mocks/MockUSDC.sol";

/// Drives the system through random sequences of realistic actions for invariant
/// testing. Each action checks its own preconditions and returns early if they aren't
/// met, so every call that reaches the contracts is expected to succeed (the suite runs
/// with fail_on_revert = true). The one exception is `transfer`, which deliberately
/// tries forbidden transfers and records any that get through.
contract FundHandler is Test {
    Fund public fund;
    FundToken public token;
    InvestorRegistry public registry;
    MockUSDC public usdc;

    address public admin;
    address public compliance;
    address public navAgent;
    address public transferAgent;
    address public tokenAgent;

    address[] public investors; // start approved, may be revoked/frozen/expire
    address public outsider; // never approved

    uint256[] public pendingIds;

    // Ghost variable: counts transfers that succeeded to a wallet that wasn't allowed to
    // receive at that moment. Must stay zero.
    uint256 public ghostBadTransfers;

    uint256 public calls;

    struct Setup {
        Fund fund;
        address admin;
        address compliance;
        address navAgent;
        address transferAgent;
        address tokenAgent;
        address[] investors;
        address outsider;
    }

    constructor(Setup memory s) {
        fund = s.fund;
        token = s.fund.shares();
        registry = s.fund.registry();
        usdc = MockUSDC(address(s.fund.usdc()));
        admin = s.admin;
        compliance = s.compliance;
        navAgent = s.navAgent;
        transferAgent = s.transferAgent;
        tokenAgent = s.tokenAgent;
        investors = s.investors;
        outsider = s.outsider;
    }

    // --- investor actions ---------------------------------------------------

    function subscribe(uint256 seed, uint256 amount) external {
        address who = _investor(seed);
        if (!_eligible(who)) return;
        amount = bound(amount, fund.minSubscription(), 5_000e6);

        usdc.mint(who, amount);
        vm.startPrank(who);
        usdc.approve(address(fund), amount);
        pendingIds.push(fund.requestSubscribe(amount));
        vm.stopPrank();
        calls++;
    }

    function redeem(uint256 seed, uint256 amount) external {
        address who = _investor(seed);
        uint256 bal = token.balanceOf(who);
        if (bal == 0 || !_eligible(who)) return;
        amount = bound(amount, 1, bal);

        vm.startPrank(who);
        token.approve(address(fund), amount);
        pendingIds.push(fund.requestRedeem(amount));
        vm.stopPrank();
        calls++;
    }

    function cancel(uint256 seed) external {
        (bool found, uint256 idx, Fund.Request memory r) = _pickPending(seed);
        if (!found || !_canRefund(r)) return;

        vm.prank(r.investor);
        fund.cancel(pendingIds[idx]);
        _removePending(idx);
        calls++;
    }

    /// Tries any transfer between any two wallets, including the outsider and frozen or
    /// expired investors. Reverts are expected and swallowed. A success is only allowed
    /// if both sides were eligible.
    function transfer(uint256 fromSeed, uint256 toSeed, uint256 amount) external {
        address from = _anyone(fromSeed);
        address to = _anyone(toSeed);
        uint256 bal = token.balanceOf(from);
        if (bal == 0) return;
        amount = bound(amount, 1, bal);

        bool toAllowed = _eligible(to);
        bool fromAllowed = _eligible(from);

        vm.prank(from);
        try token.transfer(to, amount) {
            if (!toAllowed || !fromAllowed) ghostBadTransfers++;
        } catch {}
        calls++;
    }

    // --- operator actions ---------------------------------------------------

    /// Post a NAV within ±2% of the current one, clamped to a sane range.
    function postNav(int256 deltaBps) external {
        deltaBps = bound(
            deltaBps, -int256(uint256(fund.maxDeviationBps())), int256(uint256(fund.maxDeviationBps()))
        );
        _postNav(deltaBps);
        calls++;
    }

    function process(uint256 seed) external {
        (bool found, uint256 idx, Fund.Request memory r) = _pickPending(seed);
        if (!found || !_eligible(r.investor)) return;

        // Forward pricing and freshness: strike a new NAV if the current one can't be used.
        if (fund.isNavStale() || fund.navUpdatedAt() <= r.createdAt) _postNav(0);

        if (r.kind == Fund.Kind.Redeem) {
            // The custodian returns cash if the fund is short, as it would in practice.
            uint256 owed = fund.previewRedeem(r.amount);
            uint256 available = fund.availableLiquidity();
            if (owed > available) usdc.mint(address(fund), owed - available);
        }

        uint256[] memory ids = new uint256[](1);
        ids[0] = pendingIds[idx];
        vm.prank(transferAgent);
        fund.process(ids);
        _removePending(idx);
        calls++;
    }

    function reject(uint256 seed) external {
        (bool found, uint256 idx, Fund.Request memory r) = _pickPending(seed);
        if (!found || !_canRefund(r)) return;

        vm.prank(transferAgent);
        fund.reject(pendingIds[idx], "handler");
        _removePending(idx);
        calls++;
    }

    function sweep(uint256 amount) external {
        uint256 available = fund.availableLiquidity();
        if (available == 0) return;
        amount = bound(amount, 1, available);

        vm.prank(admin);
        fund.sweepToCustodian(amount);
        calls++;
    }

    // --- compliance actions -------------------------------------------------

    function setFrozen(uint256 seed, bool isFrozen) external {
        vm.prank(tokenAgent);
        token.setFrozen(_investor(seed), isFrozen);
        calls++;
    }

    function revoke(uint256 seed) external {
        vm.prank(compliance);
        registry.revokeInvestor(_investor(seed));
        calls++;
    }

    function renew(uint256 seed) external {
        vm.prank(compliance);
        registry.setInvestor(_investor(seed), "US", uint64(vm.getBlockTimestamp() + 30 days));
        calls++;
    }

    function warp(uint256 secs) external {
        vm.warp(vm.getBlockTimestamp() + bound(secs, 1, 2 days));
        calls++;
    }

    // --- views for the invariant contract -----------------------------------

    function investorCount() external view returns (uint256) {
        return investors.length;
    }

    function pendingCount() external view returns (uint256) {
        return pendingIds.length;
    }

    // --- helpers ------------------------------------------------------------

    function _postNav(int256 deltaBps) internal {
        vm.warp(vm.getBlockTimestamp() + fund.minNavUpdateInterval() + 1);
        uint256 current = fund.nav();
        uint256 step = (current * uint256(deltaBps < 0 ? -deltaBps : deltaBps)) / 10_000;
        uint256 next = deltaBps < 0 ? current - step : current + step;
        if (next < 0.5e18 || next > 2e18) next = current;

        vm.prank(navAgent);
        fund.postNav(next);
    }

    function _eligible(address who) internal view returns (bool) {
        return registry.isVerified(who) && !token.frozen(who);
    }

    /// Refunding a redemption sends shares back through the token's rules, which fails
    /// if the investor is no longer eligible. A subscription refund is plain USDC.
    function _canRefund(Fund.Request memory r) internal view returns (bool) {
        return r.kind == Fund.Kind.Subscribe || _eligible(r.investor);
    }

    function _investor(uint256 seed) internal view returns (address) {
        return investors[seed % investors.length];
    }

    function _anyone(uint256 seed) internal view returns (address) {
        uint256 i = seed % (investors.length + 1);
        return i == investors.length ? outsider : investors[i];
    }

    function _pickPending(uint256 seed) internal view returns (bool, uint256, Fund.Request memory r) {
        if (pendingIds.length == 0) return (false, 0, r);
        uint256 idx = seed % pendingIds.length;
        return (true, idx, fund.getRequest(pendingIds[idx]));
    }

    function _removePending(uint256 idx) internal {
        pendingIds[idx] = pendingIds[pendingIds.length - 1];
        pendingIds.pop();
    }
}
