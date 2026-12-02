// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FundTestBase} from "../utils/FundTestBase.sol";
import {FundHandler} from "./FundHandler.sol";
import {Fund} from "../../src/Fund.sol";

/// Properties that must hold after any sequence of actions the handler can produce.
contract FundInvariantsTest is FundTestBase {
    FundHandler handler;
    address dave = makeAddr("dave");

    function setUp() public override {
        super.setUp();

        // Shorter approvals than the unit tests so some expire during a run.
        vm.startPrank(compliance);
        registry.setInvestor(alice, "US", uint64(vm.getBlockTimestamp() + 90 days));
        registry.setInvestor(bob, "GB", uint64(vm.getBlockTimestamp() + 90 days));
        registry.setInvestor(dave, "SG", uint64(vm.getBlockTimestamp() + 90 days));
        vm.stopPrank();

        address[] memory investors = new address[](3);
        investors[0] = alice;
        investors[1] = bob;
        investors[2] = dave;

        handler = new FundHandler(
            FundHandler.Setup({
                fund: fund,
                admin: admin,
                compliance: compliance,
                navAgent: navAgent,
                transferAgent: transferAgent,
                tokenAgent: tokenAgent,
                investors: investors,
                outsider: carol
            })
        );

        targetContract(address(handler));
    }

    /// Shares can't appear or disappear outside of mint and burn. The tracked wallets
    /// are the only ones that can ever hold shares, so their balances must add up to
    /// the total supply.
    function invariant_TotalSupplyEqualsSumOfBalances() public view {
        uint256 sum = token.balanceOf(address(fund)) + token.balanceOf(carol);
        for (uint256 i = 0; i < handler.investorCount(); i++) {
            sum += token.balanceOf(handler.investors(i));
        }
        assertEq(token.totalSupply(), sum);
    }

    /// A wallet that was never approved never ends up holding shares, and no transfer
    /// ever succeeded into a wallet that wasn't eligible at that moment.
    ///
    /// Note the wording: an investor whose approval *expires* while holding shares
    /// still holds them. The rule is "never receive", not "never hold". Shares can't
    /// be confiscated automatically; they're stuck until renewal or a forced transfer.
    function invariant_UnapprovedWalletsNeverReceiveShares() public view {
        assertEq(token.balanceOf(carol), 0);
        assertEq(handler.ghostBadTransfers(), 0);
    }

    /// Every pending subscription is fully backed by USDC in the contract. Sweeps and
    /// redemption payouts can never dip into investors' escrow.
    function invariant_EscrowedUsdcIsAlwaysBacked() public view {
        assertGe(usdc.balanceOf(address(fund)), fund.pendingSubscriptionUsdc());
    }

    /// Every pending redemption is backed by shares held in escrow.
    function invariant_EscrowedSharesMatchPendingRedemptions() public view {
        assertEq(token.balanceOf(address(fund)), fund.pendingRedemptionShares());
    }

    /// The running totals the contract keeps agree with a recount from the request log.
    function invariant_PendingTotalsMatchRequestLog() public view {
        uint256 subs;
        uint256 reds;
        uint256 n = fund.requestCount();
        for (uint256 id = 0; id < n; id++) {
            Fund.Request memory r = fund.getRequest(id);
            if (r.status != Fund.Status.Pending) continue;
            if (r.kind == Fund.Kind.Subscribe) subs += r.amount;
            else reds += r.amount;
        }
        assertEq(fund.pendingSubscriptionUsdc(), subs);
        assertEq(fund.pendingRedemptionShares(), reds);
        assertEq(handler.pendingCount(), _countPending(n));
    }

    function _countPending(uint256 n) internal view returns (uint256 count) {
        for (uint256 id = 0; id < n; id++) {
            if (fund.getRequest(id).status == Fund.Status.Pending) count++;
        }
    }

    /// NAV always stays positive.
    function invariant_NavIsPositive() public view {
        assertGt(fund.nav(), 0);
    }
}
