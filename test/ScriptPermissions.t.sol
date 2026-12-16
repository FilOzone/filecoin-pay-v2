// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.37;

import {
    ALL,
    AUTHORIZE,
    CREATE_RAIL,
    DEPOSIT,
    DEPOSIT_TO,
    MODIFY_RAILS,
    NONE,
    Permissions,
    TERMINATE_RAIL,
    TRANSFER,
    WITHDRAW,
    WITHDRAW_TO
} from "../src/lib/Permissions.sol";
import {OperatorLibrary} from "../src/lib/Operator.sol";
import {RailId, RailIdLibrary} from "../src/lib/RailId.sol";
import {AUTHORIZE as AUTHORIZE_OP, ScriptBuilder, newScript} from "../src/lib/Script.sol";
import {UserLibrary} from "../src/lib/User.sol";
import {FilecoinPayV2} from "../src/FilecoinPayV2.sol";

import {FilecoinPayTest} from "./FilecoinPayTest.sol";
import {MockERC20} from "./mocks/MockERC20.sol";

/// @dev the dispatcher reads what an op requires out of one packed table, so every entry needs a case
contract ScriptPermissionsTest is FilecoinPayTest {
    using OperatorLibrary for FilecoinPayV2;
    using RailIdLibrary for address;
    using UserLibrary for FilecoinPayV2;

    address private constant ALICE = 0xA11cea11CEA11CEA11cEa11CeA11ceA11CEA11Ce;
    address private constant BOB = 0xb0bB0bB0Bb0Bb0bB0Bb0bb0bb0bB0BB0Bb0BB0Bb;
    address private constant CAROL = 0xCA401ca401Ca401CA401CA401cA401CA401ca401;

    function setUp() public override {
        super.setUp();

        token.mint(ALICE, 1000);
        token.mint(BOB, 1000);
        vm.startPrank(ALICE);
        token.approve(address(payments), type(uint256).max);
        payments.deposit(address(token), 500);
        vm.stopPrank();
        vm.startPrank(BOB);
        token.approve(address(payments), type(uint256).max);
        payments.deposit(address(token), 500);
        payments.approve(ALICE, tokenId, 100);
        vm.stopPrank();
    }

    function _script() internal view returns (ScriptBuilder) {
        return newScript().setToken(address(token));
    }

    /// @dev ALICE operates a rail BOB pays, at a rate and with a lockup the disburse ops draw on
    function _railScript() internal returns (ScriptBuilder) {
        vm.prank(BOB);
        payments.authorize(ALICE, CREATE_RAIL);
        vm.startPrank(ALICE);
        payments.createRail(BOB, CAROL, 0, address(token));
        payments.modifyRate(BOB, CAROL, 0, address(token), 10);
        payments.lock(BOB, CAROL, 0, address(token), 200);
        vm.stopPrank();
        return _script().setRail(BOB, CAROL, 0);
    }

    function _requiresModifyRails(bytes memory script) internal {
        _rejects(~MODIFY_RAILS, script);
        _allows(MODIFY_RAILS, script);
    }

    function _assertDrainRate(uint88 drainRate) internal view {
        assertEq(payments.latest(BOB, tokenId).drainRate, drainRate);
    }

    function _rejects(Permissions scope, bytes memory script) internal {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(FilecoinPayV2.Unauthorized.selector, ALICE, ALICE));
        payments.executeScript(scope, script);
    }

    function _allows(Permissions scope, bytes memory script) internal {
        vm.prank(ALICE);
        payments.executeScript(scope, script);
    }

    function testAuthorize() public {
        bytes memory script = newScript().authorize(CAROL, ALL).build();
        _rejects(~AUTHORIZE, script);
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.Authorized(ALICE, CAROL, AUTHORIZE);
        _allows(AUTHORIZE, script);
        // the scope carried nothing but AUTHORIZE, so that is all CAROL may pass on
        assertFalse(payments.isOperator(ALICE, CAROL));
        assertEq(Permissions.unwrap(payments.permissions(ALICE, CAROL)), Permissions.unwrap(AUTHORIZE));
    }

    /// @dev the payer's grant lives in storage, so no scope stands in for it
    function testCreateRail() public {
        bytes memory script = _script().createRail(BOB, CAROL, 0).build();
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(FilecoinPayV2.Unauthorized.selector, BOB, ALICE));
        payments.executeScript(script);

        vm.prank(BOB);
        payments.authorize(ALICE, CREATE_RAIL);
        _rejects(~MODIFY_RAILS, script);
        _allows(MODIFY_RAILS, script);
        vm.prank(ALICE);
        vm.expectRevert(FilecoinPayV2.Exists.selector);
        payments.executeScript(script);
    }

    function testTerminateRail() public {
        vm.prank(BOB);
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.Authorized(BOB, ALICE, CREATE_RAIL);
        payments.authorize(ALICE, CREATE_RAIL);
        vm.prank(ALICE);
        payments.createRail(BOB, CAROL, 0, address(token));
        RailId rail = RailIdLibrary.getRailId(ALICE.deriveRail(BOB, CAROL, tokenId, 0));

        bytes memory script = _script().setRail(BOB, CAROL, 0).terminateRail().build();
        _rejects(~MODIFY_RAILS, script);
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.RailTerminated(rail, ALICE);
        _allows(MODIFY_RAILS, script);
    }

    function testTerminateRailBy() public {
        vm.prank(ALICE);
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.Authorized(ALICE, BOB, CREATE_RAIL);
        payments.authorize(BOB, CREATE_RAIL);
        vm.prank(BOB);
        payments.createRail(ALICE, CAROL, 0, address(token));
        RailId rail = RailIdLibrary.getRailId(BOB.deriveRail(ALICE, CAROL, tokenId, 0));

        bytes memory script = _script().setRail(ALICE, CAROL, 0).terminateRailBy(BOB).build();
        // the bit BOB holds to open the rail is not the bit that ends it
        _rejects(~TERMINATE_RAIL, script);
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.RailTerminated(rail, ALICE);
        _allows(TERMINATE_RAIL, script);
    }

    function testDeposit() public {
        bytes memory script = _script().deposit(100).build();
        _rejects(~DEPOSIT, script);
        _allows(DEPOSIT, script);
        assertEq(payments.balanceOf(ALICE, tokenId), 600);
    }

    function testDepositTo() public {
        bytes memory script = _script().depositTo(100, BOB).build();
        // paying someone else takes both halves of DEPOSIT_TO
        _rejects(DEPOSIT, script);
        _rejects(TRANSFER, script);
        _allows(DEPOSIT_TO, script);
        assertEq(payments.balanceOf(BOB, tokenId), 600);
    }

    function testWithdraw() public {
        bytes memory script = _script().withdraw(100).build();
        _rejects(~WITHDRAW, script);
        _allows(WITHDRAW, script);
        assertEq(token.balanceOf(ALICE), 600);
    }

    function testWithdrawTo() public {
        bytes memory script = _script().withdrawTo(100, BOB).build();
        _rejects(WITHDRAW, script);
        _rejects(TRANSFER, script);
        _allows(WITHDRAW_TO, script);
        assertEq(token.balanceOf(BOB), 600);
    }

    function testTransfer() public {
        bytes memory script = _script().transfer(BOB, 100).build();
        _rejects(~TRANSFER, script);
        _allows(TRANSFER, script);
        assertEq(payments.balanceOf(BOB, tokenId), 600);
    }

    function testTransferFrom() public {
        bytes memory script = _script().transferFrom(CAROL, 100, BOB).build();
        _rejects(~TRANSFER, script);
        _allows(TRANSFER, script);
        assertEq(payments.balanceOf(CAROL, tokenId), 100);
        assertEq(payments.allowance(BOB, ALICE, tokenId), 0);
    }

    function testTransferAll() public {
        bytes memory script = _script().transferAll(BOB).build();
        _rejects(~TRANSFER, script);
        _allows(TRANSFER, script);
        assertEq(payments.balanceOf(ALICE, tokenId), 0);
        assertEq(payments.balanceOf(BOB, tokenId), 1000);
    }

    /// @dev the byte above the ops lands in the terminate branch, which no table entry gates
    function testUnknownOp() public {
        bytes memory script = abi.encodePacked(_railScript().build(), uint8(28));
        vm.prank(ALICE);
        vm.expectRevert(FilecoinPayV2.UnknownOp.selector);
        payments.executeScript(script);
    }

    function testTruncated() public {
        vm.expectRevert(FilecoinPayV2.Truncated.selector);
        payments.executeScript(abi.encodePacked(uint8(AUTHORIZE_OP)));
    }

    function testSetRate() public {
        _requiresModifyRails(_railScript().setRate(20).build());
        _assertDrainRate(20);
    }

    function testIncreaseRate() public {
        _requiresModifyRails(_railScript().increaseRate(5).build());
        _assertDrainRate(15);
    }

    function testDecreaseRate() public {
        _requiresModifyRails(_railScript().decreaseRate(5).build());
        _assertDrainRate(5);
    }

    function testLock() public {
        _requiresModifyRails(_railScript().lock(100).build());
        assertEq(payments.balanceOf(BOB, tokenId), 200);
    }

    function testUnlock() public {
        _requiresModifyRails(_railScript().unlock(100).build());
        assertEq(payments.balanceOf(BOB, tokenId), 400);
    }

    function testSetAvailable() public {
        _requiresModifyRails(_railScript().setAvailable(50).build());
        assertEq(payments.balanceOf(BOB, tokenId), 450);
    }

    function testDisburse() public {
        _requiresModifyRails(_railScript().disburse(100).build());
        assertEq(payments.balanceOf(CAROL, tokenId), 96);
    }

    function testDisburseAll() public {
        _requiresModifyRails(_railScript().disburseAll().build());
        assertEq(payments.balanceOf(CAROL, tokenId), 192);
    }

    function testPay() public {
        _requiresModifyRails(_railScript().pay(100).build());
        assertEq(payments.balanceOf(BOB, tokenId), 200);
        assertEq(payments.balanceOf(CAROL, tokenId), 96);
    }

    /// @dev settling is permissionless: the op has no table entry to lose
    function testSettleRail() public {
        bytes memory script = _railScript().settleRail(BOB, CAROL, 0, ALICE).build();
        vm.roll(vm.getBlockNumber() + 1);
        _allows(NONE, script);
        assertEq(payments.balanceOf(CAROL, tokenId), 10);
    }
}
