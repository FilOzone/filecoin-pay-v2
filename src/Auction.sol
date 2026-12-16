// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.37;

import {BURN_ADDRESS} from "fvm-solidity/FVMActors.sol";
import {UNIT, mulDiv} from "prb-math/Common.sol";

import {IFilecoinPayV2} from "./interfaces/IFilecoinPayV2.sol";
import {IWFIL} from "./interfaces/IWFIL.sol";
import {exp2Q32} from "./lib/Exp2.sol";
import {TRANSFER, WITHDRAW_TO} from "./lib/Permissions.sol";
import {ScriptBuilder, newScript} from "./lib/Script.sol";

uint40 constant NEVER = type(uint40).max;
/// @dev 2^14 epochs buys the first doubling and the decay is quadratic after it, so the ceiling
/// reaches par in 2^14*sqrt(80) epochs, ~7 weeks, and a drought corrects faster the longer it runs
uint256 constant DECAY_LOG_INTERVAL = 14;
uint256 constant SCALE_HALF_LIFE = 1024; // ~8.5h at 30s epochs
uint256 constant SCALE_STALE = SCALE_HALF_LIFE * 64; // leaves 2^-64 of the memory; exp2 leaves its domain past 191

int256 constant LOG_ONE = int256(1) << 32; // one doubling in Q32.32
int256 constant LOG_BIAS = int256(64) << 32; // exp2 takes unsigned, so -LOG_BIAS is also the price floor
// a thousandth of the 2e9 FIL supply is 2^80.7 attoFIL, so no token unit is worth more
int256 constant LOG_MAX = int256(80) << 32;
int256 constant INITIAL_LOG_PRICE = LOG_MAX; // undiscovered, so the decay finds the price from above
uint256 constant LN2 = 693147180559945309; // ln2 * UNIT, so dividing by it also undoes exp2 scaling

contract Auction {
    IFilecoinPayV2 private immutable PAYMENTS;
    IWFIL private immutable WFIL;
    uint256 private constant NATIVE_TOKEN_ID = 0;

    struct DutchAuction {
        int64 logPrice; // Q32.32 log2(attoFIL per token unit)
        uint128 scale; // quantity whose purchase doubles the price
        uint40 lastEpoch;
        uint24 idle; // epochs of silence the decay has already charged for
    }

    /// @dev the token address is the slot, shifted to the top because the storage trie branches
    /// from the high bits; indexing low buries every token under one more node. No state variable
    /// may be declared: solc would place it on slot 0, which is the native token's own entry
    function _auctionOf(address token) private pure returns (DutchAuction storage auction) {
        assembly ("memory-safe") {
            auction.slot := shl(96, token)
        }
    }

    function auctionOf(address token)
        external
        view
        returns (int64 logPrice, uint128 scale, uint40 lastEpoch, uint24 idle)
    {
        DutchAuction storage auction = _auctionOf(token);
        return (auction.logPrice, auction.scale, auction.lastEpoch, auction.idle);
    }

    constructor(IWFIL wfil) {
        PAYMENTS = IFilecoinPayV2(msg.sender);
        WFIL = wfil;
        _auctionOf(address(0)).lastEpoch = NEVER;
        _auctionOf(address(wfil)).lastEpoch = NEVER;
    }

    receive() external payable {}

    error TransferFailed();

    function unwrap() external payable {
        address payments = address(PAYMENTS);
        address wfil = address(WFIL);
        uint256 wrapped = PAYMENTS.balanceOf(address(this), uint256(uint160(wfil)));
        bool success1;
        assembly ("memory-safe") {
            // preimage [16,84): selector(4) token(20) amount(32)
            // offsets strictly decrease, so each store overwrites the zero padding of the previous one
            mstore(52, wrapped)
            mstore(20, wfil)
            mstore(0, 0xf3fef3a3000000000000000000000000)
            success1 := call(gas(), payments, 0, 16, 68, 0, 0)
            // the amount reached into the free memory pointer's own padding
            mstore(52, 0)
        }
        // read after the withdraw, so stray WFIL the auction already held unwraps with it
        uint256 held = WFIL.balanceOf(address(this));
        bool success2;
        assembly ("memory-safe") {
            // preimage [28,64): selector(4) amount(32)
            mstore(32, held)
            mstore(0, 0x2e1a7d4d)
            success2 := call(gas(), wfil, 0, 28, 36, 0, 0)
        }
        require(success1 && success2, TransferFailed());
    }

    function burn() external payable {
        uint256 selfBalance = address(this).balance;
        PAYMENTS.executeScript{value: selfBalance}(
            WITHDRAW_TO,
            newScript()
                .withdrawTo(uint128(selfBalance + PAYMENTS.balanceOf(address(this), NATIVE_TOKEN_ID)), BURN_ADDRESS)
                .build()
        );
    }

    event Auctioned(address indexed token, uint128 bite, uint128 valuation, uint128 paid);

    error Insufficient(uint256 valuation);

    /// @return attoFIL per token unit, scaled by UNIT
    function _unitPrice(int256 logPrice) private pure returns (uint256) {
        return exp2Q32(uint256(logPrice + LOG_BIAS)) >> 64;
    }

    /// @dev decays only the excess over `available`, so the scale is never below what a buyer could take
    function _scaleOf(uint256 remembered, uint256 available, uint256 elapsed) private pure returns (uint256) {
        if (remembered <= available || elapsed >= SCALE_STALE) {
            return available;
        }
        return available + (remembered - available) * UNIT / exp2Q32((elapsed << 32) / SCALE_HALF_LIFE);
    }

    function accept(address token, uint128 bite, uint128 price) external payable {
        DutchAuction storage stored = _auctionOf(token);
        // one slot, so solc folds these into a single SLOAD and they stay off memory
        (int64 lastLogPrice, uint128 lastScale, uint40 lastEpoch, uint24 lastIdle) =
            (stored.logPrice, stored.scale, stored.lastEpoch, stored.idle);
        uint256 available = PAYMENTS.balanceOf(address(this), uint256(uint160(token)));

        int256 logPrice = INITIAL_LOG_PRICE;
        uint256 scale;
        uint256 idle;
        if (lastEpoch == 0) {
            scale = available;
        } else {
            uint256 delta = block.number - uint256(lastEpoch); // NEVER underflows, blocking the token
            idle = uint256(lastIdle) + delta;
            // charging the step from `lastIdle` telescopes over any partition of a silence, so
            // accepting through one cannot restart the acceleration
            uint256 step = idle * idle - uint256(lastIdle) * lastIdle;
            logPrice = int256(lastLogPrice) - int256(step << (32 - 2 * DECAY_LOG_INTERVAL));
            if (logPrice < -LOG_BIAS) {
                logPrice = -LOG_BIAS;
            }
            // the memory decays in real time, which composes exactly, so it takes `delta` alone
            scale = _scaleOf(uint256(lastScale), available, delta);
        }

        // a bite that can settle is at most `available` <= `scale`, so one purchase is at most one doubling
        int256 doublings = int256((uint256(bite) << 32) / scale);
        // the integral of 2^(logPrice + q/scale) over the bite, so splitting a purchase in two
        // costs what making it at once would
        uint256 valuation = mulDiv(scale, _unitPrice(logPrice + doublings) - _unitPrice(logPrice), LN2);
        require(price > valuation, Insufficient(valuation)); // strict, so every bite costs at least 1

        int256 next = logPrice + doublings;
        if (next > LOG_MAX) {
            next = LOG_MAX;
        }
        // the silence is spent in proportion to the price move, so a bite too small to move it
        // spends none; a bite past the whole lot spends it all, and reverts on the transfer anyway;
        // past the cap the price has been on the floor for sixteen years
        idle = doublings < LOG_ONE ? idle - ((idle * uint256(doublings)) >> 32) : 0;
        if (idle > type(uint24).max) {
            idle = type(uint24).max;
        }
        stored.logPrice = int64(next);
        stored.scale = uint128(scale);
        stored.lastEpoch = uint40(block.number);
        stored.idle = uint24(idle);
        emit Auctioned(token, bite, uint128(valuation), price);

        ScriptBuilder builder = newScript();
        if (msg.value < price) {
            builder.transferFrom(address(this), price - uint128(msg.value), msg.sender);
        }

        PAYMENTS.executeScript(TRANSFER, builder.setToken(token).transfer(msg.sender, bite).build());
    }
}
