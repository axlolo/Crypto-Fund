// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console} from "forge-std/Script.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";

/// Moves the admin role on all three contracts from the deployer to a TimelockController.
///
/// After this, admin actions (NAV overrides, custodian changes, role grants) have to be
/// scheduled publicly and can only execute after DELAY. Investors and monitoring get a
/// window to see what's coming and react. The operational roles (NAV agent, transfer
/// agent, pauser) are untouched: pausing in an emergency must stay instant.
///
/// OWNER is who can propose and execute timelock operations. In a real setup that's a
/// Safe multisig. It defaults to the deployer so the flow can be tried on anvil.
///
///   OWNER=<safe> TIMELOCK_DELAY=86400 forge script script/HandOverAdmin.s.sol \
///     --rpc-url base_sepolia --broadcast --verify --account <name>
contract HandOverAdmin is Script {
    function run() external returns (TimelockController timelock) {
        string memory path = string.concat("deployments/", vm.toString(block.chainid), ".json");
        string memory json = vm.readFile(path);
        AccessControl[3] memory targets = [
            AccessControl(vm.parseJsonAddress(json, ".registry")),
            AccessControl(vm.parseJsonAddress(json, ".token")),
            AccessControl(vm.parseJsonAddress(json, ".fund"))
        ];

        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();

        address owner = vm.envOr("OWNER", deployer);
        uint256 delay = vm.envOr("TIMELOCK_DELAY", uint256(1 days));

        address[] memory owners = new address[](1);
        owners[0] = owner;
        // admin = address(0): nobody can bypass the timelock to reconfigure it. Changing
        // its own settings has to go through the delay as well.
        timelock = new TimelockController(delay, owners, owners, address(0));

        bytes32 adminRole = targets[0].DEFAULT_ADMIN_ROLE();
        for (uint256 i = 0; i < targets.length; i++) {
            targets[i].grantRole(adminRole, address(timelock));
            targets[i].renounceRole(adminRole, deployer);
        }
        vm.stopBroadcast();

        vm.writeJson(vm.toString(address(timelock)), path, ".timelock");
        vm.writeJson(vm.toString(address(timelock)), path, ".admin");
        console.log("Timelock:", address(timelock));
        console.log("Owner   :", owner);
        console.log("Delay   :", delay);
    }
}
