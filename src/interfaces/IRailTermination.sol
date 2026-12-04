// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.37;

import {RailId} from "../lib/RailId.sol";

/// @notice Optional for a FLAG_CALLBACK operator: FilecoinPayV2 calls it after the payer ends the
/// rail, with a fixed stipend, and ignores whether it succeeds
interface IRailTermination {
    /// @param railId the rail, already settled to the recipient without IRailV2.settleRail, and deleted
    function payerTerminatedRail(RailId railId) external;
}
