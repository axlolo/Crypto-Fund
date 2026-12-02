// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {InvestorRegistry} from "../src/InvestorRegistry.sol";
import {FundToken} from "../src/FundToken.sol";

/// Tests the token's transfer rules in isolation. The test contract itself plays the
/// Fund (it holds FUND_ROLE) so it can mint shares directly.
contract FundTokenTest is Test {
    InvestorRegistry registry;
    FundToken token;

    address admin = makeAddr("admin");
    address compliance = makeAddr("compliance");
    address agent = makeAddr("agent");
    address pauser = makeAddr("pauser");

    address alice = makeAddr("alice"); // approved
    address bob = makeAddr("bob"); // approved
    address carol = makeAddr("carol"); // never approved

    function setUp() public {
        registry = new InvestorRegistry(admin);
        token = new FundToken("Fund Share", "FS", registry, admin);

        vm.startPrank(admin);
        registry.grantRole(registry.COMPLIANCE_ROLE(), compliance);
        token.grantRole(token.FUND_ROLE(), address(this));
        token.grantRole(token.AGENT_ROLE(), agent);
        token.grantRole(token.PAUSER_ROLE(), pauser);
        vm.stopPrank();

        vm.startPrank(compliance);
        registry.setInvestor(alice, "US", uint64(vm.getBlockTimestamp() + 365 days));
        registry.setInvestor(bob, "GB", uint64(vm.getBlockTimestamp() + 365 days));
        registry.setInvestor(address(this), "XX", type(uint64).max);
        vm.stopPrank();

        token.mint(alice, 100e18);
    }

    // --- happy path ---------------------------------------------------------

    function test_TransferBetweenApprovedInvestors() public {
        vm.prank(alice);
        token.transfer(bob, 40e18);
        assertEq(token.balanceOf(alice), 60e18);
        assertEq(token.balanceOf(bob), 40e18);
    }

    function test_TransferFromBetweenApprovedInvestors() public {
        vm.prank(alice);
        token.approve(bob, 10e18);
        vm.prank(bob);
        token.transferFrom(alice, bob, 10e18);
        assertEq(token.balanceOf(bob), 10e18);
    }

    // --- allowlist ----------------------------------------------------------

    function test_RevertWhen_TransferToUnapproved() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(FundToken.NotVerified.selector, carol));
        token.transfer(carol, 1e18);
    }

    /// An approved spender can't be used to route shares to an unapproved wallet.
    function test_RevertWhen_TransferFromToUnapproved() public {
        vm.prank(alice);
        token.approve(bob, 10e18);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(FundToken.NotVerified.selector, carol));
        token.transferFrom(alice, carol, 10e18);
    }

    function test_RevertWhen_MintToUnapproved() public {
        vm.expectRevert(abi.encodeWithSelector(FundToken.NotVerified.selector, carol));
        token.mint(carol, 1e18);
    }

    function test_RevertWhen_SenderApprovalExpired() public {
        vm.warp(vm.getBlockTimestamp() + 365 days);
        // Bob's approval was set at the same time, so renew him to isolate alice.
        vm.prank(compliance);
        registry.setInvestor(bob, "GB", uint64(vm.getBlockTimestamp() + 1 days));

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(FundToken.NotVerified.selector, alice));
        token.transfer(bob, 1e18);
    }

    function test_RevertWhen_ReceiverApprovalExpired() public {
        vm.warp(vm.getBlockTimestamp() + 365 days);
        vm.prank(compliance);
        registry.setInvestor(alice, "US", uint64(vm.getBlockTimestamp() + 1 days));

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(FundToken.NotVerified.selector, bob));
        token.transfer(bob, 1e18);
    }

    function test_RevertWhen_SenderRevoked() public {
        vm.prank(compliance);
        registry.revokeInvestor(alice);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(FundToken.NotVerified.selector, alice));
        token.transfer(bob, 1e18);
    }

    /// Revoking approval doesn't wipe the balance. The shares are stuck, not gone.
    function test_RevokedInvestorKeepsBalance() public {
        vm.prank(compliance);
        registry.revokeInvestor(alice);
        assertEq(token.balanceOf(alice), 100e18);
    }

    // --- freeze -------------------------------------------------------------

    function test_RevertWhen_SenderFrozen() public {
        vm.prank(agent);
        token.setFrozen(alice, true);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(FundToken.AccountFrozen.selector, alice));
        token.transfer(bob, 1e18);
    }

    function test_RevertWhen_ReceiverFrozen() public {
        vm.prank(agent);
        token.setFrozen(bob, true);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(FundToken.AccountFrozen.selector, bob));
        token.transfer(bob, 1e18);
    }

    function test_UnfreezeRestoresTransfers() public {
        vm.startPrank(agent);
        token.setFrozen(alice, true);
        token.setFrozen(alice, false);
        vm.stopPrank();

        vm.prank(alice);
        token.transfer(bob, 1e18);
        assertEq(token.balanceOf(bob), 1e18);
    }

    // --- forced transfer ----------------------------------------------------

    function test_ForcedTransferMovesSharesOutOfFrozenWallet() public {
        vm.startPrank(agent);
        token.setFrozen(alice, true);
        token.forcedTransfer(alice, bob, 100e18, "lost keys");
        vm.stopPrank();

        assertEq(token.balanceOf(alice), 0);
        assertEq(token.balanceOf(bob), 100e18);
    }

    function test_ForcedTransferWorksFromRevokedWallet() public {
        vm.prank(compliance);
        registry.revokeInvestor(alice);

        vm.prank(agent);
        token.forcedTransfer(alice, bob, 100e18, "court order");
        assertEq(token.balanceOf(bob), 100e18);
    }

    function test_ForcedTransferWorksWhilePaused() public {
        vm.prank(pauser);
        token.pause();

        vm.prank(agent);
        token.forcedTransfer(alice, bob, 1e18, "court order");
        assertEq(token.balanceOf(bob), 1e18);
    }

    function test_RevertWhen_ForcedTransferToUnapproved() public {
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(FundToken.NotVerified.selector, carol));
        token.forcedTransfer(alice, carol, 1e18, "nope");
    }

    function test_RevertWhen_ForcedTransferToFrozen() public {
        vm.startPrank(agent);
        token.setFrozen(bob, true);
        vm.expectRevert(abi.encodeWithSelector(FundToken.AccountFrozen.selector, bob));
        token.forcedTransfer(alice, bob, 1e18, "nope");
        vm.stopPrank();
    }

    function test_ForcedTransferEmitsReason() public {
        vm.expectEmit(address(token));
        emit FundToken.ForcedTransfer(alice, bob, 5e18, "lost keys");
        vm.prank(agent);
        token.forcedTransfer(alice, bob, 5e18, "lost keys");
    }

    // --- pause --------------------------------------------------------------

    function test_RevertWhen_TransferWhilePaused() public {
        vm.prank(pauser);
        token.pause();

        vm.prank(alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        token.transfer(bob, 1e18);
    }

    function test_RevertWhen_MintWhilePaused() public {
        vm.prank(pauser);
        token.pause();

        vm.expectRevert(Pausable.EnforcedPause.selector);
        token.mint(alice, 1e18);
    }

    // --- burn ---------------------------------------------------------------

    function test_BurnOnlyBurnsCallerBalance() public {
        token.mint(address(this), 10e18);
        token.burn(10e18);
        assertEq(token.balanceOf(address(this)), 0);
        assertEq(token.balanceOf(alice), 100e18);
        assertEq(token.totalSupply(), 100e18);
    }

    // --- access control -----------------------------------------------------

    function test_RevertWhen_UnauthorizedMint() public {
        bytes32 role = token.FUND_ROLE();
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, alice, role)
        );
        token.mint(alice, 1e18);
    }

    function test_RevertWhen_UnauthorizedBurn() public {
        bytes32 role = token.FUND_ROLE();
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, alice, role)
        );
        token.burn(1e18);
    }

    function test_RevertWhen_UnauthorizedFreeze() public {
        bytes32 role = token.AGENT_ROLE();
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, alice, role)
        );
        token.setFrozen(bob, true);
    }

    function test_RevertWhen_UnauthorizedForcedTransfer() public {
        bytes32 role = token.AGENT_ROLE();
        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, bob, role)
        );
        token.forcedTransfer(alice, bob, 1e18, "steal");
    }

    function test_RevertWhen_UnauthorizedPause() public {
        bytes32 role = token.PAUSER_ROLE();
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, alice, role)
        );
        token.pause();
    }
}
