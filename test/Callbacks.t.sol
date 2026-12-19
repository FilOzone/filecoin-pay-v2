// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.37;

import {stdError} from "forge-std/StdError.sol";
import {IERC6909} from "forge-std/interfaces/IERC6909.sol";

import {FilecoinPayTest} from "./FilecoinPayTest.sol";

import {FilecoinPayV2} from "../src/FilecoinPayV2.sol";
import {OperatorLibrary} from "../src/lib/Operator.sol";
import {CREATE_RAIL} from "../src/lib/Permissions.sol";
import {newScript} from "../src/lib/Script.sol";
import {FLAG_CALLBACK, RailId, RailIdLibrary} from "../src/lib/RailId.sol";
import {Checkpoint, UserLibrary} from "../src/lib/User.sol";

contract CallbacksTest is FilecoinPayTest {
    using OperatorLibrary for FilecoinPayV2;
    using RailIdLibrary for address;
    using RailIdLibrary for FilecoinPayV2;
    using UserLibrary for FilecoinPayV2;

    event SettleRailParams(
        RailId railId, uint256 prevSettledEpoch, uint256 settledUpTo, uint256 prevBalance, uint256 addsBalance
    );

    bytes internal mockScript;
    /// @dev a script that settles the rail again re-enters this callback: hand such a one over once
    bool internal oneShot;
    bool internal refuseSettle;
    /// @dev a vm.expectEmit count of 1 is satisfied by the first match, so only counting the
    /// entries holds a callback to exactly one run
    uint256 internal settles;

    error SettleRefused();

    function settleRail(
        RailId railId,
        uint256 prevSettledEpoch,
        uint256 settledUpTo,
        uint256 prevBalance,
        uint256 addsBalance
    ) external returns (bytes memory script) {
        require(!refuseSettle, SettleRefused());
        settles++;
        emit SettleRailParams(railId, prevSettledEpoch, settledUpTo, prevBalance, addsBalance);
        script = mockScript;
        if (oneShot) {
            mockScript = "";
        }
    }

    function expectSettleRail(
        RailId railId,
        uint256 prevSettledEpoch,
        uint256 settledUpTo,
        uint256 prevBalance,
        uint256 addsBalance
    ) internal {
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.RailSettled(railId, settledUpTo, addsBalance);
        vm.expectEmit(address(this));
        emit SettleRailParams(railId, prevSettledEpoch, settledUpTo, prevBalance, addsBalance);
    }

    function expectRateSet(RailId railId, uint88 rate) internal {
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.RailRateSet(railId, rate);
    }

    function expectLockupAdjusted(RailId railId, int256 amount) internal {
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.RailLockupAdjusted(railId, amount);
    }

    function expectNoSettleRail() internal {
        vm.expectEmit(false, false, false, false, address(this), 0);
        emit SettleRailParams(RailId.wrap(0), 0, 0, 0, 0);
    }

    function expectNativeTransfer(address operator, address from, address to, uint256 amount) internal {
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(operator, from, to, NATIVE_TOKEN_ID, amount);
    }

    function expectDisbursed(address operator, RailId railId, address from, address recipient, uint256 fee, uint256 net)
        internal
    {
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.RailDisbursed(railId, fee + net);
        expectNativeTransfer(operator, from, address(auction), fee);
        expectNativeTransfer(operator, from, recipient, net);
    }

    function expectTerminated(RailId railId, address terminator) internal {
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.RailTerminated(railId, terminator);
    }

    function testRateOps() public {
        uint64 nonce = FLAG_CALLBACK;

        vm.prank(alice);
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.Authorized(alice, address(this), CREATE_RAIL);
        payments.authorize(address(this), CREATE_RAIL);

        uint256 createdAt = vm.getBlockNumber();
        RailId railId = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);

        vm.deal(alice, 1000);
        vm.prank(alice);
        payments.deposit{value: 1000}();

        // the settling rail is the script's authorization, so neither op names it
        vm.roll(createdAt + 1);
        mockScript = newScript().increaseRate(10).build();
        expectSettleRail(railId, createdAt, createdAt + 1, 0, 0);
        expectRateSet(railId, 10);
        payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN_ID);
        assertEq(payments.getRail(railId).incomingRate, 10);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 1000);

        vm.roll(createdAt + 3);
        mockScript = newScript().decreaseRate(4).build();
        expectSettleRail(railId, createdAt + 1, createdAt + 3, 0, 20);
        expectRateSet(railId, 6);
        payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN_ID);
        assertEq(payments.getRail(railId).incomingRate, 6);
        assertEq(payments.getRail(railId).available, 20);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 980);

        vm.roll(createdAt + 4);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 974);

        mockScript = newScript().decreaseRate(7).build();
        vm.expectRevert(stdError.arithmeticError);
        payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN_ID);
    }

    function testSetOps() public {
        uint64 nonce = FLAG_CALLBACK;

        vm.prank(alice);
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.Authorized(alice, address(this), CREATE_RAIL);
        payments.authorize(address(this), CREATE_RAIL);

        uint256 createdAt = vm.getBlockNumber();
        RailId railId = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);

        vm.deal(alice, 1000);
        vm.prank(alice);
        payments.deposit{value: 1000}();

        vm.roll(createdAt + 1);
        mockScript = newScript().setRate(10).setAvailable(100).build();
        expectSettleRail(railId, createdAt, createdAt + 1, 0, 0);
        expectRateSet(railId, 10);
        expectLockupAdjusted(railId, 100);
        payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN_ID);
        assertEq(payments.getRail(railId).incomingRate, 10);
        assertEq(payments.getRail(railId).available, 100);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 900);

        // settling adds 2 blocks at 10 to the lockup, which the target replaces rather than adds to
        vm.roll(createdAt + 3);
        mockScript = newScript().setRate(4).setAvailable(50).build();
        expectSettleRail(railId, createdAt + 1, createdAt + 3, 100, 20);
        expectRateSet(railId, 4);
        expectLockupAdjusted(railId, -70);
        payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN_ID);
        assertEq(payments.getRail(railId).incomingRate, 4, "the rate is set, not adjusted");
        assertEq(payments.getRail(railId).available, 50, "the lockup is set, not adjusted");
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 950, "unlocking 70 refunds what the target gave up");

        // the script runs after the settle it belongs to, so the target counts what that settle locked
        vm.roll(createdAt + 4);
        mockScript = newScript().setAvailable(0).build();
        expectSettleRail(railId, createdAt + 3, createdAt + 4, 50, 4);
        expectLockupAdjusted(railId, -54);
        payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN_ID);
        assertEq(payments.getRail(railId).available, 0);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 1000);
    }

    function testCallback() public {
        uint64 nonce = FLAG_CALLBACK;

        vm.prank(alice);
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.Authorized(alice, address(this), CREATE_RAIL);
        payments.authorize(address(this), CREATE_RAIL);

        uint256 createdAt = vm.getBlockNumber();
        RailId railId = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);

        vm.roll(createdAt + 1);
        expectSettleRail(railId, createdAt, createdAt + 1, 0, 0);
        payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN_ID);

        expectRateSet(railId, 5);
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 5);

        vm.roll(createdAt + 2);
        expectNoSettleRail();
        payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN_ID);

        vm.deal(alice, 500);
        vm.prank(alice);
        payments.deposit{value: 500}();
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 495);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 0);

        expectSettleRail(railId, createdAt + 1, createdAt + 2, 0, 5);
        payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN_ID);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 495);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 0);

        vm.roll(createdAt + 4);
        expectSettleRail(railId, createdAt + 2, createdAt + 4, 5, 10);
        payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN_ID);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 485);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 0);

        vm.roll(createdAt + 5);
        mockScript = newScript().unlock(5).disburseAll().build();
        expectSettleRail(railId, createdAt + 4, createdAt + 5, 15, 5);
        expectLockupAdjusted(railId, -5);
        expectDisbursed(address(this), railId, alice, bob, 0, 15);
        payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN_ID);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 485);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 15);

        vm.roll(createdAt + 6);
        mockScript = newScript().disburse(2).build();
        expectSettleRail(railId, createdAt + 5, createdAt + 6, 0, 5);
        expectDisbursed(address(this), railId, alice, bob, 0, 2);
        payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN_ID);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 17);
        assertEq(payments.getRail(railId).available, 3);
    }

    /// @dev the callback funds the payer and settles the rail again, so the returned epoch falls behind
    function testTerminateAfterCallbackSettlesAgain() public {
        uint64 nonce = FLAG_CALLBACK;

        vm.prank(alice);
        payments.authorize(address(this), CREATE_RAIL);

        uint256 createdAt = vm.getBlockNumber();
        RailId railId = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);

        vm.deal(alice, 100);
        vm.prank(alice);
        payments.deposit{value: 100}();
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 10);

        // the operator holds what the script hands the payer
        vm.deal(address(this), 100);
        payments.deposit{value: 100}();

        // 20 blocks at 10 outruns the 100 deposited, so the rail settles to createdAt + 10
        vm.roll(createdAt + 20);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 0);

        oneShot = true;
        mockScript = newScript().transfer(alice, 100).setRate(10).build();
        expectTerminated(railId, address(this));
        payments.terminateRail(alice, bob, nonce, NATIVE_TOKEN);

        Checkpoint memory scratch = payments.latest(alice, NATIVE_TOKEN_ID);
        assertEq(scratch.modifiedEpoch, createdAt + 20, "the epoch the callback settled to");
        assertEq(scratch.drainRate, 0, "the terminated rate is gone");
        assertEq(payments.getRail(railId).settledUpTo, 0, "the rail is gone");

        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 0, "the callback left no debt");
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 200, "so the whole lockup came back");
        assertEq(address(payments).balance, 200, "no attoFIL was minted");
    }

    /// @dev 100 locked and 10 a block, both set at the creation epoch, where settling covers no
    /// blocks and so never reaches the callback
    function _lockedCallbackRail(address operator) internal returns (RailId railId) {
        vm.prank(alice);
        payments.authorize(operator, CREATE_RAIL);
        vm.prank(operator);
        payments.createRail(alice, bob, FLAG_CALLBACK, NATIVE_TOKEN);
        railId = RailIdLibrary.getRailId(operator.deriveRail(alice, bob, NATIVE_TOKEN_ID, FLAG_CALLBACK));

        vm.deal(alice, 1000);
        vm.prank(alice);
        payments.deposit{value: 1000}();

        expectLockupAdjusted(railId, 100);
        vm.prank(operator);
        payments.lock(alice, bob, FLAG_CALLBACK, NATIVE_TOKEN, 100);
        vm.prank(operator);
        payments.modifyRate(alice, bob, FLAG_CALLBACK, NATIVE_TOKEN, 10);
    }

    /// @dev 5 blocks on from the rail of _lockedCallbackRail, whose callback the operator cannot serve
    function _assertPayerTerminates(address operator, RailId railId) internal {
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 850, "1000 less the 100 locked and 5 blocks at 10");

        // the 50 accrued settles to the recipient, then the 100 lockup follows the termination
        expectDisbursed(operator, railId, alice, bob, 1, 49);
        expectTerminated(railId, alice);
        expectDisbursed(operator, railId, alice, bob, 2, 98);
        vm.prank(alice);
        payments.terminateRailBy(operator, bob, FLAG_CALLBACK, NATIVE_TOKEN);

        Checkpoint memory scratch = payments.latest(alice, NATIVE_TOKEN_ID);
        assertEq(scratch.modifiedEpoch, vm.getBlockNumber());
        assertEq(scratch.drainRate, 0, "the terminated rate is gone");
        assertEq(payments.getRail(railId).settledUpTo, 0, "the rail is gone");

        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 147, "the 100 lockup and the 50 pending, less fees");
        assertEq(payments.balanceOf(address(auction), NATIVE_TOKEN_ID), 3, "fees");
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 850, "the payer keeps only what no rail claimed");
        assertEq(address(payments).balance, 1000, "no attoFIL was minted");
    }

    /// @dev the payer's terminate strips FLAG_CALLBACK, so a refusing operator cannot hold the rail open
    function testTerminateByPayerDespiteRevertingCallback() public {
        uint64 nonce = FLAG_CALLBACK;
        RailId railId = _lockedCallbackRail(address(this));

        vm.roll(vm.getBlockNumber() + 5);
        refuseSettle = true;
        vm.expectRevert(SettleRefused.selector);
        payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN_ID);
        vm.expectRevert(SettleRefused.selector);
        payments.terminateRail(alice, bob, nonce, NATIVE_TOKEN);

        _assertPayerTerminates(address(this), railId);
    }

    /// @dev the callback of an operator with no code returns no script to decode, so it reverts
    /// with no reason at all; the payer's terminate skips it, so the rail still ends
    function testTerminateByPayerDespiteCodelessOperator() public {
        uint64 nonce = FLAG_CALLBACK;
        address operator = makeAddr("codeless");
        RailId railId = _lockedCallbackRail(operator);
        assertEq(operator.code.length, 0);

        vm.roll(vm.getBlockNumber() + 5);
        vm.expectRevert(bytes(""));
        payments.settleRail(operator, alice, bob, nonce, NATIVE_TOKEN_ID);
        // only the operator or the payer may terminate, and the operator's keeps the flag
        vm.expectRevert(bytes(""));
        vm.prank(operator);
        payments.terminateRail(alice, bob, nonce, NATIVE_TOKEN);

        _assertPayerTerminates(operator, railId);
    }

    /// @dev the callback's rate change on another rail charges the payer past this rail's settle point
    function testTerminateAfterCallbackRollsThePayerForward() public {
        uint64 nonce = FLAG_CALLBACK;
        uint64 other = 1;

        vm.prank(alice);
        payments.authorize(address(this), CREATE_RAIL);

        uint256 createdAt = vm.getBlockNumber();
        RailId railId = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);
        RailId otherId = payments.createRail(alice, bob, other, NATIVE_TOKEN);

        vm.deal(alice, 100);
        vm.prank(alice);
        payments.deposit{value: 100}();
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 10);
        payments.modifyRate(alice, bob, other, NATIVE_TOKEN, 5);

        vm.deal(address(this), 200);
        payments.deposit{value: 200}();

        // 100 at 15 a block runs out at createdAt + 6, where this rail stops settling
        vm.roll(createdAt + 20);
        mockScript = newScript().transfer(alice, 200).setRail(alice, bob, other).setRate(5).build();
        expectDisbursed(address(this), otherId, alice, bob, 2, 98);
        expectTerminated(railId, address(this));
        expectDisbursed(address(this), railId, alice, bob, 1, 59);
        payments.terminateRail(alice, bob, nonce, NATIVE_TOKEN);

        Checkpoint memory scratch = payments.latest(alice, NATIVE_TOKEN_ID);
        assertEq(scratch.modifiedEpoch, createdAt + 20, "the epoch the other rail's rate stamped");
        assertEq(scratch.drainRate, 5, "only the other rail still drains");
        assertEq(payments.getRail(railId).settledUpTo, 0, "the rail is gone");

        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 140, "this rail's share of the roll forward comes back");
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 157, "the other rail's 100 and this lockup's 60");
        assertEq(payments.balanceOf(address(auction), NATIVE_TOKEN_ID), 3, "fees");
        assertEq(address(payments).balance, 300, "every attoFIL has an owner");
    }

    /// @dev the two paradigms the benchmark compares, both through executeScript and both
    /// settling once: TERMINATERAIL alone settles implicitly, SETTLERAIL first settles explicitly
    /// and leaves the terminate's own settle covering no blocks
    function _callbackRail(uint64 nonce) internal returns (RailId railId) {
        vm.prank(alice);
        payments.authorize(address(this), CREATE_RAIL);
        railId = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);

        vm.deal(alice, 1000);
        vm.prank(alice);
        payments.deposit{value: 1000}();
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 10);
    }

    function _assertTerminatedUndisbursed(RailId railId) internal view {
        assertEq(payments.getRail(railId).settledUpTo, 0, "the rail is gone");
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 0, "an empty callback script disburses nothing");
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 1000, "so the accrual returns to the payer");
    }

    function testScriptTerminateSettlesThroughTheCallbackOnce() public {
        uint64 nonce = FLAG_CALLBACK;
        RailId railId = _callbackRail(nonce);

        vm.roll(vm.getBlockNumber() + 1);
        vm.expectEmit(false, false, false, false, address(this), 1);
        emit SettleRailParams(RailId.wrap(0), 0, 0, 0, 0);
        payments.executeScript(newScript().setRail(alice, bob, nonce).terminateRail().build());

        assertEq(settles, 1, "the terminate's implicit settle, and nothing after it");
        _assertTerminatedUndisbursed(railId);
    }

    function testScriptSettleThenTerminateSettlesThroughTheCallbackOnce() public {
        uint64 nonce = FLAG_CALLBACK;
        RailId railId = _callbackRail(nonce);

        vm.roll(vm.getBlockNumber() + 1);
        vm.expectEmit(false, false, false, false, address(this), 1);
        emit SettleRailParams(RailId.wrap(0), 0, 0, 0, 0);
        payments.executeScript(
            newScript().setRail(alice, bob, nonce).settleRail(alice, bob, nonce, address(this)).terminateRail().build()
        );

        // SETTLERAIL brings the rail current, so the terminate's settle returns at blocks == 0,
        // before it ever reads FLAG_CALLBACK
        assertEq(settles, 1, "the explicit settle alone");
        _assertTerminatedUndisbursed(railId);
    }
}
