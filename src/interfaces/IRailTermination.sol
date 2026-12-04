// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.37;

import {RailId} from "../lib/RailId.sol";

/// @notice Optional for a FLAG_CALLBACK operator: FilecoinPayV2 calls it after the payer ends the
/// rail, with a fixed stipend, and ignores whether it succeeds
interface IRailTermination {
    /// @notice anyone can call it, so an implementation acts only when msg.sender is FilecoinPayV2
    /// @param railId the rail, deleted; this terminate settled it straight to the recipient
    function payerTerminatedRail(RailId railId) external;
}
