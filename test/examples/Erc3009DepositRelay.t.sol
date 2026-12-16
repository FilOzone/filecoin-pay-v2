// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.37;

import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";

import {FilecoinPayTest} from "../FilecoinPayTest.sol";
import {USDFC} from "../fixtures/USDFC.sol";

import {Erc3009DepositRelay} from "../../src/examples/Erc3009DepositRelay.sol";
import {IErc3009} from "../../src/interfaces/IErc3009.sol";
import {IFilecoinPayV2} from "../../src/interfaces/IFilecoinPayV2.sol";

contract Erc3009DepositRelayTest is FilecoinPayTest {
    Erc3009DepositRelay internal relay;
    IErc3009 internal asset;

    address internal payer;
    uint256 internal payerKey;
    uint256 internal usdfcId;

    /// The relayer: holds the FIL, signs nothing, and must not be able to divert the deposit.
    address internal relayer;

    function setUp() public override {
        super.setUp();
        relay = new Erc3009DepositRelay(IFilecoinPayV2(address(payments)));
        asset = IErc3009(address(usdfc));
        usdfcId = uint256(uint160(address(usdfc)));
        (payer, payerKey) = makeAddrAndKey("payer");
        relayer = makeAddr("relayer");
        relay.prime(asset);
    }

    function authorize(uint256 value, bytes32 nonce) internal view returns (uint8 v, bytes32 r, bytes32 s) {
        return vm.sign(
            payerKey,
            keccak256(
                abi.encodePacked(
                    hex"1901",
                    usdfc.domainSeparator(),
                    keccak256(
                        abi.encode(
                            usdfc.RECEIVE_WITH_AUTHORIZATION_TYPEHASH(),
                            payer,
                            address(relay),
                            value,
                            uint256(0),
                            type(uint256).max,
                            nonce
                        )
                    )
                )
            )
        );
    }

    function testRelayerFundsThePayersBalance() public {
        USDFC.mint(payer, 10 ether);
        bytes32 nonce = keccak256("one");
        (uint8 v, bytes32 r, bytes32 s) = authorize(4 ether, nonce);

        vm.prank(relayer);
        relay.depositWithAuthorization(asset, payer, 4 ether, 0, type(uint256).max, nonce, v, r, s);

        assertEq(payments.balanceOf(payer, usdfcId), 4 ether, "the payer is credited, not the relayer");
        assertEq(payments.balanceOf(relayer, usdfcId), 0, "the relayer gains nothing");
        assertEq(usdfc.balanceOf(address(relay)), 0, "nothing is stranded in the relay");
        assertEq(usdfc.balanceOf(payer), 6 ether);
        assertTrue(usdfc.authorizationState(payer, nonce), "the nonce is spent");
    }

    function testAuthorizationCannotBeReplayed() public {
        USDFC.mint(payer, 10 ether);
        bytes32 nonce = keccak256("two");
        (uint8 v, bytes32 r, bytes32 s) = authorize(4 ether, nonce);

        vm.prank(relayer);
        relay.depositWithAuthorization(asset, payer, 4 ether, 0, type(uint256).max, nonce, v, r, s);

        // the relay bubbles the token's own reason rather than masking it
        vm.expectRevert("EIP3009: authorization already used");
        vm.prank(relayer);
        relay.depositWithAuthorization(asset, payer, 4 ether, 0, type(uint256).max, nonce, v, r, s);
    }

    /// The signature names the relay as recipient, so nobody else can spend the authorization.
    function testOnlyTheRelayCanSubmitTheAuthorization() public {
        USDFC.mint(payer, 10 ether);
        bytes32 nonce = keccak256("three");
        (uint8 v, bytes32 r, bytes32 s) = authorize(4 ether, nonce);

        vm.expectRevert("EIP3009: caller must be the recipient");
        vm.prank(relayer);
        usdfc.receiveWithAuthorization(payer, address(relay), 4 ether, 0, type(uint256).max, nonce, v, r, s);
    }

    function testUnprimedTokenCannotDeposit() public {
        Erc3009DepositRelay bare = new Erc3009DepositRelay(IFilecoinPayV2(address(payments)));
        USDFC.mint(payer, 10 ether);
        bytes32 nonce = keccak256("four");
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(
            payerKey,
            keccak256(
                abi.encodePacked(
                    hex"1901",
                    usdfc.domainSeparator(),
                    keccak256(
                        abi.encode(
                            usdfc.RECEIVE_WITH_AUTHORIZATION_TYPEHASH(),
                            payer,
                            address(bare),
                            uint256(4 ether),
                            uint256(0),
                            type(uint256).max,
                            nonce
                        )
                    )
                )
            )
        );

        // step one lands, then FilecoinPayV2's own transfer fails and the relay bubbles that
        vm.expectRevert(SafeTransferLib.TransferFromFailed.selector);
        vm.prank(relayer);
        bare.depositWithAuthorization(asset, payer, 4 ether, 0, type(uint256).max, nonce, v, r, s);
    }
}
