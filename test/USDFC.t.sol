// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.37;

import {IUSDFC, USDFC} from "./fixtures/USDFC.sol";
import {FilecoinPayTest} from "./FilecoinPayTest.sol";

contract USDFCTest is FilecoinPayTest {
    function testEtchedTokenIsMainnetUSDFC() public view {
        assertEq(address(usdfc), USDFC.PROXY, "the fixture sits at the mainnet address");
        assertEq(usdfc.name(), "USD for Filecoin Community");
        assertEq(usdfc.symbol(), "USDFC");
        assertEq(usdfc.decimals(), 18);
        assertEq(usdfc.totalSupply(), 0, "the fixture starts empty, not at mainnet's supply");
    }

    function testOnlyBorrowerOperationsMints() public {
        USDFC.mint(alice, 1 ether);
        assertEq(usdfc.balanceOf(alice), 1 ether);

        vm.expectRevert("DebtToken: Caller is not BorrowerOperations");
        usdfc.mint(alice, 1 ether);
    }

    /// The deployed contract caches its domain separator against mainnet's chain id, so a fixture
    /// that etched storage rather than running `initialize` would recover the wrong signer here.
    function testTransferWithAuthorization() public {
        (address from, uint256 key) = makeAddrAndKey("authorizer");
        USDFC.mint(from, 10 ether);

        bytes32 nonce = keccak256("nonce");
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(
            key,
            keccak256(
                abi.encodePacked(
                    hex"1901",
                    usdfc.domainSeparator(),
                    keccak256(
                        abi.encode(
                            usdfc.TRANSFER_WITH_AUTHORIZATION_TYPEHASH(),
                            from,
                            bob,
                            4 ether,
                            uint256(0),
                            type(uint256).max,
                            nonce
                        )
                    )
                )
            )
        );

        assertFalse(usdfc.authorizationState(from, nonce));
        vm.expectEmit(address(usdfc));
        emit IUSDFC.AuthorizationUsed(from, nonce);
        vm.prank(alice);
        usdfc.transferWithAuthorization(from, bob, 4 ether, 0, type(uint256).max, nonce, v, r, s);

        assertTrue(usdfc.authorizationState(from, nonce), "the nonce is spent");
        assertEq(usdfc.balanceOf(from), 6 ether);
        assertEq(usdfc.balanceOf(bob), 4 ether);

        vm.expectRevert("EIP3009: authorization already used");
        usdfc.transferWithAuthorization(from, bob, 4 ether, 0, type(uint256).max, nonce, v, r, s);
    }
}
