// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {InvestorRegistry} from "../../src/InvestorRegistry.sol";
import {FundToken} from "../../src/FundToken.sol";
import {Fund} from "../../src/Fund.sol";
import {MockUSDC} from "../../src/mocks/MockUSDC.sol";

/// Deploys the full system with every role held by a different address, so tests
/// catch any function that accidentally depends on one person holding several roles.
abstract contract FundTestBase is Test {
    MockUSDC usdc;
    InvestorRegistry registry;
    FundToken token;
    Fund fund;

    address admin = makeAddr("admin");
    address compliance = makeAddr("compliance");
    address navAgent = makeAddr("navAgent");
    address transferAgent = makeAddr("transferAgent");
    address tokenAgent = makeAddr("tokenAgent");
    address pauser = makeAddr("pauser");
    address custodian = makeAddr("custodian");

    address alice = makeAddr("alice"); // approved
    address bob = makeAddr("bob"); // approved
    address carol = makeAddr("carol"); // never approved

    uint256 constant NAV_1 = 1e18; // $1.00 per share
    uint16 constant MAX_DEV_BPS = 200; // 2%
    uint32 constant MAX_NAV_AGE = 1 days;
    uint32 constant MIN_NAV_INTERVAL = 1 hours;
    uint256 constant DEPOSIT_CAP = 1_000_000e6;
    uint256 constant MIN_SUB = 1e6;

    function setUp() public virtual {
        // Start at a realistic timestamp so "now - x" never underflows in tests.
        vm.warp(1_750_000_000);

        usdc = new MockUSDC();
        registry = new InvestorRegistry(admin);
        token = new FundToken("Demo Money Market Fund", "DMMF", registry, admin);
        fund = _deployFund(DEPOSIT_CAP);

        vm.startPrank(admin);
        registry.grantRole(registry.COMPLIANCE_ROLE(), compliance);
        token.grantRole(token.AGENT_ROLE(), tokenAgent);
        token.grantRole(token.PAUSER_ROLE(), pauser);
        fund.grantRole(fund.NAV_ROLE(), navAgent);
        fund.grantRole(fund.TRANSFER_AGENT_ROLE(), transferAgent);
        fund.grantRole(fund.PAUSER_ROLE(), pauser);
        vm.stopPrank();

        vm.startPrank(compliance);
        registry.setInvestor(alice, "US", uint64(vm.getBlockTimestamp() + 365 days));
        registry.setInvestor(bob, "GB", uint64(vm.getBlockTimestamp() + 365 days));
        vm.stopPrank();
    }

    function _deployFund(uint256 cap) internal returns (Fund f) {
        f = new Fund(
            IERC20(address(usdc)),
            token,
            admin,
            custodian,
            cap,
            MIN_SUB,
            Fund.NavConfig({
                initialNav: NAV_1,
                maxDeviationBps: MAX_DEV_BPS,
                maxNavAge: MAX_NAV_AGE,
                minNavUpdateInterval: MIN_NAV_INTERVAL
            })
        );

        // The fund needs to mint/burn, and to hold shares in escrow for redemptions.
        bytes32 fundRole = token.FUND_ROLE();
        vm.prank(admin);
        token.grantRole(fundRole, address(f));

        bytes32 complianceRole = registry.COMPLIANCE_ROLE();
        vm.startPrank(admin);
        registry.grantRole(complianceRole, admin);
        registry.setInvestor(address(f), "XX", type(uint64).max);
        registry.revokeRole(complianceRole, admin);
        vm.stopPrank();
    }

    // --- helpers ------------------------------------------------------------

    function _subscribe(address who, uint256 usdcAmount) internal returns (uint256 id) {
        usdc.mint(who, usdcAmount);
        vm.startPrank(who);
        usdc.approve(address(fund), usdcAmount);
        id = fund.requestSubscribe(usdcAmount);
        vm.stopPrank();
    }

    function _redeem(address who, uint256 shareAmount) internal returns (uint256 id) {
        vm.startPrank(who);
        token.approve(address(fund), shareAmount);
        id = fund.requestRedeem(shareAmount);
        vm.stopPrank();
    }

    /// Move time forward far enough that a new NAV is allowed, then post it.
    function _postNav(uint256 newNav) internal {
        vm.warp(vm.getBlockTimestamp() + MIN_NAV_INTERVAL);
        vm.prank(navAgent);
        fund.postNav(newNav);
    }

    function _process(uint256 id) internal {
        vm.prank(transferAgent);
        fund.process(_ids(id));
    }

    /// Subscribe, strike a NAV, and settle. Returns shares minted.
    function _subscribeAndSettle(address who, uint256 usdcAmount) internal returns (uint256) {
        uint256 id = _subscribe(who, usdcAmount);
        _postNav(fund.nav());
        _process(id);
        return fund.getRequest(id).settled;
    }

    function _ids(uint256 a) internal pure returns (uint256[] memory ids) {
        ids = new uint256[](1);
        ids[0] = a;
    }

    function _ids(uint256 a, uint256 b) internal pure returns (uint256[] memory ids) {
        ids = new uint256[](2);
        ids[0] = a;
        ids[1] = b;
    }
}
