// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {FundTestBase} from "./utils/FundTestBase.sol";

/// Every privileged Fund function, called by someone without the role.
/// Also checks separation of duties: holding one operational role doesn't give you
/// another.
contract AccessTest is FundTestBase {
    bytes32 adminRole;
    bytes32 navRole;
    bytes32 taRole;
    bytes32 pauserRole;

    function setUp() public override {
        super.setUp();
        adminRole = fund.DEFAULT_ADMIN_ROLE();
        navRole = fund.NAV_ROLE();
        taRole = fund.TRANSFER_AGENT_ROLE();
        pauserRole = fund.PAUSER_ROLE();
    }

    function _expectUnauthorized(address caller, bytes32 role) internal {
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, caller, role)
        );
        vm.prank(caller);
    }

    function test_RevertWhen_InvestorCallsPrivilegedFunctions() public {
        _expectUnauthorized(alice, navRole);
        fund.postNav(1e18);

        _expectUnauthorized(alice, adminRole);
        fund.adminSetNav(1e18);

        _expectUnauthorized(alice, adminRole);
        fund.setNavConfig(1, 1, 1);

        _expectUnauthorized(alice, taRole);
        fund.process(_ids(0));

        _expectUnauthorized(alice, taRole);
        fund.reject(0, "x");

        _expectUnauthorized(alice, adminRole);
        fund.sweepToCustodian(1);

        _expectUnauthorized(alice, adminRole);
        fund.setCustodian(alice);

        _expectUnauthorized(alice, adminRole);
        fund.setMinSubscription(0);

        _expectUnauthorized(alice, pauserRole);
        fund.pause();

        _expectUnauthorized(alice, pauserRole);
        fund.unpause();
    }

    /// The NAV agent prices the fund but can't settle orders at that price.
    function test_NavAgentCannotProcess() public {
        _expectUnauthorized(navAgent, taRole);
        fund.process(_ids(0));
    }

    /// The transfer agent settles orders but can't choose the price.
    function test_TransferAgentCannotPostNav() public {
        _expectUnauthorized(transferAgent, navRole);
        fund.postNav(1e18);
    }

    /// Nobody except the Fund contract can mint shares, not even the admin.
    function test_AdminCannotMintShares() public {
        bytes32 fundRole = token.FUND_ROLE();
        _expectUnauthorized(admin, fundRole);
        token.mint(admin, 1e18);
    }

    function test_PauserCannotMoveMoney() public {
        _expectUnauthorized(pauser, adminRole);
        fund.sweepToCustodian(1);
    }
}
