// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.37;

type Permissions is uint256;

using {and as &, equal as ==, not as ~, notEqual as !=, or as |} for Permissions global;
using PermissionsLibrary for Permissions global;

// low nibble: an account over its own balance; high nibble: rails, the payer's bits before the operator's
uint256 constant DEPOSIT_U256 = 1 << 0;
uint256 constant WITHDRAW_U256 = 1 << 1;
uint256 constant TRANSFER_U256 = 1 << 2;
uint256 constant AUTHORIZE_U256 = 1 << 3;
uint256 constant CREATE_RAIL_U256 = 1 << 4;
uint256 constant TERMINATE_RAIL_U256 = 1 << 5;
uint256 constant MODIFY_RAILS_U256 = 1 << 6;

Permissions constant DEPOSIT = Permissions.wrap(DEPOSIT_U256);
Permissions constant WITHDRAW = Permissions.wrap(WITHDRAW_U256);
Permissions constant TRANSFER = Permissions.wrap(TRANSFER_U256);
/// @dev delegating permissions onward, never more than the delegator holds
Permissions constant AUTHORIZE = Permissions.wrap(AUTHORIZE_U256);
/// @dev the payer's grant to an operator, read only as the rail opens
Permissions constant CREATE_RAIL = Permissions.wrap(CREATE_RAIL_U256);
/// @dev the payer's grant to end any rail it pays, forfeiting the lockup to that rail's payee
Permissions constant TERMINATE_RAIL = Permissions.wrap(TERMINATE_RAIL_U256);
/// @dev an operator's grant over the rails it runs
Permissions constant MODIFY_RAILS = Permissions.wrap(MODIFY_RAILS_U256);

// composite permissions
uint256 constant NONE_U256 = 0;
uint256 constant ALL_U256 = type(uint256).max;
uint256 constant DEPOSIT_TO_U256 = DEPOSIT_U256 | TRANSFER_U256;
uint256 constant WITHDRAW_TO_U256 = WITHDRAW_U256 | TRANSFER_U256;

Permissions constant NONE = Permissions.wrap(NONE_U256);
Permissions constant ALL = Permissions.wrap(ALL_U256);
Permissions constant DEPOSIT_TO = Permissions.wrap(DEPOSIT_TO_U256);
Permissions constant WITHDRAW_TO = Permissions.wrap(WITHDRAW_TO_U256);

function and(Permissions a, Permissions b) pure returns (Permissions) {
    return Permissions.wrap(Permissions.unwrap(a) & Permissions.unwrap(b));
}

function or(Permissions a, Permissions b) pure returns (Permissions) {
    return Permissions.wrap(Permissions.unwrap(a) | Permissions.unwrap(b));
}

function equal(Permissions a, Permissions b) pure returns (bool) {
    return Permissions.unwrap(a) == Permissions.unwrap(b);
}

function notEqual(Permissions a, Permissions b) pure returns (bool) {
    return Permissions.unwrap(a) != Permissions.unwrap(b);
}

function not(Permissions a) pure returns (Permissions) {
    return Permissions.wrap(~Permissions.unwrap(a));
}

library PermissionsLibrary {
    function isOperator(Permissions permissions) internal pure returns (bool) {
        return permissions & TRANSFER != NONE;
    }

    function setIsOperator(Permissions permissions, bool approved) internal pure returns (Permissions) {
        if (approved) {
            return permissions | TRANSFER;
        } else {
            return permissions & ~TRANSFER;
        }
    }
}
