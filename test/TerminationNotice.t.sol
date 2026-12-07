// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.37;

import {Test} from "forge-std/Test.sol";

import {FilecoinPayV2, TERMINATION_NOTICE} from "../src/FilecoinPayV2.sol";
import {CREATE_RAIL} from "../src/lib/Permissions.sol";
import {newScript} from "../src/lib/Script.sol";
import {FLAG_CALLBACK, RailId, RailIdLibrary} from "../src/lib/RailId.sol";

contract TerminationNoticeTest is Test {
    using RailIdLibrary for FilecoinPayV2;

    uint256 private constant NATIVE_TOKEN = 0;

    FilecoinPayV2 internal payments;
    bytes internal mockScript;

    function setUp() public {
        payments = new FilecoinPayV2();
    }

    function settleRail(RailId, uint256, uint256, uint256, uint256) external view returns (bytes memory) {
        return mockScript;
    }

    /// @dev what the operator holds back past the notice, including what its settle script locked, goes back
    function testPayerTerminateOfCallbackRailForfeitsOnlyTheNotice() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

        uint64 nonce = FLAG_CALLBACK;

        vm.prank(alice);
        payments.authorize(address(this), CREATE_RAIL);
        RailId railId = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);

        vm.deal(alice, 200_000);
        vm.prank(alice);
        payments.deposit{value: 200_000}();

        uint256 start = vm.getBlockNumber();
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 1);
        payments.lock(alice, bob, nonce, NATIVE_TOKEN, TERMINATION_NOTICE + 1000);

        // settling first keeps the 10 accrued and the 5000 the script locks on the rail
        vm.roll(start + 10);
        mockScript = newScript().lock(5000).build();
        payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN);
        vm.prank(alice);
        payments.terminateRail(address(this), alice, bob, nonce, NATIVE_TOKEN);

        assertEq(payments.getRail(railId).settledUpTo, 0, "the rail is gone");
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), TERMINATION_NOTICE, "the notice and nothing else");
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 200_000 - TERMINATION_NOTICE);
    }
}
