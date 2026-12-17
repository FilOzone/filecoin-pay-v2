// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.37;

import {IERC20} from "forge-std/interfaces/IERC20.sol";

/// The ERC-3009 subset a payer needs to fund a FilecoinPayV2 balance from a signature.
/// `receiveWithAuthorization` requires `to` to be the caller, unlike `transferWithAuthorization`.
interface IErc3009 is IERC20 {
    function receiveWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external;
}
