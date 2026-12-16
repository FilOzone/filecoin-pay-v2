// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.37;

import {FilecoinPayV2} from "../src/FilecoinPayV2.sol";
import {DEPOSIT, DEPOSITTO, EXTSLOAD, POP, PUSH, SETTOKEN} from "../src/lib/Script.sol";

import {FilecoinPayTest} from "./FilecoinPayTest.sol";

contract ExtsloadTest is FilecoinPayTest {
    address private constant ALICE = 0xA11cea11CEA11CEA11cEa11CeA11ceA11CEA11Ce;
    address private constant BOB = 0xb0bB0bB0Bb0Bb0bB0Bb0bb0bb0bB0BB0Bb0BB0Bb;
    /// @dev FilecoinPayV2.users, its only storage variable
    uint256 private constant USERS_SLOT = 0;

    uint256 private tokenKey;

    function setUp() public override {
        super.setUp();
        tokenKey = uint256(uint160(address(token)));
        vm.deal(ALICE, 1000);
        token.mint(ALICE, 1000);
        vm.prank(ALICE);
        token.approve(address(payments), type(uint256).max);
    }

    function _accountSlot(address owner, uint256 key) internal pure returns (bytes32) {
        return keccak256(abi.encode(key, keccak256(abi.encode(owner, USERS_SLOT))));
    }

    function _balance(bytes32 word) internal pure returns (uint128) {
        return uint128(uint256(word));
    }

    function testExtsloadOp() public {
        bytes32 slot = _accountSlot(ALICE, NATIVE_TOKEN_ID);
        vm.prank(ALICE);
        bytes32[] memory words = payments.executeScript{value: 100}(abi.encodePacked(uint8(EXTSLOAD), slot));
        assertEq(words.length, 1);
        assertEq(words[0], payments.extsload(slot));
        assertEq(_balance(words[0]), 100);
    }

    /// @dev the value every op reads is the one in place when it runs, not when the script started
    function testExtsloadReadsInOrder() public {
        bytes32 slot = _accountSlot(ALICE, tokenKey);
        vm.prank(ALICE);
        bytes32[] memory words = payments.executeScript(
            abi.encodePacked(
                uint8(SETTOKEN),
                address(token),
                uint8(EXTSLOAD),
                slot,
                uint8(DEPOSIT),
                uint128(40),
                uint8(EXTSLOAD),
                slot,
                uint8(EXTSLOAD),
                slot
            )
        );
        assertEq(words.length, 3);
        assertEq(_balance(words[0]), 0);
        assertEq(_balance(words[1]), 40);
        assertEq(words[2], words[1]);
    }

    /// @dev an unset slot reads as a word of zeroes rather than reverting
    function testExtsloadEmptySlot() public {
        bytes32 slot = _accountSlot(BOB, NATIVE_TOKEN_ID);
        vm.prank(ALICE);
        bytes32[] memory words = payments.executeScript(abi.encodePacked(uint8(EXTSLOAD), slot));
        assertEq(words.length, 1);
        assertEq(words[0], bytes32(0));
    }

    function testScriptWithoutExtsloadReturnsNothing() public {
        vm.prank(ALICE);
        bytes32[] memory words = payments.executeScript{value: 100}(abi.encodePacked(uint8(SETTOKEN), address(token)));
        assertEq(words.length, 0);
    }

    /// @dev PUSH dispatches a frame of its own, so reads from inside one still reach the caller's
    /// results, in the order the script ran them
    function testExtsloadAcrossFrames() public {
        bytes32 alice = _accountSlot(ALICE, NATIVE_TOKEN_ID);
        bytes32 bob = _accountSlot(BOB, tokenKey);
        vm.prank(ALICE);
        bytes32[] memory words = payments.executeScript{value: 100}(
            abi.encodePacked(
                uint8(EXTSLOAD),
                alice,
                uint8(PUSH),
                uint8(SETTOKEN),
                address(token),
                uint8(DEPOSITTO),
                uint128(70),
                BOB,
                uint8(EXTSLOAD),
                bob,
                uint8(POP),
                uint8(EXTSLOAD),
                alice
            )
        );
        assertEq(words.length, 3);
        assertEq(_balance(words[0]), 100);
        assertEq(_balance(words[1]), 70);
        assertEq(words[2], words[0]);
    }

    function testExtsloadTruncated() public {
        vm.expectRevert(FilecoinPayV2.Truncated.selector);
        payments.executeScript(abi.encodePacked(uint8(EXTSLOAD), bytes1(0)));
        vm.expectRevert(FilecoinPayV2.Truncated.selector);
        payments.executeScript(abi.encodePacked(uint8(EXTSLOAD), bytes31(0)));
    }
}
