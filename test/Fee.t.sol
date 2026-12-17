// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.37;

import {IERC20} from "forge-std/interfaces/IERC20.sol";

import {FilecoinPayTest} from "./FilecoinPayTest.sol";
import {USDFC} from "./fixtures/USDFC.sol";
import {MockERC20} from "./mocks/MockERC20.sol";

import {FilecoinPayV2} from "../src/FilecoinPayV2.sol";
import {OperatorLibrary} from "../src/lib/Operator.sol";
import {CREATE_RAIL} from "../src/lib/Permissions.sol";

contract FeeTest is FilecoinPayTest {
    using OperatorLibrary for FilecoinPayV2;

    /// @dev neither rate divides it, and halving it truncates, so a fee read as 2% cannot come from
    /// dividing an already-halved amount by 50
    uint88 private constant RAGGED = 9_999;
    /// @dev under the 2% threshold but over the 4% one, so the discount shows up as nothing at all
    uint88 private constant SUB_FEE = 49;

    function setUp() public override {
        super.setUp();

        vm.prank(alice);
        payments.authorize(address(this), CREATE_RAIL);
    }

    function fund(uint256 token, uint256 amount) private {
        if (token == NATIVE_TOKEN_ID) {
            vm.deal(alice, amount);
            vm.prank(alice);
            payments.deposit{value: amount}();
            return;
        }
        address erc20 = address(uint160(token));
        if (erc20 == address(wfil)) {
            vm.deal(alice, amount);
            vm.prank(alice);
            wfil.deposit{value: amount}();
        } else if (erc20 == address(usdfc)) {
            USDFC.mint(alice, amount);
        } else {
            MockERC20(erc20).mint(alice, amount);
        }
        vm.startPrank(alice);
        IERC20(erc20).approve(address(payments), amount);
        payments.deposit(erc20, amount);
        vm.stopPrank();
    }

    /// @dev streams exactly `amount` of `token` from alice to bob over one epoch, then parks the
    /// rail at rate 0 so a later case starts from a resting account
    /// @return fee the auction's share of this stream alone
    function streamOnce(uint256 token, uint64 nonce, uint88 amount) private returns (uint256 fee) {
        fund(token, amount);
        uint256 collected = payments.balanceOf(address(auction), token);
        uint256 received = payments.balanceOf(bob, token);

        payments.createRail(alice, bob, nonce, address(uint160(token)));
        payments.modifyRate(alice, bob, nonce, address(uint160(token)), amount);
        vm.roll(vm.getBlockNumber() + 1);
        payments.settleRail(address(this), alice, bob, nonce, token);
        payments.modifyRate(alice, bob, nonce, address(uint160(token)), 0);

        fee = payments.balanceOf(address(auction), token) - collected;
        assertEq(payments.balanceOf(bob, token) - received, amount - fee, "the recipient gets the rest");
        assertEq(payments.balanceOf(alice, token), 0, "the payer is drained");
    }

    function testNativeFee() public {
        assertEq(streamOnce(NATIVE_TOKEN_ID, 0, RAGGED), 199, "native FIL pays 2% of 9999, floored");
        assertEq(streamOnce(NATIVE_TOKEN_ID, 1, SUB_FEE), 0, "2% of 49 floors away");
    }

    function testWFILFee() public {
        uint256 token = uint256(uint160(address(wfil)));
        assertEq(streamOnce(token, 0, RAGGED), 199, "WFIL pays 2% of 9999, floored");
        assertEq(streamOnce(token, 1, SUB_FEE), 0, "2% of 49 floors away");
    }

    function testUSDFCFee() public {
        uint256 token = uint256(uint160(address(usdfc)));
        assertEq(streamOnce(token, 0, RAGGED), 199, "USDFC pays 2% of 9999, floored");
        assertEq(streamOnce(token, 1, SUB_FEE), 0, "2% of 49 floors away");
    }

    function testOtherTokenFee() public {
        assertEq(streamOnce(tokenId, 0, RAGGED), 399, "an undiscounted token pays 4% of 9999, floored");
        assertEq(streamOnce(tokenId, 1, SUB_FEE), 1, "4% of 49 still owes a unit");
    }
}
