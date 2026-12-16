// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.37;

import {FilecoinPayTest} from "./FilecoinPayTest.sol";

import {FilecoinPayV2} from "../src/FilecoinPayV2.sol";
import {OperatorLibrary} from "../src/lib/Operator.sol";
import {CREATE_RAIL, TERMINATE_RAIL} from "../src/lib/Permissions.sol";
import {newScript} from "../src/lib/Script.sol";
import {FLAG_CALLBACK, RailId, RailIdLibrary} from "../src/lib/RailId.sol";
import {UserLibrary} from "../src/lib/User.sol";

/// @dev the callback of a terminate or a rate change can terminate or replace the rail it settles,
/// by its script or by calling back in
contract CallbackReentryTest is FilecoinPayTest {
    using OperatorLibrary for FilecoinPayV2;
    using RailIdLibrary for FilecoinPayV2;
    using UserLibrary for FilecoinPayV2;

    uint64 internal constant CALLBACK = FLAG_CALLBACK;
    uint64 internal constant PLAIN = 1;

    address internal carol;
    RailId internal callbackRail;
    RailId internal plainRail;
    uint256 internal createdAt;

    bytes internal mockScript;
    /// @dev calls into payments as the operator from within the callback, before returning mockScript
    bytes[] internal calls;
    bool internal armed;

    function settleRail(RailId, uint256, uint256, uint256, uint256) external returns (bytes memory) {
        if (!armed) {
            return "";
        }
        armed = false;
        for (uint256 i; i < calls.length; i++) {
            (bool ok, bytes memory result) = address(payments).call(calls[i]);
            if (!ok) {
                assembly ("memory-safe") {
                    revert(add(result, 32), mload(result))
                }
            }
        }
        return mockScript;
    }

    function setUp() public override {
        super.setUp();
        carol = makeAddr("carol");
    }

    /// @dev alice pays bob on a callback rail and a plain rail, and carol holds funds the contract must keep
    function fund(uint256 deposit, uint88 callbackRate, uint88 plainRate) internal {
        vm.prank(alice);
        payments.authorize(address(this), CREATE_RAIL | TERMINATE_RAIL);
        createdAt = vm.getBlockNumber();
        callbackRail = payments.createRail(alice, bob, CALLBACK, NATIVE_TOKEN);
        plainRail = payments.createRail(alice, bob, PLAIN, NATIVE_TOKEN);

        vm.deal(alice, deposit);
        vm.prank(alice);
        payments.deposit{value: deposit}();
        payments.modifyRate(alice, bob, CALLBACK, NATIVE_TOKEN, callbackRate);
        payments.modifyRate(alice, bob, PLAIN, NATIVE_TOKEN, plainRate);

        vm.deal(carol, 10_000);
        vm.prank(carol);
        payments.deposit{value: 10_000}();
    }

    function replaceInScript() internal {
        mockScript = newScript().terminateRail().createRail(alice, bob, CALLBACK).build();
        armed = true;
    }

    /// @dev the calldata an OperatorLibrary call sends, which is what the callback re-enters with
    function call(bytes memory script) internal pure returns (bytes memory) {
        return abi.encodeWithSignature("executeScript(bytes)", script);
    }

    /// @dev the same two ops replaceInScript returns, as one re-entrant call rather than a script
    function replaceByCallingBack() internal {
        calls.push(
            call(newScript().setRail(alice, bob, CALLBACK).terminateRail().createRail(alice, bob, CALLBACK).build())
        );
        armed = true;
    }

    // 100 at 10 a block runs out at createdAt + 10
    function testTerminateRejectsReplacementThePayerCannotReach() public {
        fund(100, 5, 5);
        vm.roll(createdAt + 20);
        replaceInScript();
        vm.expectRevert(FilecoinPayV2.Behind.selector);
        payments.terminateRail(alice, bob, CALLBACK, NATIVE_TOKEN);
    }

    function testTerminateRejectsReplacementByCallingBack() public {
        fund(100, 5, 5);
        vm.roll(createdAt + 20);
        replaceByCallingBack();
        vm.expectRevert(FilecoinPayV2.Behind.selector);
        payments.terminateRail(alice, bob, CALLBACK, NATIVE_TOKEN);
    }

    function testTerminateRejectsReplacementAfterSudoTerminate() public {
        fund(100, 5, 5);
        vm.roll(createdAt + 20);
        mockScript = newScript()
            .push()
            .sudo(alice)
            .setRail(alice, bob, CALLBACK)
            .terminateRailBy(address(this))
            .pop()
            .createRail(alice, bob, CALLBACK)
            .build();
        armed = true;
        vm.expectRevert(FilecoinPayV2.Behind.selector);
        payments.terminateRail(alice, bob, CALLBACK, NATIVE_TOKEN);
    }

    /// @dev a solvent payer reaches the replacement, which is then what terminates
    function testTerminateEndsReplacementThePayerReaches() public {
        fund(1000, 5, 5);
        vm.roll(createdAt + 20);
        replaceInScript();
        payments.terminateRail(alice, bob, CALLBACK, NATIVE_TOKEN);

        assertEq(payments.getRail(callbackRail).settledUpTo, 0, "the replacement is gone");
        assertEq(payments.latest(alice, NATIVE_TOKEN_ID).drainRate, 5, "only the plain rail drains");
        assertClaimsMatchHoldings();
    }

    /// @dev settling alone uses nothing it read before the callback
    function testSettleAllowsReplacement() public {
        fund(100, 5, 5);
        vm.roll(createdAt + 20);
        replaceInScript();
        payments.settleRail(address(this), alice, bob, CALLBACK, NATIVE_TOKEN_ID);

        assertEq(payments.getRail(callbackRail).settledUpTo, vm.getBlockNumber(), "the replacement");
        assertClaimsMatchHoldings();
    }

    function testModifyRateRejectsTerminateInScript() public {
        fund(1000, 5, 5);
        vm.roll(createdAt + 5);
        mockScript = newScript().terminateRail().build();
        armed = true;
        vm.expectRevert(FilecoinPayV2.RailNotCreated.selector);
        payments.modifyRate(alice, bob, CALLBACK, NATIVE_TOKEN, 7);
    }

    function testModifyRateRejectsTerminateByCallingBack() public {
        fund(1000, 5, 5);
        vm.roll(createdAt + 5);
        calls.push(call(newScript().setRail(alice, bob, CALLBACK).terminateRail().build()));
        armed = true;
        vm.expectRevert(FilecoinPayV2.RailNotCreated.selector);
        payments.modifyRate(alice, bob, CALLBACK, NATIVE_TOKEN, 7);
    }

    function testRateOpRejectsTerminateInScript() public {
        fund(1000, 5, 5);
        vm.roll(createdAt + 5);
        mockScript = newScript().terminateRail().build();
        armed = true;
        bytes memory script = newScript().setRail(alice, bob, CALLBACK).setRate(7).build();
        vm.expectRevert(FilecoinPayV2.RailNotCreated.selector);
        payments.executeScript(script);
    }

    function testFuzzTerminateKeepsEveryoneWhole(
        uint64 deposit,
        uint88 callbackRate,
        uint88 plainRate,
        uint16 blocks,
        uint8 variant
    ) public {
        deposit = uint64(bound(deposit, 1, 1e12));
        callbackRate = uint88(bound(callbackRate, 1, 1000));
        plainRate = uint88(bound(plainRate, 0, 1000));
        blocks = uint16(bound(blocks, 1, 5000));
        fund(deposit, callbackRate, plainRate);
        vm.roll(createdAt + blocks);

        variant %= 5;
        if (variant == 0) {
            replaceInScript();
        } else if (variant == 1) {
            replaceByCallingBack();
        } else if (variant == 2) {
            mockScript = newScript()
                .push()
                .sudo(alice)
                .setRail(alice, bob, CALLBACK)
                .terminateRailBy(address(this))
                .pop()
                .createRail(alice, bob, CALLBACK)
                .build();
            armed = true;
        } else if (variant == 3) {
            mockScript = newScript().terminateRail().createRail(alice, bob, CALLBACK).setRate(1).build();
            armed = true;
        } else {
            // funds the payer and moves its checkpoint past this rail through the other one
            uint256 topUp = uint256(callbackRate + plainRate) * blocks;
            vm.deal(address(this), topUp);
            payments.deposit{value: topUp}();
            mockScript =
                newScript().transfer(alice, uint128(topUp)).setRail(alice, bob, PLAIN).setRate(plainRate).build();
            armed = true;
        }
        payments.tryTerminateRail(alice, bob, CALLBACK, NATIVE_TOKEN);
        armed = false;

        payments.settleRail(address(this), alice, bob, PLAIN, NATIVE_TOKEN_ID);
        if (payments.getRail(callbackRail).settledUpTo != 0) {
            payments.settleRail(address(this), alice, bob, CALLBACK, NATIVE_TOKEN_ID);
        }
        uint256 dust = callbackRate + plainRate;
        uint256 claims = claimed();
        assertLe(claims, address(payments).balance, "claims exceed holdings");
        assertLt(address(payments).balance - claims, dust, "holdings nobody can claim");

        vm.prank(carol);
        payments.withdraw(address(0), 10_000);
        assertEq(carol.balance, 10_000, "carol withdraws her deposit");
    }

    function claimed() internal view returns (uint256 claims) {
        address[5] memory holders = [alice, bob, carol, address(this), address(auction)];
        for (uint256 i; i < holders.length; i++) {
            claims += payments.balanceOf(holders[i], NATIVE_TOKEN_ID);
        }
        claims += uint256(payments.getRail(callbackRail).available) + payments.getRail(plainRail).available;
    }

    /// @dev settles the plain rail first, whose accrual is charged to the payer but not yet credited
    function assertClaimsMatchHoldings() internal {
        payments.settleRail(address(this), alice, bob, PLAIN, NATIVE_TOKEN_ID);
        assertEq(claimed(), address(payments).balance, "every attoFIL has an owner");
    }
}
