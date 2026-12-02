// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FundTestBase} from "./utils/FundTestBase.sol";
import {Fund} from "../src/Fund.sol";

/// Fuzz tests for share pricing. The question each one asks: is there any input where
/// rounding lets someone take value from the fund?
contract FundMathFuzzTest is FundTestBase {
    // A money market fund's NAV sits near $1.00. A wide range keeps the tests honest.
    uint256 constant MIN_NAV = 0.5e18;
    uint256 constant MAX_NAV = 2e18;
    uint256 constant MAX_USDC = 1e15; // $1 billion

    function _setNav(uint256 newNav) internal {
        vm.prank(admin);
        fund.adminSetNav(newNav);
    }

    /// Subscribe then immediately redeem at the same NAV: you get back at most what you
    /// put in, and lose at most 1 unit of USDC (0.000001 USDC) to rounding.
    function testFuzz_RoundTripNeverProfits(uint256 usdcIn, uint256 navValue) public {
        usdcIn = bound(usdcIn, 1, MAX_USDC);
        _setNav(bound(navValue, MIN_NAV, MAX_NAV));

        uint256 sharesOut = fund.previewSubscribe(usdcIn);
        uint256 usdcBack = fund.previewRedeem(sharesOut);

        assertLe(usdcBack, usdcIn, "round trip created value");
        assertGe(usdcBack + 1, usdcIn, "round trip lost more than dust");
    }

    /// Splitting an order into two can't earn more shares than placing it once.
    /// floor(a) + floor(b) <= floor(a + b), so the house keeps the dust either way.
    function testFuzz_SplittingOrderDoesNotHelp(uint256 a, uint256 b, uint256 navValue) public {
        a = bound(a, 1, MAX_USDC);
        b = bound(b, 1, MAX_USDC);
        _setNav(bound(navValue, MIN_NAV, MAX_NAV));

        assertLe(fund.previewSubscribe(a) + fund.previewSubscribe(b), fund.previewSubscribe(a + b));
    }

    function testFuzz_MoreUsdcNeverFewerShares(uint256 a, uint256 b, uint256 navValue) public {
        a = bound(a, 0, MAX_USDC);
        b = bound(b, a, MAX_USDC);
        _setNav(bound(navValue, MIN_NAV, MAX_NAV));

        assertLe(fund.previewSubscribe(a), fund.previewSubscribe(b));
    }

    function testFuzz_HigherNavNeverMoreShares(uint256 usdcIn, uint256 navLow, uint256 navHigh) public {
        usdcIn = bound(usdcIn, 1, MAX_USDC);
        navLow = bound(navLow, MIN_NAV, MAX_NAV);
        navHigh = bound(navHigh, navLow, MAX_NAV);

        _setNav(navLow);
        uint256 atLow = fund.previewSubscribe(usdcIn);
        _setNav(navHigh);
        uint256 atHigh = fund.previewSubscribe(usdcIn);

        assertLe(atHigh, atLow);
    }

    /// `postNav` accepts a new value if and only if it's within maxDeviationBps of the
    /// current one. Checked against an independent formula.
    function testFuzz_NavDeviationBoundary(uint256 currentNav, uint256 newNav) public {
        currentNav = bound(currentNav, MIN_NAV, MAX_NAV);
        newNav = bound(newNav, 1, MAX_NAV * 2);
        _setNav(currentNav);
        vm.warp(vm.getBlockTimestamp() + MIN_NAV_INTERVAL);

        uint256 diff = newNav > currentNav ? newNav - currentNav : currentNav - newNav;
        bool shouldPass = diff * 10_000 <= currentNav * MAX_DEV_BPS;

        if (!shouldPass) {
            vm.expectRevert(abi.encodeWithSelector(Fund.NavChangeTooLarge.selector, currentNav, newNav));
        }
        vm.prank(navAgent);
        fund.postNav(newNav);

        assertEq(fund.nav(), shouldPass ? newNav : currentNav);
    }

    /// The full on-chain flow, not just the preview math: real escrow, mint, burn and
    /// payout, at fuzzed NAVs for the subscription and the redemption.
    function testFuzz_SettledRoundTrip(uint256 usdcIn, uint256 navIn, uint256 navOut) public {
        usdcIn = bound(usdcIn, MIN_SUB, 1e12);
        navIn = bound(navIn, MIN_NAV, MAX_NAV);
        navOut = bound(navOut, MIN_NAV, MAX_NAV);

        uint256 subId = _subscribe(alice, usdcIn);
        vm.warp(vm.getBlockTimestamp() + 1);
        _setNav(navIn);
        _process(subId);
        uint256 shares = token.balanceOf(alice);

        // Make sure the fund has enough cash for any NAV move, like a custodian would.
        usdc.mint(address(fund), 4 * usdcIn); // worst case: in at 0.5, out at 2.0

        uint256 redId = _redeem(alice, shares);
        vm.warp(vm.getBlockTimestamp() + 1);
        _setNav(navOut);
        _process(redId);

        // What alice gets is her shares valued at the exit NAV, rounded down.
        uint256 expected = (shares * navOut) / 1e30;
        assertEq(usdc.balanceOf(alice), expected);
        // And her shares were worth no more than what she paid at the entry NAV.
        assertLe((shares * navIn) / 1e30, usdcIn);
        assertEq(token.totalSupply(), 0);
    }
}
