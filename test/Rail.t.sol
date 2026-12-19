// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.37;

import {stdError} from "forge-std/StdError.sol";
import {IERC6909} from "forge-std/interfaces/IERC6909.sol";

import {FilecoinPayTest} from "./FilecoinPayTest.sol";

import {OperatorLibrary} from "../src/lib/Operator.sol";
import {CREATE_RAIL, MODIFY_RAILS, Permissions, TERMINATE_RAIL} from "../src/lib/Permissions.sol";
import {FLAG_CALLBACK, RailId, RailIdLibrary, StreamState} from "../src/lib/RailId.sol";
import {newScript} from "../src/lib/Script.sol";
import {Checkpoint, UserLibrary} from "../src/lib/User.sol";
import {FilecoinPayV2} from "../src/FilecoinPayV2.sol";

contract RailTest is FilecoinPayTest {
    using OperatorLibrary for FilecoinPayV2;
    using RailIdLibrary for address;
    using RailIdLibrary for FilecoinPayV2;
    using UserLibrary for FilecoinPayV2;

    function expectAuthorized(address user, address operator, Permissions permissions) internal {
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.Authorized(user, operator, permissions);
        vm.expectEmit(address(payments));
        emit IERC6909.OperatorSet(user, operator, permissions.isOperator());
    }

    function expectDeposited(address user, uint256 amount) internal {
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(user, address(0), user, NATIVE_TOKEN_ID, amount);
    }

    function expectRailCreated(address payer, address payee, address operator, RailId rail, uint64 nonce) internal {
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.RailCreated(payer, payee, operator, NATIVE_TOKEN_ID, rail, nonce);
    }

    function expectSettled(RailId rail, uint256 settledUpTo, uint256 amount) internal {
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.RailSettled(rail, settledUpTo, amount);
    }

    function expectRateSet(RailId rail, uint88 rate) internal {
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.RailRateSet(rail, rate);
    }

    function expectLockupAdjusted(RailId rail, int256 amount) internal {
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.RailLockupAdjusted(rail, amount);
    }

    function expectTerminated(RailId rail, address terminator) internal {
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.RailTerminated(rail, terminator);
    }

    function expectDisbursed(RailId rail, address operator, address from, address recipient, uint256 fee, uint256 net)
        internal
    {
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.RailDisbursed(rail, fee + net);
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(operator, from, address(auction), NATIVE_TOKEN_ID, fee);
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(operator, from, recipient, NATIVE_TOKEN_ID, net);
    }

    function assertFees(uint256 fees) internal view {
        assertEq(payments.balanceOf(address(auction), NATIVE_TOKEN_ID), fees, "fees");
    }

    function assertCheckpoint(address user, uint128 balance, uint88 drainRate, uint40 modifiedEpoch) internal view {
        Checkpoint memory checkpoint = payments.latest(user, NATIVE_TOKEN_ID);
        assertEq(checkpoint.balance, balance, "balance");
        assertEq(checkpoint.drainRate, drainRate, "drainRate");
        assertEq(checkpoint.modifiedEpoch, modifiedEpoch, "modifiedEpoch");
    }

    function testCreate() public {
        uint64 nonce = 0;

        vm.expectRevert(abi.encodeWithSelector(FilecoinPayV2.Unauthorized.selector, alice, address(this)));
        payments.createRail(alice, bob, nonce, NATIVE_TOKEN);

        vm.prank(alice);
        expectAuthorized(alice, address(this), CREATE_RAIL);
        payments.authorize(address(this), CREATE_RAIL);

        // operator(20) from(20) token(20) recipient(20) nonce(8)
        RailId expectedRailId = RailId.wrap(
            uint256(keccak256(abi.encodePacked(address(this), alice, address(uint160(NATIVE_TOKEN_ID)), bob, nonce)))
        );
        assertEq(
            RailId.unwrap(expectedRailId),
            0xe62b29dc118fb8c05baca2cc83efa4cf9fb131608232ff10cb6fa00a89a80bcb,
            "rail id preimage layout changed"
        );
        expectRailCreated(alice, bob, address(this), expectedRailId, nonce);
        RailId rail = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);
        assertEq(RailId.unwrap(rail), RailId.unwrap(expectedRailId));

        StreamState memory state = payments.getRail(rail);
        assertEq(state.incomingRate, 0);
        assertEq(state.settledUpTo, vm.getBlockNumber());
        assertEq(state.available, 0);

        vm.expectRevert(FilecoinPayV2.Exists.selector);
        payments.createRail(alice, bob, nonce, NATIVE_TOKEN);
    }

    function testRate() public {
        uint64 nonce = 0;

        vm.expectRevert(FilecoinPayV2.RailNotCreated.selector);
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 50);

        vm.prank(alice);
        expectAuthorized(alice, address(this), CREATE_RAIL);
        payments.authorize(address(this), CREATE_RAIL);

        uint40 createdAt = uint40(vm.getBlockNumber());
        RailId rail = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);

        StreamState memory state = payments.getRail(rail);
        assertEq(state.incomingRate, 0);
        assertEq(state.settledUpTo, createdAt);
        assertEq(state.available, 0);

        vm.roll(createdAt + 1);
        uint40 fiftyAt = uint40(vm.getBlockNumber());
        expectSettled(rail, fiftyAt, 0);
        expectRateSet(rail, 50);
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 50);

        state = payments.getRail(rail);
        assertEq(state.incomingRate, 50);
        assertEq(state.settledUpTo, fiftyAt);
        assertEq(state.available, 0);
        assertCheckpoint(alice, 0, 50, fiftyAt);

        vm.roll(fiftyAt + 1);
        uint256 settledUpTo = payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN_ID);
        assertEq(settledUpTo, fiftyAt);

        state = payments.getRail(rail);
        assertEq(state.incomingRate, 50);
        assertEq(state.settledUpTo, fiftyAt);
        assertEq(state.available, 0);

        vm.deal(alice, 500);
        vm.prank(alice);
        expectDeposited(alice, 500);
        payments.deposit{value: 500}();
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 450);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 0);
        assertCheckpoint(alice, 500, 50, fiftyAt);

        state = payments.getRail(rail);
        assertEq(state.incomingRate, 50);
        assertEq(state.settledUpTo, fiftyAt);
        assertEq(state.available, 0);

        expectSettled(rail, fiftyAt + 1, 50);
        expectDisbursed(rail, address(this), alice, bob, 1, 49);
        settledUpTo = payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN_ID);
        assertEq(settledUpTo, fiftyAt + 1);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 450);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 49);
        assertFees(1);
        assertCheckpoint(alice, 500, 50, fiftyAt);
        assertCheckpoint(bob, 49, 0, 0);

        state = payments.getRail(rail);
        assertEq(state.incomingRate, 50);
        assertEq(state.settledUpTo, fiftyAt + 1);
        assertEq(state.available, 0);

        vm.roll(fiftyAt + 10);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 0);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 49);

        expectSettled(rail, fiftyAt + 10, 450);
        expectDisbursed(rail, address(this), alice, bob, 9, 441);
        expectRateSet(rail, 0);
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 0);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 0);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 490);
        assertFees(10);
        assertCheckpoint(alice, 0, 0, fiftyAt + 10);
        assertCheckpoint(bob, 490, 0, 0);

        state = payments.getRail(rail);
        assertEq(state.incomingRate, 0);
        assertEq(state.settledUpTo, fiftyAt + 10);
        assertEq(state.available, 0);
    }

    function testCreateRailScript() public {
        uint64 nonce = 7;

        vm.deal(alice, 500);
        vm.prank(alice);
        payments.deposit{value: 500}();

        bytes memory script = newScript().createRail(alice, bob, nonce).increaseRate(5).lock(100).build();

        vm.expectRevert(abi.encodeWithSelector(FilecoinPayV2.Unauthorized.selector, alice, address(this)));
        payments.executeScript(script);

        vm.prank(alice);
        expectAuthorized(alice, address(this), CREATE_RAIL);
        payments.authorize(address(this), CREATE_RAIL);

        // the payer's grant is in place, so only the scope the script runs under is left to fail
        vm.expectRevert(abi.encodeWithSelector(FilecoinPayV2.Unauthorized.selector, address(this), address(this)));
        payments.executeScript(~MODIFY_RAILS, script);

        RailId expectedRailId = RailIdLibrary.getRailId(address(this).deriveRail(alice, bob, NATIVE_TOKEN_ID, nonce));
        expectRailCreated(alice, bob, address(this), expectedRailId, nonce);
        expectRateSet(expectedRailId, 5);
        expectLockupAdjusted(expectedRailId, 100);
        payments.executeScript(script);

        StreamState memory state = payments.getRail(expectedRailId);
        assertEq(state.incomingRate, 5, "the rail ops after it address the rail it created");
        assertEq(state.available, 100);
        assertEq(state.settledUpTo, vm.getBlockNumber());
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 400);

        vm.expectRevert(FilecoinPayV2.Exists.selector);
        payments.executeScript(script);
    }

    function testSetRailScript() public {
        uint64 nonce = 3;

        vm.prank(alice);
        expectAuthorized(alice, address(this), CREATE_RAIL);
        payments.authorize(address(this), CREATE_RAIL);
        RailId rail = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);

        vm.deal(alice, 500);
        vm.prank(alice);
        payments.deposit{value: 500}();

        // the operator picks up a rail it created in an earlier transaction
        bytes memory script = newScript().setRail(alice, bob, nonce).lock(100).setRate(5).build();
        expectLockupAdjusted(rail, 100);
        expectRateSet(rail, 5);
        payments.executeScript(script);

        StreamState memory state = payments.getRail(rail);
        assertEq(state.available, 100, "the rail ops after it address the rail it named");
        assertEq(state.incomingRate, 5);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 400);

        // deriving from the caller keeps SETRAIL off rails it does not operate
        bytes memory foreign = newScript().setRail(alice, bob, nonce + 1).lock(100).build();
        vm.expectRevert(FilecoinPayV2.RailNotCreated.selector);
        payments.executeScript(foreign);
    }

    function testPayScript() public {
        vm.prank(alice);
        expectAuthorized(alice, address(this), CREATE_RAIL);
        payments.authorize(address(this), CREATE_RAIL);

        vm.deal(alice, 500);
        vm.prank(alice);
        expectDeposited(alice, 500);
        payments.deposit{value: 500}();

        uint64 nonce = FLAG_CALLBACK; // this test should not trigger a callback even with the flag
        bytes memory script = newScript().createRail(alice, bob, nonce).setRate(500).pay(50).build();
        RailId rail = RailIdLibrary.getRailId(address(this).deriveRail(alice, bob, NATIVE_TOKEN_ID, nonce));
        uint256 start = vm.getBlockNumber();

        // the rail is created and settled in one block, so PAY disburses without any RailSettled
        expectRailCreated(alice, bob, address(this), rail, nonce);
        expectRateSet(rail, 500);
        expectDisbursed(rail, address(this), alice, bob, 1, 49);
        payments.executeScript(script);

        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 450);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 49);
        assertFees(1);
        assertCheckpoint(alice, 450, 500, uint40(start));

        vm.roll(start + 1);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 0);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 49);
        assertFees(1);

        vm.expectRevert(FilecoinPayV2.InsufficientBalance.selector);
        payments.executeScript(newScript().setRail(alice, bob, nonce).pay(1).build());

        // 450 funds no whole block at 500, so the settle covers nothing
        expectTerminated(rail, alice);
        vm.prank(alice);
        payments.executeScript(newScript().setRail(alice, bob, nonce).terminateRailBy(address(this)).build());

        assertEq(payments.getRail(rail).settledUpTo, 0, "the rail is gone");
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 450);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 49);
        assertFees(1);
        assertCheckpoint(alice, 450, 0, uint40(start));
    }

    function testTransferAllWithDrain() public {
        address carol = makeAddr("carol");

        uint64 nonce = 0;

        vm.prank(alice);
        expectAuthorized(alice, address(this), CREATE_RAIL);
        payments.authorize(address(this), CREATE_RAIL);
        RailId rail = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);

        vm.deal(alice, 500);
        vm.prank(alice);
        payments.deposit{value: 500}();

        uint256 fiftyAt = vm.getBlockNumber();
        expectRateSet(rail, 50);
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 50);

        vm.roll(fiftyAt + 2);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 400);

        bytes memory script = newScript().transferAll(carol).build();
        vm.prank(alice);
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(alice, alice, carol, NATIVE_TOKEN_ID, 400);
        payments.executeScript(script);

        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 0);
        assertEq(payments.balanceOf(carol, NATIVE_TOKEN_ID), 400, "the sweep leaves what the rail accrued");

        expectSettled(rail, fiftyAt + 2, 100);
        expectDisbursed(rail, address(this), alice, bob, 2, 98);
        assertEq(payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN_ID), fiftyAt + 2);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 98);
        assertFees(2);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 0);
    }

    function testRateTwiceInOneBlock() public {
        uint64 nonce = 0;

        vm.prank(alice);
        expectAuthorized(alice, address(this), CREATE_RAIL);
        payments.authorize(address(this), CREATE_RAIL);
        RailId rail = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);

        vm.deal(alice, 500);
        vm.prank(alice);
        payments.deposit{value: 500}();

        uint256 fiftyAt = vm.getBlockNumber();
        expectRateSet(rail, 50);
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 50);
        expectRateSet(rail, 70);
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 70);

        assertEq(payments.getRail(rail).incomingRate, 70);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 500);

        vm.roll(fiftyAt + 1);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 430, "the payer drains at the rate set last");
    }

    function testRateSumOverflowReverts() public {
        vm.prank(alice);
        payments.authorize(address(this), CREATE_RAIL);
        payments.createRail(alice, bob, 0, NATIVE_TOKEN);
        payments.createRail(alice, bob, 1, NATIVE_TOKEN);

        payments.modifyRate(alice, bob, 0, NATIVE_TOKEN, type(uint88).max);

        vm.expectRevert(stdError.arithmeticError);
        payments.modifyRate(alice, bob, 1, NATIVE_TOKEN, 1);

        bytes memory script = newScript().setRail(alice, bob, 1).setRate(1).build();
        vm.expectRevert(stdError.arithmeticError);
        payments.executeScript(script);

        payments.modifyRate(alice, bob, 0, NATIVE_TOKEN, 1);
        payments.modifyRate(alice, bob, 1, NATIVE_TOKEN, type(uint88).max - 1);
        assertCheckpoint(alice, 0, type(uint88).max, uint40(vm.getBlockNumber()));
    }

    function testSettleRailNotCreated() public {
        uint64 nonce = 0;

        vm.expectRevert(FilecoinPayV2.RailNotCreated.selector);
        payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN_ID);

        // the dispatcher starts on auth.token 0, the native token
        bytes memory script = newScript().settleRail(alice, bob, nonce, address(this)).build();
        vm.expectRevert(FilecoinPayV2.RailNotCreated.selector);
        payments.executeScript(script);
    }

    function testTerminateRailNotCreated() public {
        uint64 nonce = 0;

        vm.expectRevert(FilecoinPayV2.RailNotCreated.selector);
        payments.terminateRail(alice, bob, nonce, NATIVE_TOKEN);

        vm.prank(alice);
        vm.expectRevert(FilecoinPayV2.RailNotCreated.selector);
        payments.terminateRailBy(address(this), bob, nonce, NATIVE_TOKEN);
    }

    function testLock() public {
        uint64 nonce = 0;

        vm.expectRevert(FilecoinPayV2.RailNotCreated.selector);
        payments.lock(alice, bob, nonce, NATIVE_TOKEN, 50);

        vm.expectRevert(FilecoinPayV2.RailNotCreated.selector);
        payments.unlock(alice, bob, nonce, NATIVE_TOKEN, 50);

        vm.prank(alice);
        expectAuthorized(alice, address(this), CREATE_RAIL);
        payments.authorize(address(this), CREATE_RAIL);

        uint40 createdAt = uint40(vm.getBlockNumber());
        RailId rail = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);

        StreamState memory state = payments.getRail(rail);
        assertEq(state.incomingRate, 0);
        assertEq(state.settledUpTo, createdAt);
        assertEq(state.available, 0);

        vm.expectRevert(FilecoinPayV2.InsufficientBalance.selector);
        payments.lock(alice, bob, nonce, NATIVE_TOKEN, 50);

        vm.deal(alice, 500);
        vm.prank(alice);
        expectDeposited(alice, 500);
        payments.deposit{value: 500}();
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 500);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 0);

        expectLockupAdjusted(rail, 50);
        payments.lock(alice, bob, nonce, NATIVE_TOKEN, 50);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 450);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 0);

        expectDisbursed(rail, address(this), alice, bob, 0, 25);
        payments.disburse(alice, bob, nonce, NATIVE_TOKEN, 25);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 450);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 25);

        vm.expectRevert(stdError.arithmeticError);
        payments.unlock(alice, bob, nonce, NATIVE_TOKEN, 50);

        expectLockupAdjusted(rail, -25);
        payments.unlock(alice, bob, nonce, NATIVE_TOKEN, 25);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 475);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 25);
    }

    function testDebt() public {
        uint64 nonce = 0;

        vm.deal(alice, 500);
        vm.prank(alice);
        expectDeposited(alice, 100);
        payments.deposit{value: 100}();
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 100);

        vm.prank(alice);
        expectAuthorized(alice, address(this), CREATE_RAIL);
        payments.authorize(address(this), CREATE_RAIL);

        RailId expectedRailId = RailIdLibrary.getRailId(address(this).deriveRail(alice, bob, NATIVE_TOKEN_ID, nonce));
        expectRailCreated(alice, bob, address(this), expectedRailId, nonce);
        RailId railId = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);
        assertEq(RailId.unwrap(railId), RailId.unwrap(expectedRailId));

        uint256 fiftyAt = vm.getBlockNumber();
        expectRateSet(railId, 40);
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 40);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 100);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 0);

        expectLockupAdjusted(railId, 30);
        payments.lock(alice, bob, nonce, NATIVE_TOKEN, 30);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 70);

        vm.roll(fiftyAt + 1);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 30);

        vm.roll(fiftyAt + 2);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 0);

        vm.expectRevert(FilecoinPayV2.Behind.selector);
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 5);

        vm.expectRevert(FilecoinPayV2.InsufficientBalance.selector);
        payments.lock(alice, bob, nonce, NATIVE_TOKEN, 5);

        expectDisbursed(railId, address(this), alice, bob, 0, 5);
        payments.disburse(alice, bob, nonce, NATIVE_TOKEN, 5);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 5);
        assertFees(0);

        expectLockupAdjusted(railId, -20);
        payments.unlock(alice, bob, nonce, NATIVE_TOKEN, 20);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 10);

        expectSettled(railId, fiftyAt + 2, 80);
        expectDisbursed(railId, address(this), alice, bob, 1, 79);
        expectRateSet(railId, 5);
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 5);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 10);

        vm.roll(fiftyAt + 3);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 5);

        vm.roll(fiftyAt + 4);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 0);

        vm.roll(fiftyAt + 5);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 0);

        // settling covers two of the three blocks, and the lockup covers the third exactly
        expectSettled(railId, fiftyAt + 4, 10);
        expectDisbursed(railId, address(this), alice, bob, 0, 10);
        expectTerminated(railId, address(this));
        expectDisbursed(railId, address(this), alice, bob, 0, 5);
        payments.terminateRail(alice, bob, nonce, NATIVE_TOKEN);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 0, "the lockup went to the debt, not back");
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 99, "every deposited attoFIL left alice");
        assertFees(1);
    }

    function testTerminateSplitsLockupBetweenDebtAndRefund() public {
        uint64 nonce = 0;

        vm.prank(alice);
        expectAuthorized(alice, address(this), CREATE_RAIL);
        payments.authorize(address(this), CREATE_RAIL);
        RailId rail = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);

        vm.deal(alice, 300);
        vm.prank(alice);
        payments.deposit{value: 300}();

        uint256 start = vm.getBlockNumber();
        expectRateSet(rail, 50);
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 50);
        expectLockupAdjusted(rail, 150);
        payments.lock(alice, bob, nonce, NATIVE_TOKEN, 150);

        // 150 funds three blocks, so the fourth is one block of debt against a lockup of 150
        vm.roll(start + 4);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 0);

        expectSettled(rail, start + 3, 150);
        expectDisbursed(rail, address(this), alice, bob, 3, 147);
        expectTerminated(rail, address(this));
        expectDisbursed(rail, address(this), alice, bob, 1, 49);
        payments.terminateRail(alice, bob, nonce, NATIVE_TOKEN);

        assertEq(payments.getRail(rail).settledUpTo, 0, "the rail is gone");
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 196, "three blocks settled and one came out of the lockup");
        assertFees(4);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 100, "the lockup the debt did not need");
    }

    function testTerminateByPayerForfeitsWholeLockup() public {
        uint64 nonce = 0;

        vm.prank(alice);
        expectAuthorized(alice, address(this), CREATE_RAIL);
        payments.authorize(address(this), CREATE_RAIL);
        RailId rail = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);

        vm.deal(alice, 300);
        vm.prank(alice);
        payments.deposit{value: 300}();

        uint256 start = vm.getBlockNumber();
        expectRateSet(rail, 50);
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 50);
        expectLockupAdjusted(rail, 150);
        payments.lock(alice, bob, nonce, NATIVE_TOKEN, 150);

        vm.roll(start + 4);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 0);

        expectSettled(rail, start + 3, 150);
        expectDisbursed(rail, address(this), alice, bob, 3, 147);
        expectTerminated(rail, alice);
        expectDisbursed(rail, address(this), alice, bob, 3, 147);
        vm.prank(alice);
        payments.terminateRailBy(address(this), bob, nonce, NATIVE_TOKEN);

        assertEq(payments.getRail(rail).settledUpTo, 0, "the rail is gone");
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 294, "one block of debt took the whole lockup");
        assertFees(6);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 0, "the payer who walked away gets no refund");
    }

    /// @dev settleRail is the one entry point left that derives a rail from a token id rather than
    /// from an address, so it is where a token id wider than an address has to be refused
    function testSettleRejectsInvalidToken() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

        uint64 nonce = 0;

        vm.prank(alice);
        payments.authorize(address(this), CREATE_RAIL);
        RailId rail = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);

        vm.deal(alice, 1000);
        vm.prank(alice);
        payments.deposit{value: 1000}();

        uint256 start = vm.getBlockNumber();
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 1);
        expectLockupAdjusted(rail, 500);
        payments.lock(alice, bob, nonce, NATIVE_TOKEN, 500);
        vm.roll(start + 10);

        // same low 20 bytes as NATIVE_TOKEN_ID, so it derives the native rail
        uint256 invalidToken = 1 << 200;

        vm.expectRevert(FilecoinPayV2.InvalidToken.selector);
        payments.settleRail(address(this), alice, bob, nonce, invalidToken);

        assertEq(payments.getRail(rail).available, 500, "the rail keeps its lockup");
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 0, "and settles nothing");
    }

    function testTerminateByPayerScriptForfeitsWholeLockup() public {
        uint64 nonce = 0;

        vm.prank(alice);
        expectAuthorized(alice, address(this), CREATE_RAIL);
        payments.authorize(address(this), CREATE_RAIL);
        RailId rail = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);

        vm.deal(alice, 300);
        vm.prank(alice);
        payments.deposit{value: 300}();

        uint256 start = vm.getBlockNumber();
        expectRateSet(rail, 50);
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 50);
        expectLockupAdjusted(rail, 150);
        payments.lock(alice, bob, nonce, NATIVE_TOKEN, 150);

        vm.roll(start + 4);
        bytes memory script = newScript().setRail(alice, bob, nonce).terminateRailBy(address(this)).build();

        expectSettled(rail, start + 3, 150);
        expectDisbursed(rail, address(this), alice, bob, 3, 147);
        expectTerminated(rail, alice);
        expectDisbursed(rail, address(this), alice, bob, 3, 147);
        vm.prank(alice);
        payments.executeScript(script);

        assertEq(payments.getRail(rail).settledUpTo, 0, "the rail is gone");
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 294, "one block of debt took the whole lockup");
        assertFees(6);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 0, "the payer who walked away gets no refund");
    }

    /// @dev sudo makes the operator the payer for the rest of the script, forfeit rule included
    function testTerminateBySudoedPayerForfeitsWholeLockup() public {
        uint64 nonce = 0;

        vm.prank(alice);
        expectAuthorized(alice, address(this), CREATE_RAIL | TERMINATE_RAIL);
        payments.authorize(address(this), CREATE_RAIL | TERMINATE_RAIL);
        RailId rail = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);

        vm.deal(alice, 300);
        vm.prank(alice);
        payments.deposit{value: 300}();

        uint256 start = vm.getBlockNumber();
        expectRateSet(rail, 50);
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 50);
        expectLockupAdjusted(rail, 150);
        payments.lock(alice, bob, nonce, NATIVE_TOKEN, 150);

        vm.roll(start + 4);
        bytes memory script = newScript().sudo(alice).setRail(alice, bob, nonce).terminateRailBy(address(this)).build();

        expectSettled(rail, start + 3, 150);
        expectDisbursed(rail, address(this), alice, bob, 3, 147);
        expectTerminated(rail, alice);
        expectDisbursed(rail, address(this), alice, bob, 3, 147);
        payments.executeScript(script);

        assertEq(payments.getRail(rail).settledUpTo, 0, "the rail is gone");
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 294, "one block of debt took the whole lockup");
        assertFees(6);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 0, "the delegate forfeited the lockup as the payer");
    }

    /// @dev https://github.com/FilOzone/filecoin-pay-v2/issues/28
    function testCreateRailCannotEndAnotherOperatorsRail() public {
        address appA = makeAddr("appA");
        address appB = makeAddr("appB");
        uint64 nonce = 1;

        vm.deal(alice, 10);
        vm.startPrank(alice);
        payments.deposit{value: 10}();
        payments.authorize(appA, CREATE_RAIL);
        // every grant of alice's but the one that ends her rails
        payments.authorize(appB, ~TERMINATE_RAIL);
        vm.stopPrank();

        RailId rail = RailIdLibrary.getRailId(appA.deriveRail(alice, bob, NATIVE_TOKEN_ID, nonce));

        vm.startPrank(appA);
        payments.createRail(alice, bob, nonce, NATIVE_TOKEN);
        expectLockupAdjusted(rail, 4);
        payments.lock(alice, bob, nonce, NATIVE_TOKEN, 4);
        vm.stopPrank();

        bytes memory script = newScript().sudo(alice).setRail(alice, bob, nonce).terminateRailBy(appA).build();
        vm.prank(appB);
        vm.expectRevert(abi.encodeWithSelector(FilecoinPayV2.Unauthorized.selector, alice, appB));
        payments.executeScript(script);

        assertEq(payments.getRail(rail).available, 4, "appA's rail outlives appB's script");
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 0);

        // alice keeps the exit she alone can delegate, forfeit and all
        vm.prank(alice);
        expectTerminated(rail, alice);
        payments.terminateRailBy(appA, bob, nonce, NATIVE_TOKEN);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 6);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 4);
    }

    /// @dev https://github.com/FilOzone/filecoin-pay-v2/issues/30
    function testSudoCannotReachRailsWithoutModifyRails() public {
        address carol = makeAddr("carol");
        address mallory = makeAddr("mallory");
        uint64 nonce = 1;

        vm.deal(alice, 1000);
        vm.startPrank(alice);
        payments.deposit{value: 1000}();
        payments.authorize(carol, CREATE_RAIL);
        vm.stopPrank();
        vm.prank(carol);
        payments.createRail(alice, bob, nonce, NATIVE_TOKEN);
        RailId rail = RailIdLibrary.getRailId(carol.deriveRail(alice, bob, NATIVE_TOKEN_ID, nonce));

        // every grant of carol's but the one that says anything about the rails she runs
        vm.prank(carol);
        payments.authorize(mallory, ~MODIFY_RAILS);

        bytes memory script = newScript().sudo(carol).setRail(alice, bob, nonce).lock(950).disburseAll().build();
        vm.prank(mallory);
        vm.expectRevert(abi.encodeWithSelector(FilecoinPayV2.Unauthorized.selector, carol, mallory));
        payments.executeScript(script);

        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 1000);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 0);

        vm.prank(carol);
        payments.authorize(mallory, MODIFY_RAILS);
        expectLockupAdjusted(rail, 950);
        expectDisbursed(rail, carol, alice, bob, 19, 931);
        vm.prank(mallory);
        payments.executeScript(script);

        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 50);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 931);
        assertFees(19);
    }

    function testTerminateForgivesDebtBeyondLockup() public {
        uint64 nonce = 0;

        vm.prank(alice);
        expectAuthorized(alice, address(this), CREATE_RAIL);
        payments.authorize(address(this), CREATE_RAIL);
        RailId rail = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);

        vm.deal(alice, 300);
        vm.prank(alice);
        payments.deposit{value: 300}();

        uint256 start = vm.getBlockNumber();
        expectRateSet(rail, 50);
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 50);
        expectLockupAdjusted(rail, 20);
        payments.lock(alice, bob, nonce, NATIVE_TOKEN, 20);

        // 280 funds five whole blocks, leaving three owed against a lockup of 20
        vm.roll(start + 8);
        expectSettled(rail, start + 5, 250);
        expectDisbursed(rail, address(this), alice, bob, 5, 245);
        expectTerminated(rail, address(this));
        expectDisbursed(rail, address(this), alice, bob, 0, 20);
        payments.terminateRail(alice, bob, nonce, NATIVE_TOKEN);

        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 265, "250 settled plus the whole lockup");
        assertFees(5);
        assertEq(
            payments.balanceOf(alice, NATIVE_TOKEN_ID), 30, "what no whole block could settle stays with the payer"
        );
    }

    function testTerminateRailScript() public {
        uint64 nonce = 5;

        vm.prank(alice);
        expectAuthorized(alice, address(this), CREATE_RAIL);
        payments.authorize(address(this), CREATE_RAIL);
        RailId rail = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);

        vm.deal(alice, 500);
        vm.prank(alice);
        payments.deposit{value: 500}();

        uint256 start = vm.getBlockNumber();
        expectRateSet(rail, 50);
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 50);
        expectLockupAdjusted(rail, 100);
        payments.lock(alice, bob, nonce, NATIVE_TOKEN, 100);

        vm.roll(start + 2);
        bytes memory script = newScript().setRail(alice, bob, nonce).terminateRail().build();

        vm.expectRevert(abi.encodeWithSelector(FilecoinPayV2.Unauthorized.selector, address(this), address(this)));
        payments.executeScript(~MODIFY_RAILS, script);

        expectSettled(rail, start + 2, 100);
        expectDisbursed(rail, address(this), alice, bob, 2, 98);
        expectTerminated(rail, address(this));
        payments.executeScript(script);

        assertEq(payments.getRail(rail).settledUpTo, 0, "the operator ended the rail its own identity derives");
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 98, "two blocks at 50");
        assertFees(2);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 400, "the lockup owed nothing");
    }

    function testTerminateRailByScript() public {
        address carol = makeAddr("carol");

        uint64 nonce = 9;

        vm.prank(alice);
        expectAuthorized(alice, address(this), CREATE_RAIL);
        payments.authorize(address(this), CREATE_RAIL);
        RailId rail = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);

        vm.deal(alice, 500);
        vm.prank(alice);
        payments.deposit{value: 500}();

        uint256 start = vm.getBlockNumber();
        expectRateSet(rail, 50);
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 50);

        bytes memory script = newScript().setRail(alice, bob, nonce).terminateRailBy(address(this)).build();

        // the op derives the rail from the payer the script authenticated as, which carol is not
        vm.prank(carol);
        vm.expectRevert(FilecoinPayV2.RailNotCreated.selector);
        payments.executeScript(script);

        vm.roll(start + 2);
        expectSettled(rail, start + 2, 100);
        expectDisbursed(rail, address(this), alice, bob, 2, 98);
        expectTerminated(rail, alice);
        vm.prank(alice);
        payments.executeScript(script);

        assertEq(payments.getRail(rail).settledUpTo, 0, "the payer ended it without the operator");
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN_ID), 98);
        assertFees(2);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 400);
    }

    /// @dev the ceiling Checkpoint claims: the whole supply draining at the widest rate for 2**38 epochs
    function testBalanceHoldsTheClaimedSupplyAndSpan() public {
        uint128 supply = 1 << 127;
        uint88 rate = type(uint88).max;
        uint256 span = 1 << 38;

        expectAuthorized(alice, address(this), CREATE_RAIL);
        vm.prank(alice);
        payments.authorize(address(this), CREATE_RAIL);

        uint256 createdAt = vm.getBlockNumber();
        // a rail to the payer herself credits the balance that her own drain charges
        RailId rail = payments.createRail(alice, alice, 0, NATIVE_TOKEN);

        vm.deal(alice, supply);
        vm.prank(alice);
        payments.deposit{value: supply}();
        payments.modifyRate(alice, alice, 0, NATIVE_TOKEN, rate);
        assertCheckpoint(alice, supply, rate, uint40(createdAt));

        vm.roll(createdAt + span);
        uint256 accrued = uint256(rate) * span;
        uint128 fee = uint128(accrued / 50);
        expectSettled(rail, createdAt + span, accrued);
        expectDisbursed(rail, address(this), alice, alice, fee, accrued - fee);
        payments.settleRail(address(this), alice, alice, 0, NATIVE_TOKEN_ID);

        uint256 peak = uint256(supply) + accrued;
        assertEq(peak, (1 << 127) + (1 << 126) - (1 << 38), "three quarters of uint128");
        assertLt(peak, 1 << 128, "the credit did not wrap");
        assertCheckpoint(alice, uint128(peak - fee), rate, uint40(createdAt));
        assertFees(fee);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), supply - fee, "the drain matches the credit");

        // the roll-forward charges the whole span at the whole rate
        payments.modifyRate(alice, alice, 0, NATIVE_TOKEN, 0);
        assertCheckpoint(alice, supply - fee, 0, uint40(createdAt + span));
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), supply - fee, "every attoFIL but the fee is still alice's");
    }
}
