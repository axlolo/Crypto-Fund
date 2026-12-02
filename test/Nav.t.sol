// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FundTestBase} from "./utils/FundTestBase.sol";
import {Fund} from "../src/Fund.sol";

contract NavTest is FundTestBase {
    function test_InitialNav() public view {
        assertEq(fund.nav(), NAV_1);
        assertEq(fund.navUpdatedAt(), vm.getBlockTimestamp());
        assertFalse(fund.isNavStale());
    }

    function test_PostNavWithinBound() public {
        _postNav(1.02e18); // exactly +2%
        assertEq(fund.nav(), 1.02e18);
        assertEq(fund.navUpdatedAt(), vm.getBlockTimestamp());
    }

    function test_PostNavAtLowerBound() public {
        _postNav(0.98e18); // exactly -2%
        assertEq(fund.nav(), 0.98e18);
    }

    function test_RevertWhen_NavIncreaseTooLarge() public {
        vm.warp(vm.getBlockTimestamp() + MIN_NAV_INTERVAL);
        vm.prank(navAgent);
        vm.expectRevert(abi.encodeWithSelector(Fund.NavChangeTooLarge.selector, NAV_1, 1.0201e18));
        fund.postNav(1.0201e18);
    }

    function test_RevertWhen_NavDecreaseTooLarge() public {
        vm.warp(vm.getBlockTimestamp() + MIN_NAV_INTERVAL);
        vm.prank(navAgent);
        vm.expectRevert(abi.encodeWithSelector(Fund.NavChangeTooLarge.selector, NAV_1, 0.9799e18));
        fund.postNav(0.9799e18);
    }

    function test_RevertWhen_NavZero() public {
        vm.warp(vm.getBlockTimestamp() + MIN_NAV_INTERVAL);
        vm.prank(navAgent);
        vm.expectRevert(Fund.ZeroAmount.selector);
        fund.postNav(0);
    }

    function test_RevertWhen_PostNavTooSoon() public {
        uint256 nextAllowed = vm.getBlockTimestamp() + MIN_NAV_INTERVAL;
        vm.warp(nextAllowed - 1);
        vm.prank(navAgent);
        vm.expectRevert(abi.encodeWithSelector(Fund.NavUpdateTooSoon.selector, nextAllowed));
        fund.postNav(NAV_1);
    }

    /// With a 2% cap and a 1-hour interval, a compromised NAV key can move the price at
    /// most 2% per hour. Monitoring has that long to notice and pause.
    function test_NavDriftIsRateLimited() public {
        _postNav(1.02e18);
        uint256 nextAllowed = vm.getBlockTimestamp() + MIN_NAV_INTERVAL;

        vm.prank(navAgent);
        vm.expectRevert(abi.encodeWithSelector(Fund.NavUpdateTooSoon.selector, nextAllowed));
        fund.postNav(1.04e18);
    }

    function test_NavBecomesStaleAfterMaxAge() public {
        vm.warp(vm.getBlockTimestamp() + MAX_NAV_AGE);
        assertFalse(fund.isNavStale());
        vm.warp(vm.getBlockTimestamp() + 1);
        assertTrue(fund.isNavStale());
    }

    function test_AdminSetNavBypassesBoundsAndInterval() public {
        vm.prank(admin);
        fund.adminSetNav(0.5e18);
        assertEq(fund.nav(), 0.5e18);
    }

    function test_PostNavEmitsEvent() public {
        vm.warp(vm.getBlockTimestamp() + MIN_NAV_INTERVAL);
        vm.expectEmit(address(fund));
        emit Fund.NavPosted(NAV_1, 1.01e18, uint64(vm.getBlockTimestamp()), false);
        vm.prank(navAgent);
        fund.postNav(1.01e18);
    }

    function test_SetNavConfig() public {
        vm.prank(admin);
        fund.setNavConfig(50, 2 days, 0);
        assertEq(fund.maxDeviationBps(), 50);
        assertEq(fund.maxNavAge(), 2 days);
        assertEq(fund.minNavUpdateInterval(), 0);

        vm.prank(navAgent);
        vm.expectRevert(abi.encodeWithSelector(Fund.NavChangeTooLarge.selector, NAV_1, 1.006e18));
        fund.postNav(1.006e18);
    }
}
