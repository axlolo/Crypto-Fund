// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {InvestorRegistry} from "../src/InvestorRegistry.sol";
import {FundToken} from "../src/FundToken.sol";
import {Fund} from "../src/Fund.sol";
import {MockUSDC} from "../src/mocks/MockUSDC.sol";

/// Deploys and wires up the whole system, then writes the addresses to
/// deployments/<chainid>.json.
///
/// Every role defaults to the deployer so a single key can run the demo. To split roles,
/// set ADMIN, COMPLIANCE, NAV_AGENT, TRANSFER_AGENT, TOKEN_AGENT, PAUSER or CUSTODIAN
/// in the environment. See .env.example for the fund parameters.
///
///   forge script script/Deploy.s.sol --rpc-url localhost --broadcast --private-key <key>
///   forge script script/Deploy.s.sol --rpc-url base_sepolia --broadcast --verify --account <name>
contract Deploy is Script {
    struct Roles {
        address admin;
        address compliance;
        address navAgent;
        address transferAgent;
        address tokenAgent;
        address pauser;
        address custodian;
    }

    function run() external returns (InvestorRegistry registry, FundToken token, Fund fund, IERC20 usdc) {
        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();

        Roles memory r = Roles({
            admin: vm.envOr("ADMIN", deployer),
            compliance: vm.envOr("COMPLIANCE", deployer),
            navAgent: vm.envOr("NAV_AGENT", deployer),
            transferAgent: vm.envOr("TRANSFER_AGENT", deployer),
            tokenAgent: vm.envOr("TOKEN_AGENT", deployer),
            pauser: vm.envOr("PAUSER", deployer),
            custodian: vm.envOr("CUSTODIAN", deployer)
        });

        usdc = vm.envOr("DEPLOY_MOCK_USDC", true)
            ? IERC20(address(new MockUSDC()))
            : IERC20(vm.envAddress("USDC"));

        // The deployer is the initial admin of everything so it can do the wiring below.
        // Admin is handed to r.admin at the end.
        registry = new InvestorRegistry(deployer);
        token = new FundToken("Demo Money Market Fund", "dMMF", registry, deployer);
        fund = new Fund(
            usdc,
            token,
            deployer,
            r.custodian,
            vm.envOr("DEPOSIT_CAP", uint256(1_000_000e6)),
            vm.envOr("MIN_SUBSCRIPTION", uint256(1e6)),
            Fund.NavConfig({
                initialNav: 1e18,
                maxDeviationBps: uint16(vm.envOr("MAX_NAV_DEVIATION_BPS", uint256(200))),
                maxNavAge: uint32(vm.envOr("MAX_NAV_AGE", uint256(1 days))),
                minNavUpdateInterval: uint32(vm.envOr("MIN_NAV_INTERVAL", uint256(1 hours)))
            })
        );

        // Only the Fund contract can mint and burn shares.
        token.grantRole(token.FUND_ROLE(), address(fund));

        // The Fund holds shares in escrow during redemptions, so it has to be an
        // approved holder. Registered as jurisdiction "XX" with no expiry.
        registry.grantRole(registry.COMPLIANCE_ROLE(), deployer);
        registry.setInvestor(address(fund), "XX", type(uint64).max);
        if (r.compliance != deployer) {
            registry.grantRole(registry.COMPLIANCE_ROLE(), r.compliance);
            registry.renounceRole(registry.COMPLIANCE_ROLE(), deployer);
        }

        token.grantRole(token.AGENT_ROLE(), r.tokenAgent);
        token.grantRole(token.PAUSER_ROLE(), r.pauser);
        fund.grantRole(fund.NAV_ROLE(), r.navAgent);
        fund.grantRole(fund.TRANSFER_AGENT_ROLE(), r.transferAgent);
        fund.grantRole(fund.PAUSER_ROLE(), r.pauser);

        if (r.admin != deployer) {
            registry.grantRole(registry.DEFAULT_ADMIN_ROLE(), r.admin);
            token.grantRole(token.DEFAULT_ADMIN_ROLE(), r.admin);
            fund.grantRole(fund.DEFAULT_ADMIN_ROLE(), r.admin);
            registry.renounceRole(registry.DEFAULT_ADMIN_ROLE(), deployer);
            token.renounceRole(token.DEFAULT_ADMIN_ROLE(), deployer);
            fund.renounceRole(fund.DEFAULT_ADMIN_ROLE(), deployer);
        }

        vm.stopBroadcast();

        _write(address(registry), address(token), address(fund), address(usdc), r);
    }

    function _write(address registry, address token, address fund, address usdc, Roles memory r) internal {
        string memory key = "deployment";
        vm.serializeUint(key, "chainId", block.chainid);
        vm.serializeAddress(key, "usdc", usdc);
        vm.serializeAddress(key, "registry", registry);
        vm.serializeAddress(key, "token", token);
        vm.serializeAddress(key, "fund", fund);
        vm.serializeAddress(key, "admin", r.admin);
        vm.serializeAddress(key, "compliance", r.compliance);
        vm.serializeAddress(key, "navAgent", r.navAgent);
        vm.serializeAddress(key, "transferAgent", r.transferAgent);
        vm.serializeAddress(key, "tokenAgent", r.tokenAgent);
        vm.serializeAddress(key, "pauser", r.pauser);
        string memory json = vm.serializeAddress(key, "custodian", r.custodian);

        string memory path = string.concat("deployments/", vm.toString(block.chainid), ".json");
        vm.writeJson(json, path);

        console.log("Registry :", registry);
        console.log("Token    :", token);
        console.log("Fund     :", fund);
        console.log("USDC     :", usdc);
        console.log("Wrote", path);
    }
}
