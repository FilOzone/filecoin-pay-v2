// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.37;

import {stdError} from "forge-std/StdError.sol";
import {Test} from "forge-std/Test.sol";
import {IERC6909} from "forge-std/interfaces/IERC6909.sol";

import {ALL, CREATE_RAIL, Permissions} from "../src/lib/Permissions.sol";
import {RailId, RailIdLibrary, StreamState} from "../src/lib/RailId.sol";
import {newScript} from "../src/lib/Script.sol";
import {Checkpoint, UserLibrary} from "../src/lib/User.sol";
import {FilecoinPayV2, TERMINATION_NOTICE} from "../src/FilecoinPayV2.sol";

contract RailTest is Test {
    using RailIdLibrary for address;
    using RailIdLibrary for FilecoinPayV2;
    using UserLibrary for FilecoinPayV2;

    FilecoinPayV2 internal payments;

    uint256 constant NATIVE_TOKEN = 0;

    function setUp() public {
        payments = new FilecoinPayV2();
    }

    function expectAuthorized(address user, address operator, Permissions permissions) internal {
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.Authorized(user, operator, permissions);
    }

    function expectSettled(RailId rail, uint256 settledUpTo, uint256 amount) internal {
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.RailSettled(rail, settledUpTo, amount);
    }

    function expectRateSet(RailId rail, uint88 rate) internal {
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.RailRateSet(rail, rate);
    }

    function expectTerminated(RailId rail, address terminator) internal {
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.RailTerminated(rail, terminator);
    }

    function assertCheckpoint(address user, uint128 balance, uint88 drainRate, uint40 modifiedEpoch) internal view {
        Checkpoint memory checkpoint = payments.latest(user, NATIVE_TOKEN);
        assertEq(checkpoint.balance, balance, "balance");
        assertEq(checkpoint.drainRate, drainRate, "drainRate");
        assertEq(checkpoint.modifiedEpoch, modifiedEpoch, "modifiedEpoch");
    }

    function testCreate() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

        uint64 nonce = 0;

        vm.expectRevert(abi.encodeWithSelector(FilecoinPayV2.Unauthorized.selector, alice, address(this)));
        payments.createRail(alice, bob, nonce, NATIVE_TOKEN);

        vm.prank(alice);
        expectAuthorized(alice, address(this), CREATE_RAIL);
        vm.expectEmit(address(payments));
        emit IERC6909.OperatorSet(alice, address(this), false);
        payments.authorize(address(this), CREATE_RAIL);

        // operator(20) from(20) token(20) recipient(20) nonce(8)
        RailId expectedRailId = RailId.wrap(
            uint256(keccak256(abi.encodePacked(address(this), alice, address(uint160(NATIVE_TOKEN)), bob, nonce)))
        );
        assertEq(
            RailId.unwrap(expectedRailId),
            0xe62b29dc118fb8c05baca2cc83efa4cf9fb131608232ff10cb6fa00a89a80bcb,
            "rail id preimage layout changed"
        );
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.RailCreated(alice, bob, address(this), NATIVE_TOKEN, expectedRailId, nonce);
        RailId rail = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);
        assertEq(RailId.unwrap(rail), RailId.unwrap(expectedRailId));

        StreamState memory state = payments.getRail(rail);
        assertEq(state.incomingRate, 0);
        assertEq(state.settledUpTo, vm.getBlockNumber());
        assertEq(state.available, 0);

        vm.expectRevert(FilecoinPayV2.Exists.selector);
        payments.createRail(alice, bob, nonce, NATIVE_TOKEN);

        uint256 invalidToken = (1 << 160) | uint256(uint160(makeAddr("erc20")));
        vm.expectRevert(FilecoinPayV2.InvalidToken.selector);
        payments.createRail(alice, bob, nonce, invalidToken);
    }

    function testRate() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

        uint64 nonce = 0;

        vm.expectRevert(FilecoinPayV2.RailNotCreated.selector);
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 50);

        vm.prank(alice);
        expectAuthorized(alice, address(this), CREATE_RAIL);
        vm.expectEmit(address(payments));
        emit IERC6909.OperatorSet(alice, address(this), false);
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
        uint256 settledUpTo = payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN);
        assertEq(settledUpTo, fiftyAt);

        state = payments.getRail(rail);
        assertEq(state.incomingRate, 50);
        assertEq(state.settledUpTo, fiftyAt);
        assertEq(state.available, 0);

        vm.deal(alice, 500);
        vm.prank(alice);
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(alice, address(0), alice, NATIVE_TOKEN, 500);
        payments.deposit{value: 500}();
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 450);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 0);
        assertCheckpoint(alice, 500, 50, fiftyAt);

        state = payments.getRail(rail);
        assertEq(state.incomingRate, 50);
        assertEq(state.settledUpTo, fiftyAt);
        assertEq(state.available, 0);

        expectSettled(rail, fiftyAt + 1, 50);
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(address(this), alice, bob, NATIVE_TOKEN, 50);
        settledUpTo = payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN);
        assertEq(settledUpTo, fiftyAt + 1);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 450);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 50);
        assertCheckpoint(alice, 500, 50, fiftyAt);
        assertCheckpoint(bob, 50, 0, 0);

        state = payments.getRail(rail);
        assertEq(state.incomingRate, 50);
        assertEq(state.settledUpTo, fiftyAt + 1);
        assertEq(state.available, 0);

        vm.roll(fiftyAt + 10);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 0);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 50);

        expectSettled(rail, fiftyAt + 10, 450);
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(address(this), alice, bob, NATIVE_TOKEN, 450);
        expectRateSet(rail, 0);
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 0);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 0);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 500);
        assertCheckpoint(alice, 0, 0, fiftyAt + 10);
        assertCheckpoint(bob, 500, 0, 0);

        state = payments.getRail(rail);
        assertEq(state.incomingRate, 0);
        assertEq(state.settledUpTo, fiftyAt + 10);
        assertEq(state.available, 0);
    }

    function testCreateRailScript() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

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

        vm.expectRevert(abi.encodeWithSelector(FilecoinPayV2.Unauthorized.selector, alice, address(this)));
        payments.executeScript(ALL & ~CREATE_RAIL, script);

        RailId expectedRailId = RailIdLibrary.getRailId(address(this).deriveRail(alice, bob, NATIVE_TOKEN, nonce));
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.RailCreated(alice, bob, address(this), NATIVE_TOKEN, expectedRailId, nonce);
        expectRateSet(expectedRailId, 5);
        payments.executeScript(script);

        StreamState memory state = payments.getRail(expectedRailId);
        assertEq(state.incomingRate, 5, "the rail ops after it address the rail it created");
        assertEq(state.available, 100);
        assertEq(state.settledUpTo, vm.getBlockNumber());
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 400);

        vm.expectRevert(FilecoinPayV2.Exists.selector);
        payments.executeScript(script);
    }

    function testSetRailScript() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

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
        expectRateSet(rail, 5);
        payments.executeScript(script);

        StreamState memory state = payments.getRail(rail);
        assertEq(state.available, 100, "the rail ops after it address the rail it named");
        assertEq(state.incomingRate, 5);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 400);

        // deriving from the caller keeps SETRAIL off rails it does not operate
        bytes memory foreign = newScript().setRail(alice, bob, nonce + 1).lock(100).build();
        vm.expectRevert(FilecoinPayV2.RailNotCreated.selector);
        payments.executeScript(foreign);
    }

    function testTransferAllWithDrain() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");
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
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 400);

        bytes memory script = newScript().transferAll(carol).build();
        vm.prank(alice);
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(alice, alice, carol, NATIVE_TOKEN, 400);
        payments.executeScript(script);

        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 0);
        assertEq(payments.balanceOf(carol, NATIVE_TOKEN), 400, "the sweep leaves what the rail accrued");

        expectSettled(rail, fiftyAt + 2, 100);
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(address(this), alice, bob, NATIVE_TOKEN, 100);
        assertEq(payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN), fiftyAt + 2);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 100);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 0);
    }

    function testRateTwiceInOneBlock() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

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
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 500);

        vm.roll(fiftyAt + 1);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 430, "the payer drains at the rate set last");
    }

    function testRateSumOverflowReverts() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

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
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

        uint64 nonce = 0;

        vm.expectRevert(FilecoinPayV2.RailNotCreated.selector);
        payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN);

        // the dispatcher starts on auth.token 0, the native token
        bytes memory script = newScript().settleRail(alice, bob, nonce, address(this)).build();
        vm.expectRevert(FilecoinPayV2.RailNotCreated.selector);
        payments.executeScript(script);
    }

    function testLock() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

        uint64 nonce = 0;

        vm.expectRevert(FilecoinPayV2.RailNotCreated.selector);
        payments.lock(alice, bob, nonce, NATIVE_TOKEN, 50);

        vm.expectRevert(FilecoinPayV2.RailNotCreated.selector);
        payments.unlock(alice, bob, nonce, NATIVE_TOKEN, 50);

        vm.prank(alice);
        expectAuthorized(alice, address(this), CREATE_RAIL);
        vm.expectEmit(address(payments));
        emit IERC6909.OperatorSet(alice, address(this), false);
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
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(alice, address(0), alice, NATIVE_TOKEN, 500);
        payments.deposit{value: 500}();
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 500);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 0);

        payments.lock(alice, bob, nonce, NATIVE_TOKEN, 50);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 450);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 0);

        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(address(this), alice, bob, NATIVE_TOKEN, 25);
        payments.disburse(alice, bob, nonce, NATIVE_TOKEN, 25);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 450);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 25);

        vm.expectRevert(stdError.arithmeticError);
        payments.unlock(alice, bob, nonce, NATIVE_TOKEN, 50);

        payments.unlock(alice, bob, nonce, NATIVE_TOKEN, 25);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 475);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 25);
    }

    function testDebt() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

        uint64 nonce = 0;

        vm.deal(alice, 500);
        vm.prank(alice);
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(alice, address(0), alice, NATIVE_TOKEN, 100);
        payments.deposit{value: 100}();
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 100);

        vm.prank(alice);
        expectAuthorized(alice, address(this), CREATE_RAIL);
        vm.expectEmit(address(payments));
        emit IERC6909.OperatorSet(alice, address(this), false);
        payments.authorize(address(this), CREATE_RAIL);

        RailId expectedRailId = RailIdLibrary.getRailId(address(this).deriveRail(alice, bob, NATIVE_TOKEN, nonce));
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.RailCreated(alice, bob, address(this), NATIVE_TOKEN, expectedRailId, nonce);
        RailId railId = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);
        assertEq(RailId.unwrap(railId), RailId.unwrap(expectedRailId));

        uint256 fiftyAt = vm.getBlockNumber();
        expectRateSet(railId, 40);
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 40);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 100);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 0);

        payments.lock(alice, bob, nonce, NATIVE_TOKEN, 30);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 70);

        vm.roll(fiftyAt + 1);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 30);

        vm.roll(fiftyAt + 2);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 0);

        vm.expectRevert(FilecoinPayV2.Behind.selector);
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 5);

        vm.expectRevert(FilecoinPayV2.InsufficientBalance.selector);
        payments.lock(alice, bob, nonce, NATIVE_TOKEN, 5);

        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(address(this), alice, bob, NATIVE_TOKEN, 5);
        payments.disburse(alice, bob, nonce, NATIVE_TOKEN, 5);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 5);

        payments.unlock(alice, bob, nonce, NATIVE_TOKEN, 20);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 10);

        expectSettled(railId, fiftyAt + 2, 80);
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(address(this), alice, bob, NATIVE_TOKEN, 80);
        expectRateSet(railId, 5);
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 5);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 10);

        vm.roll(fiftyAt + 3);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 5);

        vm.roll(fiftyAt + 4);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 0);

        vm.roll(fiftyAt + 5);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 0);

        // settling covers two of the three blocks, and the lockup covers the third exactly
        expectSettled(railId, fiftyAt + 4, 10);
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(address(this), alice, bob, NATIVE_TOKEN, 10);
        expectTerminated(railId, address(this));
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(address(this), alice, bob, NATIVE_TOKEN, 5);
        payments.terminateRail(address(this), alice, bob, nonce, NATIVE_TOKEN);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 0, "the lockup went to the debt, not back");
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 100, "every deposited attoFIL reached bob");
    }

    function testTerminateSplitsLockupBetweenDebtAndRefund() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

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
        payments.lock(alice, bob, nonce, NATIVE_TOKEN, 150);

        // 150 funds three blocks, so the fourth is one block of debt against a lockup of 150
        vm.roll(start + 4);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 0);

        expectSettled(rail, start + 3, 150);
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(address(this), alice, bob, NATIVE_TOKEN, 150);
        expectTerminated(rail, address(this));
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(address(this), alice, bob, NATIVE_TOKEN, 50);
        payments.terminateRail(address(this), alice, bob, nonce, NATIVE_TOKEN);

        assertEq(payments.getRail(rail).settledUpTo, 0, "the rail is gone");
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 200, "three blocks settled and one came out of the lockup");
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 100, "the lockup the debt did not need");
    }

    function testTerminateByPayerForfeitsWholeLockup() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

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
        payments.lock(alice, bob, nonce, NATIVE_TOKEN, 150);

        vm.roll(start + 4);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 0);

        expectSettled(rail, start + 3, 150);
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(address(this), alice, bob, NATIVE_TOKEN, 150);
        expectTerminated(rail, alice);
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(alice, alice, bob, NATIVE_TOKEN, 150);
        vm.prank(alice);
        payments.terminateRail(address(this), alice, bob, nonce, NATIVE_TOKEN);

        assertEq(payments.getRail(rail).settledUpTo, 0, "the rail is gone");
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 300, "one block of debt took the whole lockup");
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 0, "the payer who walked away gets no refund");
    }

    function testTerminateRejectsInvalidToken() public {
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
        payments.lock(alice, bob, nonce, NATIVE_TOKEN, 500);
        vm.roll(start + 10);

        // same low 20 bytes as NATIVE_TOKEN, so it derives the native rail
        uint256 invalidToken = 1 << 200;

        vm.expectRevert(FilecoinPayV2.InvalidToken.selector);
        vm.prank(alice);
        payments.terminateRail(address(this), alice, bob, nonce, invalidToken);

        vm.expectRevert(FilecoinPayV2.InvalidToken.selector);
        payments.terminateRail(address(this), alice, bob, nonce, invalidToken);

        assertEq(payments.getRail(rail).available, 500, "the rail keeps its lockup");
    }

    function testTerminateByPayerScriptForfeitsWholeLockup() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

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
        payments.lock(alice, bob, nonce, NATIVE_TOKEN, 150);

        vm.roll(start + 4);
        bytes memory script = newScript().setRail(alice, bob, nonce).terminateRailBy(address(this)).build();

        expectSettled(rail, start + 3, 150);
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(address(this), alice, bob, NATIVE_TOKEN, 150);
        expectTerminated(rail, alice);
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(alice, alice, bob, NATIVE_TOKEN, 150);
        vm.prank(alice);
        payments.executeScript(script);

        assertEq(payments.getRail(rail).settledUpTo, 0, "the rail is gone");
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 300, "one block of debt took the whole lockup");
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 0, "the payer who walked away gets no refund");
    }

    /// @dev sudo makes the operator the payer for the rest of the script, forfeit rule included
    function testTerminateBySudoedPayerForfeitsWholeLockup() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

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
        payments.lock(alice, bob, nonce, NATIVE_TOKEN, 150);

        vm.roll(start + 4);
        bytes memory script = newScript().sudo(alice).setRail(alice, bob, nonce).terminateRailBy(address(this)).build();

        expectSettled(rail, start + 3, 150);
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(address(this), alice, bob, NATIVE_TOKEN, 150);
        expectTerminated(rail, alice);
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(address(this), alice, bob, NATIVE_TOKEN, 150);
        payments.executeScript(script);

        assertEq(payments.getRail(rail).settledUpTo, 0, "the rail is gone");
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 300, "one block of debt took the whole lockup");
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 0, "the operator forfeited the lockup as the payer");
    }

    function testTerminateForgivesDebtBeyondLockup() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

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
        payments.lock(alice, bob, nonce, NATIVE_TOKEN, 20);

        // 280 funds five whole blocks, leaving three owed against a lockup of 20
        vm.roll(start + 8);
        expectSettled(rail, start + 5, 250);
        expectTerminated(rail, address(this));
        payments.terminateRail(address(this), alice, bob, nonce, NATIVE_TOKEN);

        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 270, "250 settled plus the whole lockup");
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 30, "what no whole block could settle stays with the payer");
    }

    function testTerminateByPayerForfeitsOnlyTheNotice() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

        uint64 nonce = 0;

        vm.prank(alice);
        payments.authorize(address(this), CREATE_RAIL);
        RailId rail = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);

        vm.deal(alice, 100_000);
        vm.prank(alice);
        payments.deposit{value: 100_000}();

        uint256 start = vm.getBlockNumber();
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 1);
        payments.lock(alice, bob, nonce, NATIVE_TOKEN, TERMINATION_NOTICE + 500);

        vm.roll(start + 10);
        expectSettled(rail, start + 10, 10);
        expectTerminated(rail, alice);
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(alice, alice, bob, NATIVE_TOKEN, TERMINATION_NOTICE);
        vm.prank(alice);
        payments.terminateRail(address(this), alice, bob, nonce, NATIVE_TOKEN);

        assertEq(payments.getRail(rail).settledUpTo, 0, "the rail is gone");
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 10 + TERMINATION_NOTICE, "ten blocks and the notice");
        assertEq(
            payments.balanceOf(alice, NATIVE_TOKEN),
            100_000 - 10 - TERMINATION_NOTICE,
            "the lockup beyond the notice came back"
        );
    }

    function testTerminateByPayerScriptForfeitsDebtAndNotice() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

        uint64 nonce = 0;

        vm.prank(alice);
        payments.authorize(address(this), CREATE_RAIL);
        RailId rail = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);

        vm.deal(alice, 87_000);
        vm.prank(alice);
        payments.deposit{value: 87_000}();

        uint256 start = vm.getBlockNumber();
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 1);
        payments.lock(alice, bob, nonce, NATIVE_TOKEN, 86_900);

        // 100 spendable funds 100 blocks, leaving 50 owed
        vm.roll(start + 150);
        bytes memory script = newScript().setRail(alice, bob, nonce).terminateRailBy(address(this)).build();
        expectSettled(rail, start + 100, 100);
        expectTerminated(rail, alice);
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(alice, alice, bob, NATIVE_TOKEN, 50 + TERMINATION_NOTICE);
        vm.prank(alice);
        payments.executeScript(script);

        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 150 + TERMINATION_NOTICE, "the debt rides on top of the notice");
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 86_850 - TERMINATION_NOTICE, "the rest of the lockup");
    }

    function testTerminateByPayerAtZeroRateRefundsLockup() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

        uint64 nonce = 0;

        vm.prank(alice);
        payments.authorize(address(this), CREATE_RAIL);
        RailId rail = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);

        vm.deal(alice, 1000);
        vm.prank(alice);
        payments.deposit{value: 1000}();
        payments.lock(alice, bob, nonce, NATIVE_TOKEN, 500);

        vm.roll(vm.getBlockNumber() + 10);
        vm.prank(alice);
        payments.terminateRail(address(this), alice, bob, nonce, NATIVE_TOKEN);

        assertEq(payments.getRail(rail).settledUpTo, 0, "the rail is gone");
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 0, "no rate, no notice");
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 1000);
    }

    function testFuzzPayerTerminateForfeitsAtMostDebtAndNotice(
        uint88 rate,
        uint128 deposit,
        uint128 locked,
        uint32 blocks
    ) public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

        uint64 nonce = 0;
        rate = uint88(bound(rate, 0, 1e18));
        deposit = uint128(bound(deposit, 0, 1e30));
        locked = uint128(bound(locked, 0, deposit));
        blocks = uint32(bound(blocks, 0, 10 * TERMINATION_NOTICE));

        vm.prank(alice);
        payments.authorize(address(this), CREATE_RAIL);
        payments.createRail(alice, bob, nonce, NATIVE_TOKEN);

        vm.deal(alice, deposit);
        vm.prank(alice);
        payments.deposit{value: deposit}();

        uint256 start = vm.getBlockNumber();
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, rate);
        payments.lock(alice, bob, nonce, NATIVE_TOKEN, locked);

        vm.roll(start + blocks);
        vm.prank(alice);
        payments.terminateRail(address(this), alice, bob, nonce, NATIVE_TOKEN);

        uint256 settled = blocks;
        if (rate > 0 && (deposit - locked) / rate < settled) {
            settled = (deposit - locked) / rate;
        }
        uint256 streamed = settled * rate;
        uint256 debt = (blocks - settled) * rate;
        uint256 forfeit = payments.balanceOf(bob, NATIVE_TOKEN) - streamed;

        assertLe(forfeit, locked, "never more than the lockup");
        assertLe(forfeit, debt + uint256(rate) * TERMINATION_NOTICE, "never more than the debt and the notice");
        assertEq(
            forfeit,
            locked < debt + uint256(rate) * TERMINATION_NOTICE ? locked : debt + uint256(rate) * TERMINATION_NOTICE
        );
        assertEq(
            payments.balanceOf(alice, NATIVE_TOKEN) + payments.balanceOf(bob, NATIVE_TOKEN),
            deposit,
            "nothing minted or lost"
        );
    }

    function testTerminateRailScript() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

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
        payments.lock(alice, bob, nonce, NATIVE_TOKEN, 100);

        vm.roll(start + 2);
        bytes memory script = newScript().setRail(alice, bob, nonce).terminateRail().build();

        vm.expectRevert(abi.encodeWithSelector(FilecoinPayV2.Unauthorized.selector, address(this), address(this)));
        payments.executeScript(ALL & ~CREATE_RAIL, script);

        expectSettled(rail, start + 2, 100);
        expectTerminated(rail, address(this));
        payments.executeScript(script);

        assertEq(payments.getRail(rail).settledUpTo, 0, "the operator ended the rail its own identity derives");
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 100, "two blocks at 50");
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 400, "the lockup owed nothing");
    }

    function testTerminateRailByScript() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");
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
        expectTerminated(rail, alice);
        vm.prank(alice);
        payments.executeScript(script);

        assertEq(payments.getRail(rail).settledUpTo, 0, "the payer ended it without the operator");
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 100);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 400);
    }

    /// @dev the ceiling Checkpoint claims: the whole supply draining at the widest rate for 2**38 epochs
    function testBalanceHoldsTheClaimedSupplyAndSpan() public {
        address alice = makeAddr("alice");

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
        expectSettled(rail, createdAt + span, accrued);
        payments.settleRail(address(this), alice, alice, 0, NATIVE_TOKEN);

        uint256 peak = uint256(supply) + accrued;
        assertEq(peak, (1 << 127) + (1 << 126) - (1 << 38), "three quarters of uint128");
        assertLt(peak, 1 << 128, "the credit did not wrap");
        assertCheckpoint(alice, uint128(peak), rate, uint40(createdAt));
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), supply, "the drain matches the credit");

        // the roll-forward charges the whole span at the whole rate
        payments.modifyRate(alice, alice, 0, NATIVE_TOKEN, 0);
        assertCheckpoint(alice, supply, 0, uint40(createdAt + span));
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), supply, "every attoFIL is still alice's");
    }
}
