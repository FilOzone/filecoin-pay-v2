// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.37;

import {IRailV2} from "../../src/interfaces/IRail.sol";
import {RailId} from "../../src/lib/RailId.sol";

/// @dev a callback rail's operator has to be a contract, so the benchmark drives one from an EOA
contract MockRailOperator is IRailV2 {
    address private immutable PAYMENTS;

    constructor(address payments) {
        PAYMENTS = payments;
    }

    /// @dev returning no script prices the callback itself, so a measurement over it is a floor
    function settleRail(RailId, uint256, uint256, uint256, uint256) external pure returns (bytes memory script) {}

    function perform(bytes calldata data) external {
        (bool ok, bytes memory returned) = PAYMENTS.call(data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(returned, 32), mload(returned))
            }
        }
    }
}
