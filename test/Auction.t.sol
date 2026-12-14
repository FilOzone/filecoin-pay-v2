// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.37;

import {WFIL} from "fevmate/token/WFIL.sol";
import {Vm} from "forge-std/Vm.sol";
import {stdError} from "forge-std/StdError.sol";
import {BURN_ADDRESS} from "fvm-solidity/FVMActors.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {IERC6909} from "forge-std/interfaces/IERC6909.sol";

import {USDFC} from "./fixtures/USDFC.sol";
import {MockERC20} from "./mocks/MockERC20.sol";

import {Auction, DECAY_LOG_INTERVAL, LOG_BIAS, LOG_MAX, LOG_ONE, SCALE_HALF_LIFE} from "../src/Auction.sol";
import {FilecoinPayV2} from "../src/FilecoinPayV2.sol";
import {TRANSFER} from "../src/lib/Permissions.sol";
import {FilecoinPayTest} from "./FilecoinPayTest.sol";

contract AuctionTest is FilecoinPayTest {
    function depositNative(address from, address to, uint256 amount) internal {
        vm.deal(from, amount);
        vm.prank(from);
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(from, address(0), to, NATIVE_TOKEN, amount);
        payments.depositTo{value: amount}(to);
    }

    function testBurn() public {
        depositNative(alice, address(auction), 5 ether);

        vm.deal(address(auction), 2 ether);

        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(address(auction), address(0), address(auction), NATIVE_TOKEN, 2 ether);
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(address(auction), address(auction), address(0), NATIVE_TOKEN, 7 ether);
        auction.burn();

        assertEq(BURN_ADDRESS.balance, 7 ether);
    }

    function mockAndDepositTo(MockERC20 token, address from, address to, uint256 amount) internal {
        token.mint(from, amount);
        erc20DepositTo(IERC20(address(token)), from, to, amount);
    }

    function erc20DepositTo(IERC20 token, address from, address to, uint256 amount) internal {
        vm.expectEmit(address(token));
        emit IERC20.Approval(from, address(payments), amount);
        vm.prank(from);
        token.approve(address(payments), amount);

        uint256 tokenId = uint256(uint160(address(token)));

        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(from, address(0), to, tokenId, amount);
        vm.expectEmit(address(token));
        emit IERC20.Transfer(from, address(payments), amount);
        vm.prank(from);
        payments.depositTo(address(token), to, amount);
    }

    function depositWrapped(address from, address to, uint256 amount) internal {
        vm.deal(from, amount);

        vm.expectEmit(address(wfil));
        emit WFIL.Deposit(from, amount);
        vm.prank(from);
        wfil.deposit{value: amount}();

        erc20DepositTo(IERC20(address(wfil)), from, to, amount);
    }

    function testUnwrap() public {
        depositWrapped(alice, address(auction), 5 ether);

        uint256 wfil_token = uint256(uint160(address(wfil)));

        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(address(auction), address(auction), address(0), wfil_token, 5 ether);
        vm.expectEmit(address(wfil));
        emit WFIL.Withdrawal(address(auction), 5 ether);
        auction.unwrap();

        assertEq(address(auction).balance, 5 ether);
        assertEq(BURN_ADDRESS.balance, 0);

        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(address(auction), address(0), address(auction), NATIVE_TOKEN, 5 ether);
        vm.expectEmit(address(payments));
        emit IERC6909.Transfer(address(auction), address(auction), address(0), NATIVE_TOKEN, 5 ether);
        auction.burn();

        assertEq(address(auction).balance, 0);
        assertEq(BURN_ADDRESS.balance, 5 ether);
    }

    function testAcceptNativeOrWrappedReverts() public {
        depositNative(alice, alice, 1 ether);
        depositWrapped(alice, address(auction), 1 ether);
        depositNative(alice, address(auction), 1 ether);

        // the constructor dates both auctions NEVER, so measuring elapsed underflows
        vm.expectRevert(stdError.arithmeticError);
        auction.accept(address(0), 1 ether, 1 ether);
        vm.expectRevert(stdError.arithmeticError);
        auction.accept(address(wfil), 1 ether, 1 ether);
    }

    uint256 constant WHOLE_OF_16 = 23083120654223414531; // 16 ether / ln2

    function usdfcId() internal view returns (uint256) {
        return uint256(uint160(address(usdfc)));
    }

    function logPriceOf(address t) internal view returns (int64 l) {
        (l,,,) = auction.auctionOf(t);
    }

    function scaleOf(address t) internal view returns (uint128 s) {
        (, s,,) = auction.auctionOf(t);
    }

    function idleOf(address t) internal view returns (uint24 i) {
        (,,, i) = auction.auctionOf(t);
    }

    function fund(uint256 nativeAmount, uint256 tokenAmount) internal {
        if (tokenAmount > 0) {
            USDFC.mint(alice, tokenAmount);
            vm.prank(alice);
            usdfc.approve(address(payments), tokenAmount);
            vm.prank(alice);
            payments.depositTo(address(usdfc), address(auction), tokenAmount);
        }
        if (nativeAmount > 0) {
            vm.deal(alice, nativeAmount);
            vm.prank(alice);
            payments.depositTo{value: nativeAmount}(alice);
        }
        vm.prank(alice);
        payments.setOperator(address(auction), true);
    }

    /// @dev a new auction starts at the ceiling and takes weeks to decay out of it; the cases about
    /// the curve rather than that descent date the auction at par instead of waiting it out
    function startAtPar() internal {
        poke(0, 0);
    }

    function testNewAuctionStartsAtTheCeiling() public {
        fund(1, 16 ether);

        // a thousandth of the FIL supply per unit puts the lot past anything uint128 could pay
        assertGt(valuationOf(16 ether), type(uint128).max);

        // an empty accept is the only affordable sale, and it dates the auction so the decay starts
        vm.prank(alice);
        auction.accept(address(usdfc), 0, 1);
        assertEq(logPriceOf(address(usdfc)), int64(LOG_MAX));
        assertEq(scaleOf(address(usdfc)), 16 ether);
    }

    /// @dev quadratic, so m << DECAY_LOG_INTERVAL epochs of silence is exactly m^2 doublings
    function testCeilingDecaysToParInSevenWeeks() public {
        fund(3, 16 ether);
        vm.prank(alice);
        auction.accept(address(usdfc), 0, 1);

        // 64 doublings in 45.5 days, where a fixed halving interval would have given 8
        vm.roll(vm.getBlockNumber() + (8 << DECAY_LOG_INTERVAL));
        vm.prank(alice);
        auction.accept(address(usdfc), 0, 1);
        assertEq(logPriceOf(address(usdfc)), int64(LOG_MAX - 64 * LOG_ONE));

        // and 81 of them in 51.2 days, so the ceiling is spent inside eight weeks
        poke(int64(LOG_MAX), 0);
        vm.roll(vm.getBlockNumber() + (9 << DECAY_LOG_INTERVAL));
        vm.prank(alice);
        auction.accept(address(usdfc), 0, 1);
        assertEq(logPriceOf(address(usdfc)), int64(-LOG_ONE));
    }

    /// @dev the decay charges the step between idle totals, so accepting through a silence cannot
    /// restart the acceleration: 1 attoFIL an epoch used to hold the price where it stood
    function testPokingCannotStallTheDecay() public {
        fund(100, 16 ether);
        vm.prank(alice);
        auction.accept(address(usdfc), 0, 1);
        uint256 snap = vm.snapshotState();

        vm.roll(vm.getBlockNumber() + (8 << DECAY_LOG_INTERVAL));
        vm.prank(alice);
        auction.accept(address(usdfc), 0, 1);
        int64 control = logPriceOf(address(usdfc));
        assertEq(control, int64(LOG_MAX - 64 * LOG_ONE));

        vm.revertToState(snap);

        // the same silence in 64 pieces, each committed by an empty accept
        for (uint256 i = 0; i < 64; i++) {
            vm.roll(vm.getBlockNumber() + ((8 << DECAY_LOG_INTERVAL) / 64));
            vm.prank(alice);
            auction.accept(address(usdfc), 0, 1);
        }
        assertEq(logPriceOf(address(usdfc)), control);
        assertEq(idleOf(address(usdfc)), 8 << DECAY_LOG_INTERVAL);
    }

    /// @dev a unit bite moves a lot this size by no doublings at all, so it must spend none of the
    /// silence either; spending it per bite instead held a new auction at the ceiling for pennies
    function testUnitBitesCannotStallTheDecay() public {
        fund(2000, 16 ether);
        vm.prank(alice);
        auction.accept(address(usdfc), 0, 1);
        uint256 snap = vm.snapshotState();

        vm.roll(vm.getBlockNumber() + SCALE_HALF_LIFE);
        vm.prank(alice);
        auction.accept(address(usdfc), 0, 1);
        int64 control = logPriceOf(address(usdfc));
        assertEq(int256(LOG_MAX - control), (int256(SCALE_HALF_LIFE) * int256(SCALE_HALF_LIFE)) << 4);

        vm.revertToState(snap);

        // the same silence, taking one unit of the lot every epoch
        for (uint256 i = 0; i < SCALE_HALF_LIFE; i++) {
            vm.roll(vm.getBlockNumber() + 1);
            vm.prank(alice);
            auction.accept(address(usdfc), 1, 1);
        }
        assertEq(logPriceOf(address(usdfc)), control);
    }

    /// @dev one epoch past the cap wraps to an empty counter without the clamp, which would hand a
    /// 194-year-dead auction the acceleration of a fresh one
    function testIdleSaturatesAtTheCap() public {
        fund(3, 16 ether);
        vm.prank(alice);
        auction.accept(address(usdfc), 0, 1);

        vm.roll(vm.getBlockNumber() + uint256(type(uint24).max) + 1);
        vm.prank(alice);
        auction.accept(address(usdfc), 0, 1);
        assertEq(idleOf(address(usdfc)), type(uint24).max);
        assertEq(logPriceOf(address(usdfc)), int64(-LOG_BIAS));

        // saturated is not dead: a clear spends it and lifts the floor by its doubling
        vm.prank(alice);
        auction.accept(address(usdfc), 16 ether, 1);
        assertEq(idleOf(address(usdfc)), 0);
        assertEq(logPriceOf(address(usdfc)), int64(LOG_ONE - LOG_BIAS));
    }

    /// @dev taking the whole lot spends all of the silence, so the next one accelerates from zero
    function testFullTakeResetsTheDecay() public {
        startAtPar();
        fund(WHOLE_OF_16 * 2, 16 ether);

        // two decay intervals is four doublings, and the clear takes one back
        vm.roll(vm.getBlockNumber() + (2 << DECAY_LOG_INTERVAL));
        vm.prank(alice);
        auction.accept(address(usdfc), 16 ether, uint128(WHOLE_OF_16));
        assertEq(idleOf(address(usdfc)), 0);
        assertEq(logPriceOf(address(usdfc)), int64(-3 * LOG_ONE));

        // one interval now costs one doubling; carrying the first two would have cost five
        fund(WHOLE_OF_16 * 2, 16 ether);
        vm.roll(vm.getBlockNumber() + (1 << DECAY_LOG_INTERVAL));
        vm.prank(alice);
        auction.accept(address(usdfc), 16 ether, uint128(WHOLE_OF_16));
        assertEq(logPriceOf(address(usdfc)), int64(-3 * LOG_ONE));
    }

    function testSalesSpendTheIdleTheyCleared() public {
        startAtPar();
        fund(WHOLE_OF_16 * 4, 16 ether);
        vm.roll(vm.getBlockNumber() + (1 << DECAY_LOG_INTERVAL));

        // half the lot is half a doubling, so it spends half the silence
        vm.prank(alice);
        auction.accept(address(usdfc), 8 ether, uint128(WHOLE_OF_16));
        assertEq(idleOf(address(usdfc)), (1 << DECAY_LOG_INTERVAL) / 2);

        // the rest is half of the remembered lot again, not of the balance
        vm.prank(alice);
        auction.accept(address(usdfc), 8 ether, uint128(WHOLE_OF_16));
        assertEq(idleOf(address(usdfc)), (1 << DECAY_LOG_INTERVAL) / 4);
    }

    function testParPricesWholeBalanceAtOneDoubling() public {
        startAtPar();
        fund(WHOLE_OF_16 + 1, 16 ether);

        vm.expectRevert(abi.encodeWithSelector(Auction.Insufficient.selector, WHOLE_OF_16));
        vm.prank(alice);
        auction.accept(address(usdfc), 16 ether, uint128(WHOLE_OF_16));

        vm.expectEmit(address(auction));
        emit Auction.Auctioned(address(usdfc), 16 ether, uint128(WHOLE_OF_16), uint128(WHOLE_OF_16 + 1));
        vm.prank(alice);
        auction.accept(address(usdfc), 16 ether, uint128(WHOLE_OF_16 + 1));

        assertEq(logPriceOf(address(usdfc)), int64(LOG_ONE));
        assertEq(uint256(scaleOf(address(usdfc))), 16 ether);
        assertEq(payments.balanceOf(alice, usdfcId()), 16 ether);
    }

    function testPriceHalvesOverTheFirstDecayInterval() public {
        startAtPar();
        fund(WHOLE_OF_16 + 1, 16 ether);
        vm.prank(alice);
        auction.accept(address(usdfc), 16 ether, uint128(WHOLE_OF_16 + 1));

        vm.roll(vm.getBlockNumber() + (1 << DECAY_LOG_INTERVAL));
        fund(WHOLE_OF_16 + 1, 16 ether);

        // the first decay interval exactly undoes the doubling the first sale produced
        vm.expectEmit(address(auction));
        emit Auction.Auctioned(address(usdfc), 16 ether, uint128(WHOLE_OF_16), uint128(WHOLE_OF_16 + 1));
        vm.prank(alice);
        auction.accept(address(usdfc), 16 ether, uint128(WHOLE_OF_16 + 1));
        assertEq(logPriceOf(address(usdfc)), int64(LOG_ONE));
    }

    function testSplittingAPurchaseCostsTheSame() public {
        startAtPar();
        fund(WHOLE_OF_16 * 2, 16 ether);

        vm.recordLogs();
        vm.prank(alice);
        auction.accept(address(usdfc), 8 ether, uint128(WHOLE_OF_16));
        vm.prank(alice);
        auction.accept(address(usdfc), 8 ether, uint128(WHOLE_OF_16));

        uint256 split;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == Auction.Auctioned.selector) {
                (, uint128 valuation,) = abi.decode(logs[i].data, (uint128, uint128, uint128));
                split += valuation;
            }
        }
        assertApproxEqAbs(split, WHOLE_OF_16, 2);
        assertEq(logPriceOf(address(usdfc)), int64(LOG_ONE));
    }

    function testOneWeiAcceptsCannotRatchet() public {
        startAtPar();
        fund(WHOLE_OF_16 + 1, 16 ether);
        vm.prank(alice);
        auction.accept(address(usdfc), 16 ether, uint128(WHOLE_OF_16 + 1));
        int64 before = logPriceOf(address(usdfc));

        for (uint256 i = 0; i < 64; i++) {
            fund(1 ether, 1);
            vm.prank(alice);
            auction.accept(address(usdfc), 1, 1 ether);
        }

        // the old rule multiplied the price by 4 per accept; impact is now proportional to quantity
        assertLt(logPriceOf(address(usdfc)) - before, int64(LOG_ONE / 1000));
    }

    function testPriceCannotBeZeroed() public {
        startAtPar();
        fund(WHOLE_OF_16 + 1, 16 ether);
        vm.prank(alice);
        auction.accept(address(usdfc), 16 ether, uint128(WHOLE_OF_16 + 1));

        fund(1 ether, 1);
        vm.prank(alice);
        auction.accept(address(usdfc), 1, 1 ether);

        fund(0, 100 ether);
        assertGt(valuationOf(100 ether), WHOLE_OF_16);
    }

    function testDustSaleCannotCheapenALaterLump() public {
        startAtPar();
        fund(1 ether, 0.65 ether);

        // 28 days of silence, which the quadratic decay turns into exactly 25 doublings
        vm.roll(vm.getBlockNumber() + (5 << DECAY_LOG_INTERVAL));
        uint256 dust = valuationOf(0.65 ether);
        assertEq(dust, 27947180765); // 2.8e-8 FIL for the whole pool
        vm.prank(alice);
        auction.accept(address(usdfc), 0.65 ether, uint128(dust + 1));
        assertEq(logPriceOf(address(usdfc)), int64(LOG_ONE - 25 * LOG_ONE));

        // the lump lands on the anchored curve
        fund(1 ether, 253 ether);
        uint256 lump = valuationOf(253 ether);
        assertEq(lump, 21755805334002); // 2.2e-5 FIL, 778x the dust sale

        // the quote follows the lot: 253/0.65 of the dust sale, doubled by the ratchet that sale paid
        assertApproxEqRel(lump, dust * 2 * 253 ether / 0.65 ether, 1e12);

        // and clearing it takes another doubling back, so the anchor is spent in one sale
        vm.prank(alice);
        auction.accept(address(usdfc), 253 ether, uint128(lump + 1));
        assertEq(logPriceOf(address(usdfc)), int64(2 * LOG_ONE - 25 * LOG_ONE));
    }

    function testBitePastTheBalanceAlwaysReverts() public {
        startAtPar();
        fund(type(uint128).max, 16 ether);

        // one wei over is still one doubling, so it prices normally and only the transfer objects
        vm.expectRevert(FilecoinPayV2.InsufficientBalance.selector);
        vm.prank(alice);
        auction.accept(address(usdfc), 16 ether + 1, uint128(WHOLE_OF_16 + 1));

        // 64 doublings stays in exp2's domain but quotes past what uint128 can ever pay
        vm.expectRevert(abi.encodeWithSelector(Auction.Insufficient.selector, 425808419131018319969043854928866432403));
        vm.prank(alice);
        auction.accept(address(usdfc), 64 * 16 ether, type(uint128).max);

        // past 127 doublings the quote leaves exp2's domain and underflows before the transfer
        vm.expectRevert(stdError.arithmeticError);
        vm.prank(alice);
        auction.accept(address(usdfc), 128 * 16 ether, type(uint128).max);
    }

    function testEmptyBiteIsHarmless() public {
        // no balance and no memory leaves no scale to price against
        vm.expectRevert(stdError.divisionError);
        auction.accept(address(token), 0, 1 ether);

        // otherwise it quotes nothing, and the strict check still charges the caller
        fund(1, 16 ether);
        vm.prank(alice);
        auction.accept(address(usdfc), 0, 1);
        assertEq(payments.balanceOf(alice, NATIVE_TOKEN), 0);
        assertEq(logPriceOf(address(usdfc)), int64(LOG_MAX));
    }

    /// @dev the auction's valuation of `bite`, read by offering nothing; reverts before touching state
    function valuationOf(uint128 bite) internal returns (uint256) {
        vm.prank(alice);
        try auction.accept(address(usdfc), bite, 0) {
            revert("expected Insufficient");
        } catch (bytes memory err) {
            assertEq(bytes4(err), Auction.Insufficient.selector);
            uint256 valuation;
            assembly {
                valuation := mload(add(err, 0x24))
            }
            return valuation;
        }
    }

    function poke(int64 logPrice, uint128 scale) internal {
        vm.store(
            address(auction),
            bytes32(uint256(uint160(address(usdfc))) << 96),
            bytes32(uint256(uint64(logPrice)) | (uint256(scale) << 64) | (uint256(block.number) << 192))
        );
    }

    /// decay floors `logPrice` at -LOG_BIAS, below which exp2 would read a wrapped operand
    function decayToFloor() internal {
        startAtPar();
        fund(WHOLE_OF_16 + 1, 16 ether);
        vm.prank(alice);
        auction.accept(address(usdfc), 16 ether, uint128(WHOLE_OF_16 + 1));
        // 81 doublings off one, so the floor is 16 short of what the decay asks for
        vm.roll(vm.getBlockNumber() + (9 << DECAY_LOG_INTERVAL));
    }

    function testFlooredPriceIsNeverFree() public {
        decayToFloor();
        fund(1, 16 ether);

        // 1e18 * 2^logPrice truncates to zero here, so the quote is zero but the sale is not free
        assertEq(valuationOf(16 ether), 0);
        vm.expectRevert(abi.encodeWithSelector(Auction.Insufficient.selector, 0));
        vm.prank(alice);
        auction.accept(address(usdfc), 16 ether, 0);

        vm.prank(alice);
        auction.accept(address(usdfc), 16 ether, 1);
        assertEq(logPriceOf(address(usdfc)), int64(-LOG_BIAS + LOG_ONE));
    }

    function testFlooredPriceRecoversOnPurchases() public {
        decayToFloor();

        // each clear is one doubling off the floor, so a quote reappears without any demand signal lost
        for (uint256 i = 0; i < 4; i++) {
            fund(1, 16 ether);
            vm.prank(alice);
            auction.accept(address(usdfc), 16 ether, 1);
        }
        assertEq(logPriceOf(address(usdfc)), int64(-LOG_BIAS + 4 * LOG_ONE));

        fund(0, 16 ether);
        assertEq(valuationOf(16 ether), 23);
    }

    /// the FIL supply is the binding ceiling now: exp2 reads 145 of its 191, and uint128 pays easily
    function testCappedPriceStaysInsideExp2Domain() public {
        fund(0, 1);
        poke(int64(LOG_MAX), 1);

        // one unit is the whole scale, so this is the full doubling above the ceiling
        uint256 valuation = valuationOf(1);
        assertEq(valuation, 1744111284760651038687752); // 2^80 / ln2: a thousand units outvalue half the supply
        assertLt(valuation, type(uint128).max);

        fund(valuation + 1, 0);
        vm.prank(alice);
        auction.accept(address(usdfc), 1, uint128(valuation + 1));
        assertEq(logPriceOf(address(usdfc)), int64(LOG_MAX));
    }

    /// @dev nothing lowers the stored lot: it is floored at `available`, which only a donation moves,
    /// and the decay term is the one input a griefer cannot buy
    function testGrieferCannotLowerTheLot() public {
        startAtPar();
        fund(WHOLE_OF_16 + 1, 16 ether);
        vm.prank(alice);
        auction.accept(address(usdfc), 16 ether, uint128(WHOLE_OF_16 + 1));
        assertEq(scaleOf(address(usdfc)), 16 ether);
        uint256 snap = vm.snapshotState();

        // left alone, one half-life halves the memory
        vm.roll(vm.getBlockNumber() + SCALE_HALF_LIFE);
        fund(1, 0);
        vm.prank(alice);
        auction.accept(address(usdfc), 0, 1);
        uint256 control = scaleOf(address(usdfc));
        assertEq(control, 8 ether);

        vm.revertToState(snap);

        // the cheapest attack is to compound that decay, one empty attoFIL accept per epoch
        fund(SCALE_HALF_LIFE, 0);
        for (uint256 i = 0; i < SCALE_HALF_LIFE; i++) {
            vm.roll(vm.getBlockNumber() + 1);
            vm.prank(alice);
            auction.accept(address(usdfc), 0, 1);
        }
        uint256 attacked = scaleOf(address(usdfc));

        // 1024 accepts land 5,197 wei above the control: exp2 rounds down, so compounding the
        // decay in steps loses less than applying it once, and the griefer pays to raise the lot
        assertGe(attacked, control);
        assertLt(attacked - control, 1e5);
    }

    function testGrieferRaisingTheLotCostsMoreThanItSaves() public {
        startAtPar();
        fund(2 ether, 1 ether);
        uint256 first = valuationOf(1 ether);
        vm.prank(alice);
        auction.accept(address(usdfc), 1 ether, uint128(first + 1));
        assertEq(scaleOf(address(usdfc)), 1 ether);

        // the first decay interval undoes the doubling that sale produced, so a unit is back to 1 attoFIL
        vm.roll(vm.getBlockNumber() + (1 << DECAY_LOG_INTERVAL));
        fund(0, 1 ether);
        uint256 unmanipulated = valuationOf(1 ether);
        assertEq(unmanipulated, 1442695040888963408); // 1 ether / ln2

        // the cheapest raise: donate, then commit the inflated balance with an empty accept
        fund(1, 15 ether);
        vm.prank(alice);
        auction.accept(address(usdfc), 0, 1);
        assertEq(scaleOf(address(usdfc)), 16 ether);

        // a 16x lot caps the saving at what convexity was worth, 1 - ln2 of the clear
        uint256 saved = unmanipulated - valuationOf(1 ether);
        assertEq(saved, 420717979298133336);

        // the donation is 15 ether at the auction's own unit price, and it is unwithdrawable:
        // forfeiting gifts the protocol 35 clears worth of saving, buying it back costs 51
        assertGt(15 ether, saved * 35);
        assertGt(valuationOf(16 ether) - unmanipulated, saved * 51);
    }
}
