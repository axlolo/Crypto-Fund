// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {FundTestBase} from "./utils/FundTestBase.sol";
import {Fund} from "../src/Fund.sol";

contract FundTest is FundTestBase {
    // --- subscriptions --------------------------------------------------------

    function test_RequestSubscribeEscrowsUsdc() public {
        uint256 id = _subscribe(alice, 1_000e6);

        assertEq(usdc.balanceOf(address(fund)), 1_000e6);
        assertEq(fund.pendingSubscriptionUsdc(), 1_000e6);
        assertEq(token.balanceOf(alice), 0, "no shares until processed");

        Fund.Request memory r = fund.getRequest(id);
        assertEq(r.investor, alice);
        assertEq(uint8(r.kind), uint8(Fund.Kind.Subscribe));
        assertEq(uint8(r.status), uint8(Fund.Status.Pending));
        assertEq(r.amount, 1_000e6);
    }

    function test_ProcessSubscriptionMintsAtNav() public {
        uint256 id = _subscribe(alice, 1_000e6);
        _postNav(NAV_1);
        _process(id);

        assertEq(token.balanceOf(alice), 1_000e18);
        assertEq(fund.pendingSubscriptionUsdc(), 0);
        assertEq(fund.availableLiquidity(), 1_000e6, "escrow became fund cash");
        assertEq(uint8(fund.getRequest(id).status), uint8(Fund.Status.Processed));
        assertEq(fund.getRequest(id).settled, 1_000e18);
    }

    function test_HigherNavMintsFewerShares() public {
        uint256 id = _subscribe(alice, 1_020e6);
        _postNav(1.02e18);
        _process(id);
        assertEq(token.balanceOf(alice), 1_000e18);
    }

    /// The headline flow: subscribe at $1.00, the fund earns 1%, redeem at $1.01.
    function test_FullCycle_SubscribeEarnRedeem() public {
        uint256 shares = _subscribeAndSettle(alice, 1_000e6);
        assertEq(shares, 1_000e18);

        // The fund's T-bills earn interest off-chain; the custodian sends it back.
        usdc.mint(address(fund), 10e6);
        _postNav(1.01e18);

        uint256 id = _redeem(alice, shares);
        assertEq(token.balanceOf(address(fund)), shares, "shares escrowed");

        _postNav(1.01e18);
        _process(id);

        assertEq(usdc.balanceOf(alice), 1_010e6);
        assertEq(token.balanceOf(alice), 0);
        assertEq(token.totalSupply(), 0, "escrowed shares burned");
        assertEq(fund.pendingRedemptionShares(), 0);
    }

    function test_ProcessBatch() public {
        uint256 a = _subscribe(alice, 100e6);
        uint256 b = _subscribe(bob, 200e6);
        _postNav(NAV_1);

        vm.prank(transferAgent);
        fund.process(_ids(a, b));

        assertEq(token.balanceOf(alice), 100e18);
        assertEq(token.balanceOf(bob), 200e18);
    }

    // --- forward pricing and staleness ---------------------------------------

    /// A request can't fill at a NAV the investor already knew when they placed it.
    function test_RevertWhen_NavNotPostedAfterRequest() public {
        uint256 id = _subscribe(alice, 1_000e6);

        vm.prank(transferAgent);
        vm.expectRevert(abi.encodeWithSelector(Fund.NavNotAfterRequest.selector, id));
        fund.process(_ids(id));
    }

    function test_RevertWhen_NavPostedSameBlockAsRequest() public {
        vm.warp(vm.getBlockTimestamp() + MIN_NAV_INTERVAL);
        uint256 id = _subscribe(alice, 1_000e6);
        vm.prank(navAgent);
        fund.postNav(NAV_1);

        vm.prank(transferAgent);
        vm.expectRevert(abi.encodeWithSelector(Fund.NavNotAfterRequest.selector, id));
        fund.process(_ids(id));
    }

    function test_RevertWhen_NavStale() public {
        uint256 id = _subscribe(alice, 1_000e6);
        _postNav(NAV_1);
        uint64 postedAt = fund.navUpdatedAt();

        vm.warp(vm.getBlockTimestamp() + MAX_NAV_AGE + 1);
        vm.prank(transferAgent);
        vm.expectRevert(abi.encodeWithSelector(Fund.NavStale.selector, postedAt));
        fund.process(_ids(id));
    }

    // --- eligibility ----------------------------------------------------------

    function test_RevertWhen_UnapprovedRequestsSubscribe() public {
        usdc.mint(carol, 100e6);
        vm.startPrank(carol);
        usdc.approve(address(fund), 100e6);
        vm.expectRevert(abi.encodeWithSelector(Fund.NotVerified.selector, carol));
        fund.requestSubscribe(100e6);
        vm.stopPrank();
    }

    function test_RevertWhen_FrozenRequestsSubscribe() public {
        vm.prank(tokenAgent);
        token.setFrozen(alice, true);

        usdc.mint(alice, 100e6);
        vm.startPrank(alice);
        usdc.approve(address(fund), 100e6);
        vm.expectRevert(abi.encodeWithSelector(Fund.AccountFrozen.selector, alice));
        fund.requestSubscribe(100e6);
        vm.stopPrank();
    }

    /// Eligibility is re-checked at settlement, not just at request time.
    function test_RevertWhen_InvestorFrozenWhileRequestPending() public {
        uint256 id = _subscribe(alice, 100e6);
        vm.prank(tokenAgent);
        token.setFrozen(alice, true);
        _postNav(NAV_1);

        vm.prank(transferAgent);
        vm.expectRevert(abi.encodeWithSelector(Fund.AccountFrozen.selector, alice));
        fund.process(_ids(id));
    }

    function test_RevertWhen_ApprovalExpiresWhileRequestPending() public {
        uint256 id = _subscribe(alice, 100e6);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        vm.prank(admin);
        fund.adminSetNav(NAV_1); // keep the NAV fresh so expiry is the only problem

        vm.prank(transferAgent);
        vm.expectRevert(abi.encodeWithSelector(Fund.NotVerified.selector, alice));
        fund.process(_ids(id));
    }

    /// The transfer agent's way out when a request can't be filled: reject and refund.
    function test_RejectRefundsSubscription() public {
        uint256 id = _subscribe(alice, 100e6);
        vm.prank(compliance);
        registry.revokeInvestor(alice);

        vm.prank(transferAgent);
        fund.reject(id, "kyc lapsed");

        assertEq(usdc.balanceOf(alice), 100e6);
        assertEq(fund.pendingSubscriptionUsdc(), 0);
        assertEq(fund.totalSubscribed(), 0);
        assertEq(uint8(fund.getRequest(id).status), uint8(Fund.Status.Rejected));
    }

    function test_RejectReturnsRedemptionShares() public {
        uint256 shares = _subscribeAndSettle(alice, 100e6);
        uint256 id = _redeem(alice, shares);

        vm.prank(transferAgent);
        fund.reject(id, "manual review");

        assertEq(token.balanceOf(alice), shares);
        assertEq(fund.pendingRedemptionShares(), 0);
    }

    // --- cancel ---------------------------------------------------------------

    function test_CancelSubscriptionRefunds() public {
        uint256 id = _subscribe(alice, 100e6);
        vm.prank(alice);
        fund.cancel(id);

        assertEq(usdc.balanceOf(alice), 100e6);
        assertEq(fund.pendingSubscriptionUsdc(), 0);
        assertEq(uint8(fund.getRequest(id).status), uint8(Fund.Status.Cancelled));
    }

    function test_CancelRedemptionReturnsShares() public {
        uint256 shares = _subscribeAndSettle(alice, 100e6);
        uint256 id = _redeem(alice, shares);
        vm.prank(alice);
        fund.cancel(id);

        assertEq(token.balanceOf(alice), shares);
        assertEq(token.balanceOf(address(fund)), 0);
    }

    function test_CancelWorksWhileFundPaused() public {
        uint256 id = _subscribe(alice, 100e6);
        vm.prank(pauser);
        fund.pause();

        vm.prank(alice);
        fund.cancel(id);
        assertEq(usdc.balanceOf(alice), 100e6);
    }

    function test_RevertWhen_CancelBySomeoneElse() public {
        uint256 id = _subscribe(alice, 100e6);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(Fund.NotRequestOwner.selector, id));
        fund.cancel(id);
    }

    function test_RevertWhen_CancelAfterProcessing() public {
        uint256 id = _subscribe(alice, 100e6);
        _postNav(NAV_1);
        _process(id);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Fund.NotPending.selector, id));
        fund.cancel(id);
    }

    function test_RevertWhen_ProcessTwice() public {
        uint256 id = _subscribe(alice, 100e6);
        _postNav(NAV_1);
        _process(id);

        vm.prank(transferAgent);
        vm.expectRevert(abi.encodeWithSelector(Fund.NotPending.selector, id));
        fund.process(_ids(id));
    }

    function test_RevertWhen_UnknownRequestId() public {
        vm.prank(transferAgent);
        vm.expectRevert(abi.encodeWithSelector(Fund.NotPending.selector, 99));
        fund.process(_ids(99));
    }

    // --- limits ---------------------------------------------------------------

    function test_RevertWhen_BelowMinimumSubscription() public {
        usdc.mint(alice, 0.5e6);
        vm.startPrank(alice);
        usdc.approve(address(fund), 0.5e6);
        vm.expectRevert(abi.encodeWithSelector(Fund.BelowMinimum.selector, 0.5e6, MIN_SUB));
        fund.requestSubscribe(0.5e6);
        vm.stopPrank();
    }

    /// The $20 mainnet-demo configuration.
    function test_DepositCapIsEnforced() public {
        fund = _deployFund(20e6);

        _subscribe(alice, 15e6);
        uint256 id = _subscribe(bob, 5e6);

        usdc.mint(alice, 1e6);
        vm.startPrank(alice);
        usdc.approve(address(fund), 1e6);
        vm.expectRevert(abi.encodeWithSelector(Fund.DepositCapExceeded.selector, 1e6, 0));
        fund.requestSubscribe(1e6);
        vm.stopPrank();

        // A cancelled request frees its room under the cap.
        vm.prank(bob);
        fund.cancel(id);
        _subscribe(alice, 5e6);
        assertEq(fund.totalSubscribed(), 20e6);
    }

    // --- liquidity and custody -------------------------------------------------

    function test_SweepCannotTouchEscrow() public {
        _subscribeAndSettle(alice, 1_000e6); // 1,000 USDC now belongs to the fund
        _subscribe(bob, 500e6); // 500 USDC pending, still bob's

        assertEq(fund.availableLiquidity(), 1_000e6);

        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(Fund.InsufficientLiquidity.selector, 1_001e6, 1_000e6));
        fund.sweepToCustodian(1_001e6);

        vm.prank(admin);
        fund.sweepToCustodian(1_000e6);
        assertEq(usdc.balanceOf(custodian), 1_000e6);
        assertEq(usdc.balanceOf(address(fund)), 500e6);
    }

    /// Redemptions can't be paid out of other investors' pending subscriptions.
    function test_RevertWhen_RedemptionExceedsLiquidity() public {
        uint256 shares = _subscribeAndSettle(alice, 1_000e6);
        vm.prank(admin);
        fund.sweepToCustodian(1_000e6);

        _subscribe(bob, 2_000e6); // plenty of USDC in the contract, but it's escrow
        uint256 id = _redeem(alice, shares);
        _postNav(NAV_1);

        vm.prank(transferAgent);
        vm.expectRevert(abi.encodeWithSelector(Fund.InsufficientLiquidity.selector, 1_000e6, 0));
        fund.process(_ids(id));

        // Custodian sells T-bills and wires the cash back; now it settles.
        vm.prank(custodian);
        IERC20(address(usdc)).transfer(address(fund), 1_000e6);
        _process(id);
        assertEq(usdc.balanceOf(alice), 1_000e6);
    }

    // --- pause ----------------------------------------------------------------

    function test_RevertWhen_RequestWhilePaused() public {
        vm.prank(pauser);
        fund.pause();

        usdc.mint(alice, 100e6);
        vm.startPrank(alice);
        usdc.approve(address(fund), 100e6);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        fund.requestSubscribe(100e6);
        vm.stopPrank();
    }

    function test_RevertWhen_ProcessWhilePaused() public {
        uint256 id = _subscribe(alice, 100e6);
        _postNav(NAV_1);
        vm.prank(pauser);
        fund.pause();

        vm.prank(transferAgent);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        fund.process(_ids(id));
    }

    /// Pausing the token stops settlement too, since minting goes through the token.
    function test_RevertWhen_TokenPausedDuringProcess() public {
        uint256 id = _subscribe(alice, 100e6);
        _postNav(NAV_1);
        vm.prank(pauser);
        token.pause();

        vm.prank(transferAgent);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        fund.process(_ids(id));
    }
}
