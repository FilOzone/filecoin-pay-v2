// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.37;

import {IErc3009} from "../interfaces/IErc3009.sol";
import {IFilecoinPayV2} from "../interfaces/IFilecoinPayV2.sol";

/// Funds a FilecoinPayV2 balance from an ERC-3009 authorization, so a payer holding only an
/// ERC-3009 token and no FIL can deposit from a signature while someone else pays the gas.
///
/// Two steps in one transaction: `receiveWithAuthorization` moves the payer's tokens here, then
/// `depositTo` moves them on and credits the payer. The tokens rest here only between the two.
contract Erc3009DepositRelay {
    IFilecoinPayV2 internal immutable PAYMENTS;

    constructor(IFilecoinPayV2 payments) {
        PAYMENTS = payments;
    }

    /// Lets `depositTo` pull what step one deposited. Permissionless and idempotent: the allowance
    /// only ever lets FilecoinPayV2 move tokens this contract is holding mid-relay.
    function prime(IErc3009 token) external {
        token.approve(address(PAYMENTS), type(uint256).max);
    }

    /// @dev The authorization commits to `from`, `to`, `value` and the validity window, but to no
    /// downstream recipient, so the credit goes to `from` and this takes no recipient argument.
    /// A relay that chose the recipient would let whoever submits the signature divert the deposit.
    function depositWithAuthorization(
        IErc3009 token,
        address from,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external {
        // Both callees return nothing, so a Solidity call would precede each with an EXTCODESIZE,
        // and on FEVM that is a cross-actor GetBytecode send plus a fetch of the whole callee body.
        // The buffer sits above the free memory pointer and nothing here allocates after it, so it
        // needs no bump; it never reaches the pointer itself.
        address payments = address(PAYMENTS);
        address asset = address(token);
        assembly ("memory-safe") {
            let buf := mload(0x40)
            // receiveWithAuthorization's `to` must be the caller, so only this contract can submit
            // the authorization, which keeps step one from landing without step two
            mstore(buf, 0xef55bec600000000000000000000000000000000000000000000000000000000)
            mstore(add(buf, 0x04), from)
            mstore(add(buf, 0x24), address())
            mstore(add(buf, 0x44), value)
            mstore(add(buf, 0x64), validAfter)
            mstore(add(buf, 0x84), validBefore)
            mstore(add(buf, 0xa4), nonce)
            mstore(add(buf, 0xc4), v)
            mstore(add(buf, 0xe4), r)
            mstore(add(buf, 0x104), s)
            if iszero(call(gas(), asset, 0, buf, 0x124, 0x00, 0x00)) {
                returndatacopy(buf, 0x00, returndatasize())
                revert(buf, returndatasize())
            }
            // depositTo(token, recipient, amount), crediting the payer
            mstore(buf, 0xf213159c00000000000000000000000000000000000000000000000000000000)
            mstore(add(buf, 0x04), asset)
            mstore(add(buf, 0x24), from)
            mstore(add(buf, 0x44), value)
            if iszero(call(gas(), payments, 0, buf, 0x64, 0x00, 0x00)) {
                returndatacopy(buf, 0x00, returndatasize())
                revert(buf, returndatasize())
            }
        }
    }
}
