// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {FundTestBase} from "./utils/FundTestBase.sol";

/// The admin role behind a timelock, as set up by script/HandOverAdmin.s.sol.
contract TimelockTest is FundTestBase {
    TimelockController timelock;
    address safe = makeAddr("safe");
    uint256 constant DELAY = 1 days;

    bytes adminSetNavCall;

    function setUp() public override {
        super.setUp();

        address[] memory owners = new address[](1);
        owners[0] = safe;
        timelock = new TimelockController(DELAY, owners, owners, address(0));

        bytes32 adminRole = fund.DEFAULT_ADMIN_ROLE();
        vm.startPrank(admin);
        registry.grantRole(adminRole, address(timelock));
        token.grantRole(adminRole, address(timelock));
        fund.grantRole(adminRole, address(timelock));
        registry.renounceRole(adminRole, admin);
        token.renounceRole(adminRole, admin);
        fund.renounceRole(adminRole, admin);
        vm.stopPrank();

        adminSetNavCall = abi.encodeCall(fund.adminSetNav, (0.9e18));
    }

    function test_OldAdminKeyIsPowerless() public {
        vm.prank(admin);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, admin, bytes32(0)
            )
        );
        fund.adminSetNav(0.9e18);
    }

    /// A NAV override has to be announced a day in advance. Anyone watching the
    /// timelock can see it pending and redeem before it lands.
    function test_AdminActionWaitsForDelay() public {
        vm.prank(safe);
        timelock.schedule(address(fund), 0, adminSetNavCall, bytes32(0), bytes32(0), DELAY);

        bytes32 opId = timelock.hashOperation(address(fund), 0, adminSetNavCall, bytes32(0), bytes32(0));
        assertTrue(timelock.isOperationPending(opId));

        vm.prank(safe);
        vm.expectRevert(
            abi.encodeWithSelector(
                TimelockController.TimelockUnexpectedOperationState.selector,
                opId,
                bytes32(1 << uint8(TimelockController.OperationState.Ready))
            )
        );
        timelock.execute(address(fund), 0, adminSetNavCall, bytes32(0), bytes32(0));

        vm.warp(vm.getBlockTimestamp() + DELAY);
        vm.prank(safe);
        timelock.execute(address(fund), 0, adminSetNavCall, bytes32(0), bytes32(0));
        assertEq(fund.nav(), 0.9e18);
    }

    function test_RevertWhen_NonOwnerSchedules() public {
        bytes32 proposerRole = timelock.PROPOSER_ROLE();
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, alice, proposerRole
            )
        );
        timelock.schedule(address(fund), 0, adminSetNavCall, bytes32(0), bytes32(0), DELAY);
    }

    /// Emergency controls are not behind the delay.
    function test_PauseStaysInstant() public {
        vm.prank(pauser);
        fund.pause();
        assertTrue(fund.paused());
    }

    /// Day-to-day operations are not slowed down either.
    function test_NavAgentStillPostsDirectly() public {
        _postNav(1.01e18);
        assertEq(fund.nav(), 1.01e18);
    }
}
