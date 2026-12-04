// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.37;

import {stdError} from "forge-std/StdError.sol";
import {Test} from "forge-std/Test.sol";
import {IERC6909} from "forge-std/interfaces/IERC6909.sol";

import {FilecoinPayV2, TERMINATE_CALLBACK_GAS, TERMINATE_CALLBACK_GAS_REQUIRED} from "../src/FilecoinPayV2.sol";
import {CREATE_RAIL} from "../src/lib/Permissions.sol";
import {newScript} from "../src/lib/Script.sol";
import {FLAG_CALLBACK, RailId, RailIdLibrary} from "../src/lib/RailId.sol";
import {Checkpoint, UserLibrary} from "../src/lib/User.sol";

contract SettleOnlyOperator {
    function settleRail(RailId, uint256, uint256, uint256, uint256) external pure returns (bytes memory) {}

    function createRail(FilecoinPayV2 payments, address from, address recipient, uint64 nonce)
        external
        returns (RailId)
    {
        return payments.createRail(from, recipient, nonce, 0);
    }
}

contract RevertingOperator is SettleOnlyOperator {
    function payerTerminatedRail(RailId) external pure {
        revert();
    }
}

contract GasBurningOperator is SettleOnlyOperator {
    function payerTerminatedRail(RailId) external pure {
        assembly {
            for {} 1 {} {}
        }
    }
}

contract CallbacksTest is Test {
    using RailIdLibrary for FilecoinPayV2;
    using UserLibrary for FilecoinPayV2;

    uint256 private constant NATIVE_TOKEN = 0;

    event SettleRailParams(
        RailId railId, uint256 prevSettledEpoch, uint256 settledUpTo, uint256 prevBalance, uint256 addsBalance
    );

    event PayerTerminatedRail(RailId railId);

    /// @dev gasleft() on entry to payerTerminatedRail, so nonzero once it has run
    uint256 internal terminationGas;

    function payerTerminatedRail(RailId railId) external {
        terminationGas = gasleft();
        emit PayerTerminatedRail(railId);
    }

    bytes internal mockScript;
    /// @dev a script that settles the rail again re-enters this callback: hand such a one over once
    bool internal oneShot;
    bool internal vetoSettle;

    function settleRail(
        RailId railId,
        uint256 prevSettledEpoch,
        uint256 settledUpTo,
        uint256 prevBalance,
        uint256 addsBalance
    ) external returns (bytes memory script) {
        require(!vetoSettle, "vetoed");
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

    function expectNoSettleRail() internal {
        vm.expectEmit(false, false, false, false, address(this), 0);
        emit SettleRailParams(RailId.wrap(0), 0, 0, 0, 0);
    }

    function expectPayerTerminatedRail(RailId railId) internal {
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.RailTerminated(railId, payer);
        vm.expectEmit(address(this));
        emit PayerTerminatedRail(railId);
    }

    function expectNativeTransfer(address from, address to, uint256 amount) internal {
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(address(this), from, to, NATIVE_TOKEN, amount);
    }

    FilecoinPayV2 internal payments;

    address internal payer = makeAddr("payer");
    address internal payee = makeAddr("payee");

    function setUp() public {
        payments = new FilecoinPayV2();
    }

    /// @dev a funded, accruing rail from payer to payee, with this test as the operator
    function openRail(uint64 nonce) internal returns (RailId railId) {
        vm.prank(payer);
        payments.authorize(address(this), CREATE_RAIL);
        railId = payments.createRail(payer, payee, nonce, NATIVE_TOKEN);
        vm.deal(payer, 1000);
        vm.prank(payer);
        payments.deposit{value: 1000}();
        payments.modifyRate(payer, payee, nonce, NATIVE_TOKEN, 10);
        payments.lock(payer, payee, nonce, NATIVE_TOKEN, 100);
        vm.roll(vm.getBlockNumber() + 5);
    }

    function openRail(SettleOnlyOperator operator) internal returns (RailId railId) {
        vm.prank(payer);
        payments.authorize(address(operator), CREATE_RAIL);
        railId = operator.createRail(payments, payer, payee, FLAG_CALLBACK);
        vm.roll(vm.getBlockNumber() + 5);
    }

    function testRateOps() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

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
        payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN);
        assertEq(payments.getRail(railId).incomingRate, 10);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 1000);

        vm.roll(createdAt + 3);
        mockScript = newScript().decreaseRate(4).build();
        expectSettleRail(railId, createdAt + 1, createdAt + 3, 0, 20);
        expectRateSet(railId, 6);
        payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN);
        assertEq(payments.getRail(railId).incomingRate, 6);
        assertEq(payments.getRail(railId).available, 20);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 980);

        vm.roll(createdAt + 4);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 974);

        mockScript = newScript().decreaseRate(7).build();
        vm.expectRevert(stdError.arithmeticError);
        payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN);
    }

    function testSetOps() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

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
        payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN);
        assertEq(payments.getRail(railId).incomingRate, 10);
        assertEq(payments.getRail(railId).available, 100);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 900);

        // settling adds 2 blocks at 10 to the lockup, which the target replaces rather than adds to
        vm.roll(createdAt + 3);
        mockScript = newScript().setRate(4).setAvailable(50).build();
        expectSettleRail(railId, createdAt + 1, createdAt + 3, 100, 20);
        expectRateSet(railId, 4);
        payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN);
        assertEq(payments.getRail(railId).incomingRate, 4, "the rate is set, not adjusted");
        assertEq(payments.getRail(railId).available, 50, "the lockup is set, not adjusted");
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 950, "unlocking 70 refunds what the target gave up");

        // the script runs after the settle it belongs to, so the target counts what that settle locked
        vm.roll(createdAt + 4);
        mockScript = newScript().setAvailable(0).build();
        expectSettleRail(railId, createdAt + 3, createdAt + 4, 50, 4);
        payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN);
        assertEq(payments.getRail(railId).available, 0);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 1000);
    }

    function testCallback() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

        uint64 nonce = FLAG_CALLBACK;

        vm.prank(alice);
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.Authorized(alice, address(this), CREATE_RAIL);
        payments.authorize(address(this), CREATE_RAIL);

        uint256 createdAt = vm.getBlockNumber();
        RailId railId = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);

        vm.roll(createdAt + 1);
        expectSettleRail(railId, createdAt, createdAt + 1, 0, 0);
        payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN);

        expectRateSet(railId, 5);
        payments.modifyRate(alice, bob, nonce, NATIVE_TOKEN, 5);

        vm.roll(createdAt + 2);
        expectNoSettleRail();
        payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN);

        vm.deal(alice, 500);
        vm.prank(alice);
        payments.deposit{value: 500}();
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 495);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 0);

        expectSettleRail(railId, createdAt + 1, createdAt + 2, 0, 5);
        payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 495);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 0);

        vm.roll(createdAt + 4);
        expectSettleRail(railId, createdAt + 2, createdAt + 4, 5, 10);
        payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 485);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 0);

        vm.roll(createdAt + 5);
        mockScript = newScript().unlock(5).disburseAll().build();
        expectSettleRail(railId, createdAt + 4, createdAt + 5, 15, 5);
        expectNativeTransfer(alice, bob, 15);
        payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 485);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 15);

        vm.roll(createdAt + 6);
        mockScript = newScript().disburse(2).build();
        expectSettleRail(railId, createdAt + 5, createdAt + 6, 0, 5);
        expectNativeTransfer(alice, bob, 2);
        payments.settleRail(address(this), alice, bob, nonce, NATIVE_TOKEN);
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 17);
        assertEq(payments.getRail(railId).available, 3);
    }

    /// @dev the callback funds the payer and settles the rail again, so the returned epoch falls behind
    function testTerminateAfterCallbackSettlesAgain() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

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
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 0);

        oneShot = true;
        mockScript = newScript().transfer(alice, 100).setRate(10).build();
        payments.terminateRail(address(this), alice, bob, nonce, NATIVE_TOKEN);

        Checkpoint memory scratch = payments.latest(alice, NATIVE_TOKEN);
        assertEq(scratch.modifiedEpoch, createdAt + 20, "the epoch the callback settled to");
        assertEq(scratch.drainRate, 0, "the terminated rate is gone");
        assertEq(payments.getRail(railId).settledUpTo, 0, "the rail is gone");

        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 0, "the callback left no debt");
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 200, "so the whole lockup came back");
        assertEq(address(payments).balance, 200, "no attoFIL was minted");
    }

    /// @dev the callback's rate change on another rail charges the payer past this rail's settle point
    function testTerminateAfterCallbackRollsThePayerForward() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

        uint64 nonce = FLAG_CALLBACK;
        uint64 other = 1;

        vm.prank(alice);
        payments.authorize(address(this), CREATE_RAIL);

        uint256 createdAt = vm.getBlockNumber();
        RailId railId = payments.createRail(alice, bob, nonce, NATIVE_TOKEN);
        payments.createRail(alice, bob, other, NATIVE_TOKEN);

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
        payments.terminateRail(address(this), alice, bob, nonce, NATIVE_TOKEN);

        Checkpoint memory scratch = payments.latest(alice, NATIVE_TOKEN);
        assertEq(scratch.modifiedEpoch, createdAt + 20, "the epoch the other rail's rate stamped");
        assertEq(scratch.drainRate, 5, "only the other rail still drains");
        assertEq(payments.getRail(railId).settledUpTo, 0, "the rail is gone");

        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 0, "the rails drained what the script gave");
        assertEq(payments.balanceOf(bob, NATIVE_TOKEN), 160, "the other rail's 100 and this lockup's 60");
    }

    function testPayerTerminateNotifiesOperator() public {
        RailId railId = openRail(FLAG_CALLBACK);
        expectPayerTerminatedRail(railId);
        vm.prank(payer);
        payments.terminateRail(address(this), payer, payee, FLAG_CALLBACK, NATIVE_TOKEN);
        assertEq(payments.getRail(railId).settledUpTo, 0, "the rail is gone");
    }

    function testTerminateRailByNotifiesOperator() public {
        RailId railId = openRail(FLAG_CALLBACK);
        bytes memory script = newScript().setRail(payer, payee, FLAG_CALLBACK).terminateRailBy(address(this)).build();
        expectPayerTerminatedRail(railId);
        vm.prank(payer);
        payments.executeScript(script);
        assertEq(payments.getRail(railId).settledUpTo, 0, "the rail is gone");
    }

    function testSudoDelegateTerminateNotifiesOperator() public {
        RailId railId = openRail(FLAG_CALLBACK);
        address carol = makeAddr("carol");
        vm.prank(payer);
        payments.authorize(carol, CREATE_RAIL);
        bytes memory script =
            newScript().sudo(payer).setRail(payer, payee, FLAG_CALLBACK).terminateRailBy(address(this)).build();
        expectPayerTerminatedRail(railId);
        vm.prank(carol);
        payments.executeScript(script);
        assertEq(payments.getRail(railId).settledUpTo, 0, "the rail is gone");
    }

    function testOperatorTerminateDoesNotNotify() public {
        RailId railId = openRail(FLAG_CALLBACK);
        payments.terminateRail(address(this), payer, payee, FLAG_CALLBACK, NATIVE_TOKEN);
        assertEq(payments.getRail(railId).settledUpTo, 0, "the rail is gone");
        assertEq(terminationGas, 0, "not notified");
    }

    function testOperatorScriptTerminateDoesNotNotify() public {
        RailId railId = openRail(FLAG_CALLBACK);
        payments.executeScript(newScript().setRail(payer, payee, FLAG_CALLBACK).terminateRail().build());
        assertEq(payments.getRail(railId).settledUpTo, 0, "the rail is gone");
        assertEq(terminationGas, 0, "not notified");
    }

    function testPayerTerminateWithoutCallbackFlagDoesNotNotify() public {
        RailId railId = openRail(0);
        vm.prank(payer);
        payments.terminateRail(address(this), payer, payee, 0, NATIVE_TOKEN);
        assertEq(payments.getRail(railId).settledUpTo, 0, "the rail is gone");
        assertEq(terminationGas, 0, "not notified");
    }

    function testPayerTerminateSettlesWithoutOperator() public {
        RailId railId = openRail(FLAG_CALLBACK);
        vetoSettle = true;
        expectPayerTerminatedRail(railId);
        vm.prank(payer);
        payments.terminateRail(address(this), payer, payee, FLAG_CALLBACK, NATIVE_TOKEN);
        assertEq(payments.getRail(railId).settledUpTo, 0, "the rail is gone");
        assertEq(payments.balanceOf(payee, NATIVE_TOKEN), 150, "the 5 blocks accrued and the lockup");
        assertEq(payments.balanceOf(payer, NATIVE_TOKEN), 850);
    }

    function testPayerTerminateIgnoresOperatorScript() public {
        RailId railId = openRail(FLAG_CALLBACK);
        mockScript = newScript().unlock(30).build();
        vm.prank(payer);
        payments.terminateRail(address(this), payer, payee, FLAG_CALLBACK, NATIVE_TOKEN);
        assertEq(payments.getRail(railId).settledUpTo, 0, "the rail is gone");
        assertEq(payments.balanceOf(payee, NATIVE_TOKEN), 150);
        assertEq(payments.balanceOf(payer, NATIVE_TOKEN), 850, "no refund from the script");
    }

    function testPayerSettlesThroughOperatorBeforeTerminating() public {
        RailId railId = openRail(FLAG_CALLBACK);
        uint256 settledUpTo = vm.getBlockNumber();
        // the operator refunds 30 of the 50 accrued and pays out the rest
        mockScript = newScript().unlock(30).disburse(20).build();
        bytes memory script = newScript()
            .settleRail(payer, payee, FLAG_CALLBACK, address(this))
            .setRail(payer, payee, FLAG_CALLBACK)
            .terminateRailBy(address(this))
            .build();
        expectSettleRail(railId, settledUpTo - 5, settledUpTo, 100, 50);
        expectPayerTerminatedRail(railId);
        vm.prank(payer);
        payments.executeScript(script);
        assertEq(payments.getRail(railId).settledUpTo, 0, "the rail is gone");
        assertEq(payments.balanceOf(payee, NATIVE_TOKEN), 120, "the 20 paid out and the lockup");
        assertEq(payments.balanceOf(payer, NATIVE_TOKEN), 880, "the 30 refunded");
    }

    function testOperatorTerminateStillSettlesThroughOperator() public {
        openRail(FLAG_CALLBACK);
        vetoSettle = true;
        vm.expectRevert("vetoed");
        payments.terminateRail(address(this), payer, payee, FLAG_CALLBACK, NATIVE_TOKEN);
    }

    function assertPayerTerminates(SettleOnlyOperator operator) internal {
        RailId railId = openRail(operator);
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.RailTerminated(railId, payer);
        vm.prank(payer);
        payments.terminateRail(address(operator), payer, payee, FLAG_CALLBACK, NATIVE_TOKEN);
        assertEq(payments.getRail(railId).settledUpTo, 0, "the rail is gone");
    }

    function testOperatorWithoutCallbackCannotBlockPayer() public {
        assertPayerTerminates(new SettleOnlyOperator());
    }

    function testRevertingOperatorCannotBlockPayer() public {
        assertPayerTerminates(new RevertingOperator());
    }

    function testGasBurningOperatorCannotBlockPayer() public {
        assertPayerTerminates(new GasBurningOperator());
    }

    function testOnlyFilecoinPayNotifies() public {
        RailId railId = openRail(FLAG_CALLBACK);
        vm.expectRevert(FilecoinPayV2.NotSelf.selector);
        vm.prank(payer);
        payments.notifyTermination(address(this), railId);
    }

    function testTooLittleGasForCallbackRevertsTerminate() public {
        GasBurningOperator operator = new GasBurningOperator();
        RailId railId = openRail(operator);
        vm.expectRevert(FilecoinPayV2.InsufficientCallbackGas.selector);
        vm.prank(payer);
        payments.terminateRail{gas: TERMINATE_CALLBACK_GAS_REQUIRED}(
            address(operator), payer, payee, FLAG_CALLBACK, NATIVE_TOKEN
        );
        assertGt(payments.getRail(railId).settledUpTo, 0, "the rail survives");
    }

    /// @dev around the threshold, a terminate either reverts or hands the operator the whole stipend
    function testFuzzTerminateNeverStarvesCallback(uint256 gas) public {
        RailId railId = openRail(FLAG_CALLBACK);
        uint256 snapshot = vm.snapshotState();
        vm.prank(payer);
        payments.terminateRail(address(this), payer, payee, FLAG_CALLBACK, NATIVE_TOKEN);
        uint256 fullStipend = terminationGas;
        assertGt(fullStipend, TERMINATE_CALLBACK_GAS - 1000, "the reference run got the stipend");
        vm.revertToState(snapshot);

        gas = bound(gas, TERMINATE_CALLBACK_GAS, TERMINATE_CALLBACK_GAS + 10_000_000);
        terminationGas = 0;
        vm.prank(payer);
        (bool success,) = address(payments).call{gas: gas}(
            abi.encodeCall(FilecoinPayV2.terminateRail, (address(this), payer, payee, FLAG_CALLBACK, NATIVE_TOKEN))
        );
        if (success) {
            assertEq(terminationGas, fullStipend, "a terminate that succeeds paid the full stipend");
            assertEq(payments.getRail(railId).settledUpTo, 0, "the rail is gone");
        } else {
            assertEq(terminationGas, 0, "a terminate that reverts notified nobody");
            assertGt(payments.getRail(railId).settledUpTo, 0, "the rail survives");
        }
    }
}
