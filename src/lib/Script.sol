// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.37;

import {Permissions} from "./Permissions.sol";

// ops that share a prologue are numbered adjacently, so that _dispatch reads the operands and
// runs the checks they have in common once: contract code costs Filecoin gas on every call

uint256 constant POP = 0;
uint256 constant PUSH = 1;
uint256 constant RESET = 2;
uint256 constant SUDO = 3;
uint256 constant SETTOKEN = 4;
uint256 constant AUTHORIZE = 5;
// SETRAIL names the same rail CREATERAIL does, without creating it
uint256 constant SETRAIL = 6;
uint256 constant CREATERAIL = 7;
uint256 constant SETTLERAIL = 8;
// _dispatch tells these four apart by order and parity: the bare pair leads the TO pair,
// and an even op deposits where an odd op withdraws
uint256 constant WITHDRAW = 9;
uint256 constant DEPOSIT = 10;
uint256 constant WITHDRAWTO = 11;
uint256 constant DEPOSITTO = 12;
uint256 constant TRANSFER = 13;
uint256 constant TRANSFERFROM = 14;
uint256 constant TRANSFERALL = 15;
uint256 constant INCREASERATE = 16;
uint256 constant DECREASERATE = 17;
uint256 constant SETRATE = 18;
uint256 constant DISBURSEALL = 19;
uint256 constant DISBURSE = 20;
uint256 constant PAY = 21;
uint256 constant LOCK = 22;
uint256 constant UNLOCK = 23;
uint256 constant SETAVAILABLE = 24;
// the operator terminates the rail its own identity derives; the payer names the operator instead
uint256 constant TERMINATERAIL = 25;
uint256 constant TERMINATERAILBY = 26;
uint256 constant EXTSLOAD = 27;

/// @dev Concatenate scripts without leaking memory, unlike concat(bytes, bytes)
/// @dev Important: do not allocate memory when building scripts

/// @dev the bytes head of a script that is still growing: only build() can set its length
type ScriptBuilder is uint256;

using ScriptBuilderLibrary for ScriptBuilder global;

function newScript() pure returns (ScriptBuilder scriptBuilder) {
    assembly ("memory-safe") {
        scriptBuilder := mload(0x40)
        mstore(0x40, add(0x20, scriptBuilder))
    }
}

library ScriptBuilderLibrary {
    function build(ScriptBuilder scriptBuilder) internal pure returns (bytes memory script) {
        assembly ("memory-safe") {
            script := scriptBuilder
            mstore(script, sub(mload(0x40), add(0x20, script)))
        }
    }

    // returning the builder ensures the evaluation order is deterministic

    // operands are stored left-aligned at ascending offsets, so each store overwrites the zero
    // padding of the previous one, and the next op overwrites the padding of the last

    function pop(ScriptBuilder scriptBuilder) internal pure returns (ScriptBuilder) {
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore8(buf, POP)
            mstore(0x40, add(1, buf))
        }
        return scriptBuilder;
    }

    function push(ScriptBuilder scriptBuilder) internal pure returns (ScriptBuilder) {
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore8(buf, PUSH)
            mstore(0x40, add(1, buf))
        }
        return scriptBuilder;
    }

    function reset(ScriptBuilder scriptBuilder) internal pure returns (ScriptBuilder) {
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore8(buf, RESET)
            mstore(0x40, add(1, buf))
        }
        return scriptBuilder;
    }

    function sudo(ScriptBuilder scriptBuilder, address who) internal pure returns (ScriptBuilder) {
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore(buf, or(shl(248, SUDO), shl(88, who)))
            mstore(0x40, add(21, buf))
        }
        return scriptBuilder;
    }

    function setToken(ScriptBuilder scriptBuilder, address token) internal pure returns (ScriptBuilder) {
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore(buf, or(shl(248, SETTOKEN), shl(88, token)))
            mstore(0x40, add(21, buf))
        }
        return scriptBuilder;
    }

    /// @dev only the low byte of the permissions travels, which the dispatcher narrows to its scope
    function authorize(ScriptBuilder scriptBuilder, address operator, Permissions permissions)
        internal
        pure
        returns (ScriptBuilder)
    {
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore(buf, or(or(shl(248, AUTHORIZE), shl(88, operator)), shl(80, and(0xff, permissions))))
            mstore(0x40, add(22, buf))
        }
        return scriptBuilder;
    }

    function setRail(ScriptBuilder scriptBuilder, address from, address recipient, uint64 nonce)
        internal
        pure
        returns (ScriptBuilder)
    {
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore(buf, or(shl(248, SETRAIL), shl(88, from)))
            mstore(add(21, buf), or(shl(96, recipient), shl(32, nonce)))
            mstore(0x40, add(49, buf))
        }
        return scriptBuilder;
    }

    function createRail(ScriptBuilder scriptBuilder, address from, address recipient, uint64 nonce)
        internal
        pure
        returns (ScriptBuilder)
    {
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore(buf, or(shl(248, CREATERAIL), shl(88, from)))
            mstore(add(21, buf), or(shl(96, recipient), shl(32, nonce)))
            mstore(0x40, add(49, buf))
        }
        return scriptBuilder;
    }

    /// @dev the operator trails the rail CREATERAIL also names, which is what lets them share a read
    function settleRail(ScriptBuilder scriptBuilder, address from, address recipient, uint64 nonce, address operator)
        internal
        pure
        returns (ScriptBuilder)
    {
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore(buf, or(shl(248, SETTLERAIL), shl(88, from)))
            mstore(add(21, buf), or(shl(96, recipient), shl(32, nonce)))
            mstore(add(49, buf), shl(96, operator))
            mstore(0x40, add(69, buf))
        }
        return scriptBuilder;
    }

    function withdraw(ScriptBuilder scriptBuilder, uint128 amount) internal pure returns (ScriptBuilder) {
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore(buf, or(shl(248, WITHDRAW), shl(120, amount)))
            mstore(0x40, add(17, buf))
        }
        return scriptBuilder;
    }

    function deposit(ScriptBuilder scriptBuilder, uint128 amount) internal pure returns (ScriptBuilder) {
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore(buf, or(shl(248, DEPOSIT), shl(120, amount)))
            mstore(0x40, add(17, buf))
        }
        return scriptBuilder;
    }

    function withdrawTo(ScriptBuilder scriptBuilder, uint128 amount, address recipient)
        internal
        pure
        returns (ScriptBuilder)
    {
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore(buf, or(shl(248, WITHDRAWTO), shl(120, amount)))
            mstore(add(17, buf), shl(96, recipient))
            mstore(0x40, add(37, buf))
        }
        return scriptBuilder;
    }

    function depositTo(ScriptBuilder scriptBuilder, uint128 amount, address recipient)
        internal
        pure
        returns (ScriptBuilder)
    {
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore(buf, or(shl(248, DEPOSITTO), shl(120, amount)))
            mstore(add(17, buf), shl(96, recipient))
            mstore(0x40, add(37, buf))
        }
        return scriptBuilder;
    }

    /// @dev the recipient leads, so TRANSFERALL shares the read
    function transfer(ScriptBuilder scriptBuilder, address recipient, uint128 amount)
        internal
        pure
        returns (ScriptBuilder)
    {
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore(buf, or(shl(248, TRANSFER), shl(88, recipient)))
            mstore(add(21, buf), shl(128, amount))
            mstore(0x40, add(37, buf))
        }
        return scriptBuilder;
    }

    /// @dev the owner trails what TRANSFER also names, which is what lets them share a read
    function transferFrom(ScriptBuilder scriptBuilder, address recipient, uint128 amount, address owner)
        internal
        pure
        returns (ScriptBuilder)
    {
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore(buf, or(shl(248, TRANSFERFROM), shl(88, recipient)))
            mstore(add(21, buf), shl(128, amount))
            mstore(add(37, buf), shl(96, owner))
            mstore(0x40, add(57, buf))
        }
        return scriptBuilder;
    }

    function transferAll(ScriptBuilder scriptBuilder, address recipient) internal pure returns (ScriptBuilder) {
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore(buf, or(shl(248, TRANSFERALL), shl(88, recipient)))
            mstore(0x40, add(21, buf))
        }
        return scriptBuilder;
    }

    function increaseRate(ScriptBuilder scriptBuilder, uint88 rate) internal pure returns (ScriptBuilder) {
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore(buf, or(shl(248, INCREASERATE), shl(160, rate)))
            mstore(0x40, add(12, buf))
        }
        return scriptBuilder;
    }

    function decreaseRate(ScriptBuilder scriptBuilder, uint88 rate) internal pure returns (ScriptBuilder) {
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore(buf, or(shl(248, DECREASERATE), shl(160, rate)))
            mstore(0x40, add(12, buf))
        }
        return scriptBuilder;
    }

    function setRate(ScriptBuilder scriptBuilder, uint88 rate) internal pure returns (ScriptBuilder) {
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore(buf, or(shl(248, SETRATE), shl(160, rate)))
            mstore(0x40, add(12, buf))
        }
        return scriptBuilder;
    }

    function disburseAll(ScriptBuilder scriptBuilder) internal pure returns (ScriptBuilder) {
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore8(buf, DISBURSEALL)
            mstore(0x40, add(1, buf))
        }
        return scriptBuilder;
    }

    function disburse(ScriptBuilder scriptBuilder, uint128 amount) internal pure returns (ScriptBuilder) {
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore(buf, or(shl(248, DISBURSE), shl(120, amount)))
            mstore(0x40, add(17, buf))
        }
        return scriptBuilder;
    }

    function pay(ScriptBuilder scriptBuilder, uint128 amount) internal pure returns (ScriptBuilder) {
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore(buf, or(shl(248, PAY), shl(120, amount)))
            mstore(0x40, add(17, buf))
        }
        return scriptBuilder;
    }

    function lock(ScriptBuilder scriptBuilder, uint128 amount) internal pure returns (ScriptBuilder) {
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore(buf, or(shl(248, LOCK), shl(120, amount)))
            mstore(0x40, add(17, buf))
        }
        return scriptBuilder;
    }

    function unlock(ScriptBuilder scriptBuilder, uint128 amount) internal pure returns (ScriptBuilder) {
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore(buf, or(shl(248, UNLOCK), shl(120, amount)))
            mstore(0x40, add(17, buf))
        }
        return scriptBuilder;
    }

    function setAvailable(ScriptBuilder scriptBuilder, uint128 amount) internal pure returns (ScriptBuilder) {
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore(buf, or(shl(248, SETAVAILABLE), shl(120, amount)))
            mstore(0x40, add(17, buf))
        }
        return scriptBuilder;
    }

    function terminateRail(ScriptBuilder scriptBuilder) internal pure returns (ScriptBuilder) {
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore8(buf, TERMINATERAIL)
            mstore(0x40, add(1, buf))
        }
        return scriptBuilder;
    }

    /// @dev for the payer, who is the authenticated party rather than an operand
    function terminateRailBy(ScriptBuilder scriptBuilder, address operator) internal pure returns (ScriptBuilder) {
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore(buf, or(shl(248, TERMINATERAILBY), shl(88, operator)))
            mstore(0x40, add(21, buf))
        }
        return scriptBuilder;
    }

    /// @dev the one operand that fills a word, so the opcode cannot share the store
    function extsload(ScriptBuilder scriptBuilder, bytes32 slot) internal pure returns (ScriptBuilder) {
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore8(buf, EXTSLOAD)
            mstore(add(1, buf), slot)
            mstore(0x40, add(33, buf))
        }
        return scriptBuilder;
    }
}
