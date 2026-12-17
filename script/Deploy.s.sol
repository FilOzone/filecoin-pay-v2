// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.37;

import {Script} from "forge-std/Script.sol";
import {DEPLOYER, DEPLOYER_CREATOR} from "ReservedAddress/lib/IDeployerLibrary.sol";
import {LibRLP} from "solady/utils/LibRLP.sol";

import {IWFIL} from "../src/interfaces/IWFIL.sol";
import {Auction} from "../src/Auction.sol";
import {FilecoinPayV2} from "../src/FilecoinPayV2.sol";

contract DeployScript is Script {
    using LibRLP for address;
    bytes constant UNIVERSAL_CONSTRUCTOR = hex"600b380380600b3d393df3";

    // TODO: update these after reserving actual address
    bytes32 PAY_SALT = bytes32(0);
    address PAY = address(0xFaDd33Ac7d5bd993BF7bC749fDd854E6DA6E4700);

    function getDeployRootTx() internal view returns (bytes memory rawTx) {
        string memory json = vm.readFile("lib/ReservedAddress/deploy.json");
        rawTx = vm.parseJsonBytes(json, ".params[0]");
    }

    function create(bytes memory initcode) internal returns (address account) {
        assembly ("memory-safe") {
            account := create(0, add(32, initcode), mload(initcode))
        }
        require(account.code.length != 0);
    }

    function run(IWFIL wfil, address usdfc) public returns (FilecoinPayV2 payV2, Auction auction) {
        vm.deal(DEPLOYER_CREATOR, 0.2 ether);

        vm.broadcastRawTransaction(getDeployRootTx());

        vm.startBroadcast();

        DEPLOYER.reserve(PAY);
        DEPLOYER.reveal(PAY, PAY_SALT);

        address payConstructor = create(
            bytes.concat(
                UNIVERSAL_CONSTRUCTOR,
                type(FilecoinPayV2).creationCode,
                abi.encode(wfil, usdfc)
            )
        );

        DEPLOYER.deploy(PAY, payConstructor);

        vm.stopBroadcast();

        return (FilecoinPayV2(PAY), Auction(payable(PAY.computeAddress(1))));
    }
}
