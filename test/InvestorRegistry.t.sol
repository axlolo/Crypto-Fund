// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {InvestorRegistry} from "../src/InvestorRegistry.sol";

contract InvestorRegistryTest is Test {
    InvestorRegistry registry;

    address admin = makeAddr("admin");
    address compliance = makeAddr("compliance");
    address alice = makeAddr("alice");

    function setUp() public {
        registry = new InvestorRegistry(admin);
        bytes32 role = registry.COMPLIANCE_ROLE();
        vm.prank(admin);
        registry.grantRole(role, compliance);
    }

    function test_UnknownAddressIsNotVerified() public view {
        assertFalse(registry.isVerified(alice));
    }

    function test_SetInvestorVerifiesAndStoresFields() public {
        uint64 expiry = uint64(vm.getBlockTimestamp() + 365 days);
        vm.prank(compliance);
        registry.setInvestor(alice, "US", expiry);

        assertTrue(registry.isVerified(alice));
        InvestorRegistry.Investor memory inv = registry.getInvestor(alice);
        assertTrue(inv.approved);
        assertEq(inv.jurisdiction, bytes2("US"));
        assertEq(inv.expiry, expiry);
    }

    function test_ApprovalLapsesAtExpiry() public {
        uint64 expiry = uint64(vm.getBlockTimestamp() + 30 days);
        vm.prank(compliance);
        registry.setInvestor(alice, "US", expiry);

        vm.warp(expiry - 1);
        assertTrue(registry.isVerified(alice));
        vm.warp(expiry);
        assertFalse(registry.isVerified(alice));
    }

    function test_RevokeRemovesApproval() public {
        vm.startPrank(compliance);
        registry.setInvestor(alice, "US", uint64(vm.getBlockTimestamp() + 30 days));
        registry.revokeInvestor(alice);
        vm.stopPrank();

        assertFalse(registry.isVerified(alice));
    }

    function test_RevertWhen_ExpiryNotInFuture() public {
        uint64 nowTs = uint64(vm.getBlockTimestamp());
        vm.prank(compliance);
        vm.expectRevert(abi.encodeWithSelector(InvestorRegistry.ExpiryNotInFuture.selector, nowTs));
        registry.setInvestor(alice, "US", nowTs);
    }

    function test_RevertWhen_ZeroAddress() public {
        vm.prank(compliance);
        vm.expectRevert(InvestorRegistry.ZeroAddress.selector);
        registry.setInvestor(address(0), "US", uint64(vm.getBlockTimestamp() + 1));
    }

    function test_RevertWhen_CallerLacksComplianceRole() public {
        bytes32 role = registry.COMPLIANCE_ROLE();

        // Even the admin can't approve investors directly; it has to grant itself
        // the role first, which leaves an on-chain trail.
        vm.prank(admin);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, admin, role)
        );
        registry.setInvestor(alice, "US", uint64(vm.getBlockTimestamp() + 1));

        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, alice, role)
        );
        registry.revokeInvestor(alice);
    }
}
