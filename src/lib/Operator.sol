// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.37;

import {IFilecoinPayV2} from "../interfaces/IFilecoinPayV2.sol";
import {RailId, RailIdLibrary, Stream} from "./RailId.sol";
import {ScriptBuilder, newScript} from "./Script.sol";

/// @dev The single-rail-operation entry points, as the scripts an operator builds for itself:
/// contract code costs Filecoin gas on every call, so these live in the caller rather than in
/// FilecoinPayV2. Every check is still the dispatcher's, which derives the rail from the identity
/// it authenticated, so a caller reaching a rail it does not run derives one that does not exist.
/// The caller is that identity, which is why each operation names the far side of its rail only.
library OperatorLibrary {
    using RailIdLibrary for address;
    using RailIdLibrary for Stream;

    /// @dev a script starts on the native token, so only another one costs an op
    function _script(address token) private pure returns (ScriptBuilder script) {
        script = newScript();
        if (token != address(0)) {
            script = script.setToken(token);
        }
    }

    /// @param nonce high bit is FLAG_CALLBACK, settling through IRailV2 callbacks rather than to
    /// recipient, except the payer's terminateRailBy, which pays the whole lockup to the recipient;
    /// the low 63 bits distinguish rails sharing the other arguments
    function createRail(IFilecoinPayV2 payments, address from, address recipient, uint64 nonce, address token)
        internal
        returns (RailId railId)
    {
        payments.executeScript(_script(token).createRail(from, recipient, nonce).build());
        // executeScript answers with the words EXTSLOAD read and CREATERAIL writes none, so the rail
        // it just opened is derived rather than returned
        return address(this).deriveRail(from, recipient, uint256(uint160(token)), nonce).getRailId();
    }

    function modifyRate(
        IFilecoinPayV2 payments,
        address from,
        address recipient,
        uint64 nonce,
        address token,
        uint88 rate
    ) internal {
        payments.executeScript(_script(token).setRail(from, recipient, nonce).setRate(rate).build());
    }

    function disburse(
        IFilecoinPayV2 payments,
        address from,
        address recipient,
        uint64 nonce,
        address token,
        uint128 amount
    ) internal {
        payments.executeScript(_script(token).setRail(from, recipient, nonce).disburse(amount).build());
    }

    function lock(IFilecoinPayV2 payments, address from, address recipient, uint64 nonce, address token, uint128 amount)
        internal
    {
        payments.executeScript(_script(token).setRail(from, recipient, nonce).lock(amount).build());
    }

    function unlock(
        IFilecoinPayV2 payments,
        address from,
        address recipient,
        uint64 nonce,
        address token,
        uint128 amount
    ) internal {
        payments.executeScript(_script(token).setRail(from, recipient, nonce).unlock(amount).build());
    }

    function _terminate(address from, address recipient, uint64 nonce, address token)
        private
        pure
        returns (bytes memory script)
    {
        return _script(token).setRail(from, recipient, nonce).terminateRail().build();
    }

    function terminateRail(IFilecoinPayV2 payments, address from, address recipient, uint64 nonce, address token)
        internal
    {
        payments.executeScript(_terminate(from, recipient, nonce, token));
    }

    /// @dev a terminate reverts on a rail whose callback refuses to settle or whose payer the settle
    /// cannot reach, neither of which a caller winding the rail down has an answer to. `try` reaches
    /// no internal function, so it wraps the call here rather than at the call site
    function tryTerminateRail(IFilecoinPayV2 payments, address from, address recipient, uint64 nonce, address token)
        internal
        returns (bool terminated)
    {
        try payments.executeScript(_terminate(from, recipient, nonce, token)) {
            return true;
        } catch {
            return false;
        }
    }

    /// @dev the payer's exit, which names the operator because the rail derives from it, and which
    /// forfeits the whole lockup rather than only the debt
    function terminateRailBy(IFilecoinPayV2 payments, address operator, address recipient, uint64 nonce, address token)
        internal
    {
        // TERMINATERAILBY takes the payer from the identity it authenticated, so SETRAIL's is unread
        payments.executeScript(
            _script(token).setRail(address(this), recipient, nonce).terminateRailBy(operator).build()
        );
    }
}
