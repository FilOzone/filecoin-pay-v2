// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.37;

import {FilecoinPayTest} from "./FilecoinPayTest.sol";
import {IERC6909} from "forge-std/interfaces/IERC6909.sol";

import {FilecoinPayV2} from "../src/FilecoinPayV2.sol";
import {ALL, WITHDRAW, WITHDRAW_TO} from "../src/lib/Permissions.sol";
import {newScript} from "../src/lib/Script.sol";

contract WithdrawTest is FilecoinPayTest {
    function setUp() public override {
        super.setUp();

        vm.deal(alice, 500);
        vm.prank(alice);
        payments.deposit{value: 500}();

        token.mint(alice, 1000);
        vm.startPrank(alice);
        token.approve(address(payments), type(uint256).max);
        payments.deposit(address(token), 1000);
        vm.stopPrank();
    }

    function testWithdraw() public {
        vm.prank(alice);
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(alice, alice, address(0), NATIVE_TOKEN_ID, 200);
        vm.startSnapshotGas("withdraw", "native");
        payments.withdraw(address(0), 200);
        vm.stopSnapshotGas();

        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 300);
        assertEq(alice.balance, 200);
        assertEq(address(payments).balance, 300);

        vm.prank(alice);
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(alice, alice, address(0), tokenId, 250);
        vm.startSnapshotGas("withdraw", "token");
        payments.withdraw(address(token), 250);
        vm.stopSnapshotGas();

        assertEq(payments.balanceOf(alice, tokenId), 750);
        assertEq(token.balanceOf(alice), 250);

        vm.prank(alice);
        vm.expectRevert(FilecoinPayV2.InsufficientBalance.selector);
        payments.withdraw(address(0), 301);
    }

    function testWithdrawTo() public {
        vm.prank(alice);
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(alice, alice, address(0), NATIVE_TOKEN_ID, 500);
        payments.withdrawTo(address(0), bob, 500);

        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 0);
        assertEq(bob.balance, 500);
        assertEq(address(payments).balance, 0);

        vm.prank(alice);
        payments.withdrawTo(address(token), bob, 1000);

        assertEq(payments.balanceOf(alice, tokenId), 0);
        assertEq(token.balanceOf(bob), 1000);
        assertEq(token.balanceOf(address(payments)), 0);

        vm.prank(bob);
        vm.expectRevert(FilecoinPayV2.InsufficientBalance.selector);
        payments.withdrawTo(address(0), alice, 1);
    }

    function testWithdrawNative() public {
        bytes memory script = newScript().withdraw(200).build();
        vm.prank(alice);
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(alice, alice, address(0), NATIVE_TOKEN_ID, 200);
        vm.startSnapshotGas("executeScript", "withdrawNative");
        payments.executeScript(script);
        vm.stopSnapshotGas();

        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 300);
        assertEq(alice.balance, 200);
        assertEq(address(payments).balance, 300);

        script = newScript().withdraw(301).build();
        vm.prank(alice);
        vm.expectRevert(FilecoinPayV2.InsufficientBalance.selector);
        payments.executeScript(script);
    }

    function testWithdrawToken() public {
        bytes memory script = newScript().setToken(address(token)).withdrawTo(600, bob).build();
        vm.prank(alice);
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(alice, alice, address(0), tokenId, 600);
        payments.executeScript(script);

        assertEq(payments.balanceOf(alice, tokenId), 400);
        assertEq(token.balanceOf(bob), 600);
        assertEq(token.balanceOf(address(payments)), 400);
    }

    function testWithdrawToSudo() public {
        bytes memory script = newScript().sudo(alice).withdrawTo(100, bob).build();

        vm.prank(alice);
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.Authorized(alice, bob, WITHDRAW);
        payments.authorize(bob, WITHDRAW);
        vm.prank(bob);
        // withdrawing elsewhere takes WITHDRAW_TO, which WITHDRAW alone does not cover
        vm.expectRevert(abi.encodeWithSelector(FilecoinPayV2.Unauthorized.selector, alice, bob));
        payments.executeScript(script);

        vm.prank(alice);
        vm.expectEmit(address(payments));
        emit FilecoinPayV2.Authorized(alice, bob, WITHDRAW_TO);
        payments.authorize(bob, WITHDRAW_TO);
        vm.prank(bob);
        payments.executeScript(script);

        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 400);
        assertEq(bob.balance, 100);
    }

    function testWithdrawOutsideScope() public {
        bytes memory script = newScript().withdraw(100).build();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(FilecoinPayV2.Unauthorized.selector, alice, alice));
        payments.executeScript(ALL & ~WITHDRAW, script);

        assertEq(payments.balanceOf(alice, NATIVE_TOKEN_ID), 500);
    }
}
