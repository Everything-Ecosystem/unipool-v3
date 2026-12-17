// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC4626 } from "@openzeppelin-contracts-5/interfaces/IERC4626.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { console } from "forge-std/console.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { Action, Delegation, LiquidationResult, SwapParams, TickFill } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderLists, OrderListsLib } from "../utils/OrderLists.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import {
    BucketKey,
    UniPoolPairInvariantHandler,
    UniPoolPairStatefulInvariantsBase
} from "./UniPoolPairStatefulInvariants.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for UniPoolPairFillHarness;

struct DoorsDonation {
    bool isToken0;
    bool available;
    uint256 required;
    uint256 amount;
}

struct DoorsFillPlan {
    TickFill[] fills;
    uint256 found;
    uint256 wholeWalls;
    uint256 lastWall;
}

struct DoorsSupplyMark {
    uint128 fromRaw;
    uint128 fromShares;
    uint128 toRaw;
    uint128 toShares;
    uint128 supplyBalance;
    uint256 custody;
    bytes32 rest;
}

struct DoorsSupplyMove {
    bool isToken0;
    address from;
    address to;
    uint128 shares;
}

struct DoorsExit {
    IERC4626 satellite;
    MockERC20 token;
    address owner;
    address receiver;
    uint256 room;
    uint256 heldShares;
    uint256 heldAssets;
    uint256 supply;
}

abstract contract DoorsActions is UniPoolPairInvariantHandler {
    using FixedPointMathLib for uint256;
    using OrderListsLib for OrderLists;

    address public constant SATELLITE_PEER = address(0x5A7E11);
    uint128 internal constant DOORS_FILL_PROBE = 1e25;
    uint256 internal constant DOORS_WALLS_SCANNED = 16;
    uint160 internal constant DOORS_FIRST_COLLECTOR = 0xC011EC7000;

    UniPoolFactory internal _doorsFactory;
    IERC4626 internal _doorsSatellite0;
    IERC4626 internal _doorsSatellite1;
    uint256 internal _doorsSeenPriceScale;
    uint160 internal _doorsCollectors;

    uint256 public doorsDonationsCommitted;
    uint256 public doorsDonationsRefused;
    uint256 public doorsForcedRepegsCommitted;
    uint256 public doorsForcedRepegsSkipped;
    uint256 public doorsDriftSwaps;
    uint256 public doorsSwapsAfterADrift;
    uint256 public doorsOrganicRepegs;
    uint256 public doorsPriceScaleMoves;
    uint256 public doorsPriceScaleMovesElsewhere;
    uint256 public doorsGatedStepVirtualPrice;
    uint256 public doorsGatedStepXcpProfit;
    uint256 public doorsBatchFills;
    uint256 public doorsTicksFilled;
    uint256 public doorsBatchFillsRefused;
    uint256 public doorsSatelliteDeposits;
    uint256 public doorsSupplyTransfers;
    uint256 public doorsSupplyTransfersRefused;
    uint256 public doorsSatelliteRedeems;
    uint256 public doorsSatelliteWithdrawals;
    uint256 public doorsNonceInvalidations;
    uint256 public doorsInvalidatedDelegationsRefused;
    uint256 public doorsFreshDelegationsRun;
    uint256 public doorsCollectorRotations;
    uint256 public doorsRotationsThatPaidFees;

    function donateToTheRepeg(bool isToken0, uint256 modeSeed, uint256 waitSeed) external {
        _doorsEnter();
        if (waitSeed % 4 != 0) _doorsDrift(modeSeed % 2 == 0, modeSeed >> 16, waitSeed);
        bool settled = _doorsSettle();
        uint256 scaleBefore = _doorsNote();
        DoorsDonation memory donation = _doorsSizeDonation(isToken0, modeSeed);
        MockERC20 token = donation.isToken0 ? token0 : token1;
        token.mint(address(this), donation.amount);
        uint256 held = token.balanceOf(address(this));
        uint256 lpSupply = pairViews.getLPSupply();
        try pair.repegDonate(
            donation.isToken0 ? uint128(donation.amount) : 0, donation.isToken0 ? 0 : uint128(donation.amount)
        ) {
            assertEq(token.balanceOf(address(this)), held - donation.amount, "a donation pulled other than its amount");
            assertEq(pairViews.getLPSupply(), lpSupply, "a donation minted or burned LP");
            if (settled) _doorsAssertTheDonationCouldFund(donation);
            _doorsAssertStepTowardTheOracle(scaleBefore);
            _doorsAssertCheckpointIsTheCommittedSolve();
            _doorsAssertGatedStepKeptTheReservedProfit();
            doorsDonationsCommitted++;
        } catch (bytes memory err) {
            bytes4 refusal = _doorsRefusal(err, _doorsDonationRefusals(settled));
            assertEq(token.balanceOf(address(this)), held, "a refused donation kept funds");
            assertEq(_doorsPriceScale(), scaleBefore, "a refused donation moved the price scale");
            if (settled) _doorsAssertTheDonationCouldBeRefused(donation, refusal);
            doorsDonationsRefused++;
        }
        _doorsLeave();
    }

    function forceRepegAfterDrift(bool isToken0Out, uint256 driftSeed, uint256 waitSeed) external {
        _doorsEnter();
        _doorsDrift(isToken0Out, driftSeed, waitSeed);
        bool settled = _doorsSettle();
        uint256 scaleBefore = _doorsNote();
        (bool available, uint256 scaleCandidate, uint256 virtualPriceCandidate,,,,) = pairViews.previewRepeg();
        bytes32 untouched = _doorsUntouchedByARepeg();
        bool committed = _doorsFactory.forceRepeg(_doorsPairs())[0];
        if (settled) {
            assertEq(committed, available, "a forced repeg and its preview disagree on whether a step exists");
            assertEq(_doorsUntouchedByARepeg(), untouched, "a forced repeg moved a reserve, a ledger or the LP supply");
        }
        if (committed) {
            uint256 scale = _doorsAssertStepTowardTheOracle(scaleBefore);
            uint256 virtualPrice = _doorsAssertCheckpointIsTheCommittedSolve();
            if (settled) {
                assertEq(scale, scaleCandidate, "a forced repeg committed another scale than previewed");
                assertEq(virtualPrice, virtualPriceCandidate, "a forced repeg committed another virtual price");
            }
            doorsForcedRepegsCommitted++;
        } else {
            assertEq(_doorsPriceScale(), scaleBefore, "a forced repeg that committed nothing moved the price scale");
            doorsForcedRepegsSkipped++;
        }
        _doorsLeave();
    }

    function swapAfterDrift(bool isToken0Out, uint256 amountSeed, uint256 waitSeed) external {
        _doorsEnter();
        _doorsDrift(isToken0Out, amountSeed >> 16, waitSeed);
        _doorsSettle();
        (uint256 reserve0, uint256 reserve1) = pairViews.getReserves();
        uint256 reserveIn = isToken0Out ? reserve1 : reserve0;
        if (reserveIn < 1e12) return;
        if (_doorsSwap(isToken0Out, bound(amountSeed, reserveIn / 100_000, reserveIn / 100))) doorsSwapsAfterADrift++;
        _doorsLeave();
    }

    function fillSeveralTicks(bool isToken0Out, uint256 startSeed, uint256 countSeed, uint256 budgetSeed) external {
        _doorsEnter();
        DoorsFillPlan memory plan = _doorsFillPlan(isToken0Out, startSeed, bound(countSeed, 2, 4));
        if (plan.found < 2) {
            isToken0Out = !isToken0Out;
            plan = _doorsFillPlan(isToken0Out, startSeed, bound(countSeed, 2, 4));
        }
        if (plan.found < 2) return;
        uint256 budget =
            budgetSeed % 3 == 0 ? plan.wholeWalls + plan.lastWall / 2 : (plan.wholeWalls + plan.lastWall) * 101 / 100;
        _doorsFill(isToken0Out, plan.fills, budget);
        _doorsLeave();
    }

    function satelliteDeposit(bool isToken0, uint256 fromSeed, uint256 toSeed, uint256 amountSeed) external {
        _doorsEnter();
        IERC4626 satellite = doorsSatellite(isToken0);
        address depositor = doorsHolder(fromSeed);
        address receiver = doorsHolder(toSeed);
        uint256 room = satellite.maxDeposit(receiver);
        if (room < 1e12) return;
        uint256 assets = bound(amountSeed, 1e12, FixedPointMathLib.min(room, 100_000e18));
        MockERC20 token = isToken0 ? token0 : token1;
        token.mint(depositor, assets);
        vm.prank(depositor);
        token.approve(address(satellite), assets);
        uint256 held = satellite.balanceOf(receiver);
        vm.prank(depositor);
        uint256 shares = satellite.deposit(assets, receiver);
        assertEq(satellite.balanceOf(receiver), held + shares, "a satellite deposit credited other than its shares");
        doorsSatelliteDeposits++;
        _doorsLeave();
    }

    function satelliteTransfer(bool isToken0, uint256 fromSeed, uint256 toSeed, uint256 amountSeed) external {
        _doorsEnter();
        IERC4626 satellite = doorsSatellite(isToken0);
        DoorsSupplyMove memory move;
        {
            bool found;
            (found, move.from) = _doorsHolderWithShares(satellite, fromSeed);
            if (!found) return;
        }
        move.isToken0 = isToken0;
        move.to = _doorsOtherHolder(move.from, toSeed);
        {
            uint256 held = satellite.balanceOf(move.from);
            move.shares = uint128(amountSeed % 4 == 0 ? held : bound(amountSeed, 1, held));
        }
        DoorsSupplyMark memory mark = _doorsSupplyMark(move);
        (bool twoStep, DoorsSupplyMark memory exitThenDeposit) = _doorsExitThenDeposit(move);
        (bool ok,) = _doorsSupplyTransfer(satellite, move, (amountSeed >> 8) % 2 != 0);
        assertEq(ok, twoStep, "a supply transfer admitted other than its sender's exit then its recipient's deposit");
        if (ok) {
            _doorsAssertSupplyMoved(move, exitThenDeposit);
            doorsSupplyTransfers++;
        } else {
            _doorsAssertSupplyTransferRefused(move, mark);
            doorsSupplyTransfersRefused++;
        }
        _doorsLeave();
    }

    function _doorsSupplyTransfer(IERC4626 satellite, DoorsSupplyMove memory move, bool viaAllowance)
        internal
        returns (bool ok_, bytes memory err_)
    {
        if (!viaAllowance) {
            vm.prank(move.from);
            (ok_, err_) = address(satellite).call(abi.encodeCall(IERC20.transfer, (move.to, move.shares)));
            return (ok_, err_);
        }
        address spender = _doorsThirdHolder(move.from, move.to);
        vm.prank(move.from);
        satellite.approve(spender, move.shares);
        vm.prank(spender);
        (ok_, err_) = address(satellite).call(abi.encodeCall(IERC20.transferFrom, (move.from, move.to, move.shares)));
        if (!ok_) {
            vm.prank(move.from);
            satellite.approve(spender, 0);
        }
    }

    function satelliteRedeem(bool isToken0, uint256 ownerSeed, uint256 toSeed, uint256 shareSeed) external {
        _doorsEnter();
        (bool found, DoorsExit memory exit) = _doorsExit(isToken0, ownerSeed, toSeed, true);
        if (!found) return;
        uint256 shares = shareSeed % 4 == 0 ? exit.room : bound(shareSeed, 1, exit.room);
        vm.prank(_doorsExitCaller(exit, shares, shareSeed >> 8));
        uint256 assets = exit.satellite.redeem(shares, exit.receiver, exit.owner);
        _doorsAssertExit(exit, shares, assets);
        doorsSatelliteRedeems++;
        _doorsLeave();
    }

    function satelliteWithdraw(bool isToken0, uint256 ownerSeed, uint256 toSeed, uint256 amountSeed) external {
        _doorsEnter();
        (bool found, DoorsExit memory exit) = _doorsExit(isToken0, ownerSeed, toSeed, false);
        if (!found) return;
        uint256 assets = amountSeed % 4 == 0 ? exit.room : bound(amountSeed, 1, exit.room);
        vm.prank(_doorsExitCaller(exit, exit.satellite.previewWithdraw(assets), amountSeed >> 8));
        uint256 shares = exit.satellite.withdraw(assets, exit.receiver, exit.owner);
        _doorsAssertExit(exit, shares, assets);
        doorsSatelliteWithdrawals++;
        _doorsLeave();
    }

    function invalidateDelegateNonces(uint256 seed) external {
        _doorsEnter();
        uint256 first = intentNonce;
        uint256 count = bound(seed, 1, 4);
        intentNonce = first + count + 1;
        _doorsInvalidate(first, count);
        Delegation memory delegation = Delegation({
            actions: _doorsOrderReturn(),
            executor: address(this),
            nonce: first + (seed >> 8) % count,
            deadline: uint40(vm.getBlockTimestamp()),
            reusable: (seed >> 16) % 2 == 0
        });
        _doorsAssertRefusedOnItsNonce(delegation);
        delegation.nonce = first + count;
        _doorsRunOnAFreshNonce(delegation);
        _doorsLeave();
    }

    function rotateFeeCollector() external {
        _doorsEnter();
        bool settled = _doorsSettle();
        address previous = pairViews.getFeeCollector();
        address next = address(DOORS_FIRST_COLLECTOR + ++_doorsCollectors);
        uint256 pending0 = pairViews.getRealizedFeeReserve(true);
        uint256 pending1 = pairViews.getRealizedFeeReserve(false);
        bytes32 previousHeld = keccak256(abi.encode(token0.balanceOf(previous), token1.balanceOf(previous)));
        _doorsFactory.setFeeCollector(next, _doorsPairs());
        assertEq(pairViews.getFeeCollector(), next, "the pair did not take the new fee collector");
        pairViews.distributeProtocolFees();
        assertEq(
            keccak256(abi.encode(token0.balanceOf(previous), token1.balanceOf(previous))),
            previousHeld,
            "a distribution after the rotation paid the previous collector"
        );
        if (settled) {
            assertEq(
                token0.balanceOf(next), pending0, "the new collector did not get the token0 fees accrued before it"
            );
            assertEq(
                token1.balanceOf(next), pending1, "the new collector did not get the token1 fees accrued before it"
            );
        }
        assertEq(
            pairViews.getRealizedFeeReserve(true) + pairViews.getRealizedFeeReserve(false),
            0,
            "a distribution left realized fees in the pair"
        );
        doorsCollectorRotations++;
        if (token0.balanceOf(next) + token1.balanceOf(next) != 0) doorsRotationsThatPaidFees++;
        _doorsLeave();
    }

    function doorsSatellite(bool isToken0) public view returns (IERC4626 satellite_) {
        satellite_ = isToken0 ? _doorsSatellite0 : _doorsSatellite1;
    }

    function doorsHolder(uint256 seed) public view returns (address holder_) {
        uint256 index = seed % 3;
        holder_ = index == 0 ? address(this) : index == 1 ? delegateOwner : SATELLITE_PEER;
    }

    function _initDoors(UniPoolFactory factory) internal {
        _doorsFactory = factory;
        (address satellite0, address satellite1) = pairViews.getSupplyTokens();
        (_doorsSatellite0, _doorsSatellite1) = (IERC4626(satellite0), IERC4626(satellite1));
        _doorsSeenPriceScale = _doorsPriceScale();
    }

    function _doorsEnter() internal {
        uint256 priceScale = _doorsPriceScale();
        if (priceScale != _doorsSeenPriceScale) doorsPriceScaleMovesElsewhere++;
        _doorsSeenPriceScale = priceScale;
    }

    function _doorsNote() internal returns (uint256 priceScale_) {
        priceScale_ = _doorsPriceScale();
        if (priceScale_ != _doorsSeenPriceScale) doorsPriceScaleMoves++;
        _doorsSeenPriceScale = priceScale_;
    }

    function _doorsLeave() internal {
        _doorsNote();
        _snap();
    }

    function _doorsDrift(bool isToken0Out, uint256 driftSeed, uint256 waitSeed) internal {
        (, uint256 heldSpot,,,) = pairViews.getOracleState();
        (, uint64 step,) = pairViews.getRepegParams();
        uint256 scale = _doorsPriceScale();
        if (heldSpot.dist(scale) * WAD <= 2 * uint256(step) * scale) {
            (uint256 reserve0, uint256 reserve1) = pairViews.getReserves();
            uint256 reserveIn = isToken0Out ? reserve1 : reserve0;
            if (reserveIn >= 1e12 && _doorsSwap(isToken0Out, bound(driftSeed, reserveIn / 12, reserveIn / 5))) {
                doorsDriftSwaps++;
            }
        }
        vm.warp(vm.getBlockTimestamp() + bound(waitSeed, 10 minutes, 6 hours));
    }

    function _doorsSwap(bool isToken0Out, uint256 amountIn) internal returns (bool swapped_) {
        uint256 scaleBefore = _doorsNote();
        (isToken0Out ? token1 : token0).mint(address(this), amountIn);
        try pair.swap(
            SwapParams({
                amountIn: uint128(amountIn), amountOut: 0, isToken0Out: isToken0Out, to: address(this), callBackData: ""
            })
        ) {
            swapped_ = true;
        } catch (bytes memory err) {
            _doorsRefusal(err, _doorsSwapRefusals());
        }
        if (_doorsNote() == scaleBefore) return swapped_;
        _doorsAssertStepTowardTheOracle(scaleBefore);
        _doorsAssertCheckpointIsTheCommittedSolve();
        _doorsAssertGatedStepKeptTheReservedProfit();
        doorsOrganicRepegs++;
    }

    function _doorsSwapRefusals() internal pure returns (bytes4[] memory admitted_) {
        admitted_ = new bytes4[](1);
        admitted_[0] = IUniPoolPairCore.UniPoolPairExcessiveSpread.selector;
    }

    function _doorsSettle() internal returns (bool settled_) {
        pairViews.liquidate(25);
        LiquidationResult memory rest = pairViews.liquidate(1);
        settled_ = rest.liquidatedTicks0 + rest.liquidatedTicks1 == 0 && !rest.parked0 && !rest.parked1;
    }

    function _doorsSizeDonation(bool isToken0, uint256 modeSeed)
        internal
        view
        returns (DoorsDonation memory donation_)
    {
        (bool available,,,,, uint256 required0, uint256 required1) = pairViews.previewRepeg();
        if (available && (isToken0 ? required0 : required1) == type(uint128).max) isToken0 = !isToken0;
        (uint256 reserve0, uint256 reserve1) = pairViews.getReserves();
        uint256 cap = (isToken0 ? reserve0 : reserve1) / 4;
        uint256 required = isToken0 ? required0 : required1;
        donation_ = DoorsDonation({ isToken0: isToken0, available: available, required: required, amount: 0 });
        if (!available || required == type(uint128).max) {
            donation_.amount = bound(modeSeed >> 2, 1, cap);
        } else if (required > cap || (modeSeed % 3 == 0 && required > 1)) {
            donation_.amount = required - 1;
        } else if (modeSeed % 3 == 1) {
            donation_.amount = required + bound(modeSeed >> 2, 1, cap);
        } else {
            donation_.amount = FixedPointMathLib.max(required, 1);
        }
    }

    function _doorsAssertTheDonationCouldFund(DoorsDonation memory donation) internal pure {
        assertTrue(donation.available, "a donation committed a step its preview reported unavailable");
        if (donation.required != type(uint128).max) {
            assertGe(donation.amount, donation.required, "a donation under the previewed minimum committed");
        }
    }

    function _doorsAssertTheDonationCouldBeRefused(DoorsDonation memory donation, bytes4 refusal) internal pure {
        if (!donation.available) {
            assertEq(
                refusal,
                IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector,
                "a donation with no step to fund was refused with another error"
            );
        } else if (donation.required != 0 && donation.required != type(uint128).max) {
            assertTrue(donation.amount != donation.required, "the previewed minimum did not fund the step");
        } else if (donation.required == 0) {
            assertEq(
                refusal,
                IUniPoolPairCore.UniPoolPairExcessiveSpread.selector,
                "a donation to a step the gate already admits was refused by the gate"
            );
        }
    }

    function _doorsDonationRefusals(bool settled) internal pure returns (bytes4[] memory admitted_) {
        admitted_ = new bytes4[](settled ? 2 : 3);
        admitted_[0] = IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector;
        admitted_[1] = IUniPoolPairCore.UniPoolPairExcessiveSpread.selector;
        if (!settled) admitted_[2] = IUniPoolPairCore.UniPoolPairLiquidationParked.selector;
    }

    function _doorsAssertStepTowardTheOracle(uint256 scaleBefore) internal view returns (uint256 scale_) {
        scale_ = _doorsPriceScale();
        (uint256 oracle,,,,) = pairViews.getOracleState();
        assertTrue(scale_ != scaleBefore, "a committed repeg left the price scale where it was");
        if (scale_ > scaleBefore) assertLe(scale_, oracle, "a repeg step passed the oracle on its way up");
        else assertGe(scale_, oracle, "a repeg step passed the oracle on its way down");
    }

    function _doorsAssertCheckpointIsTheCommittedSolve() internal view returns (uint256 virtualPrice_) {
        (uint256 checkpoint, uint256 solved, uint256 scale) = _doorsCommittedSolve();
        assertEq(checkpoint, solved, "a committed repeg did not checkpoint the invariant of its reserves at its scale");
        (,,,, virtualPrice_) = pairViews.getOracleState();
        assertEq(
            virtualPrice_,
            WAD * CryptoSwapMath._getXcp(solved, scale) / pairViews.getLPSupply(),
            "a committed repeg did not book the virtual price of its invariant"
        );
    }

    function _doorsCommittedSolve() internal view returns (uint256 checkpoint_, uint256 solved_, uint256 scale_) {
        uint64 ann;
        uint64 gamma;
        uint64 precision0;
        uint64 precision1;
        (ann, gamma, scale_, checkpoint_, precision0, precision1) = pairViews.getCurveParams();
        (uint256 reserve0, uint256 reserve1) = pairViews.getReserves();
        solved_ =
            CryptoSwapMath._getD(ann, gamma, reserve0 * precision0, (reserve1 * precision1).fullMulDiv(scale_, WAD));
    }

    function _doorsAssertGatedStepKeptTheReservedProfit() internal {
        (,,, uint256 xcpProfit, uint256 virtualPrice) = pairViews.getOracleState();
        assertGt(virtualPrice, WAD, "a gated repeg committed at or under break-even");
        assertGt(
            virtualPrice, FixedPointMathLib.sqrt(xcpProfit * WAD), "a gated repeg spent into the reserved LP profit"
        );
        (doorsGatedStepVirtualPrice, doorsGatedStepXcpProfit) = (virtualPrice, xcpProfit);
    }

    function _doorsUntouchedByARepeg() internal view returns (bytes32 state_) {
        (uint256 reserve0, uint256 reserve1) = pairViews.getReserves();
        state_ = keccak256(
            abi.encode(
                reserve0,
                reserve1,
                pair.ledger0(),
                pair.ledger1(),
                token0.balanceOf(address(pair)),
                token1.balanceOf(address(pair)),
                pairViews.getLPSupply()
            )
        );
    }

    function _doorsFillPlan(bool isToken0Out, uint256 startSeed, uint256 wanted)
        internal
        view
        returns (DoorsFillPlan memory plan_)
    {
        uint256 count = buckets.length;
        TickFill[] memory fills = new TickFill[](wanted);
        for (uint256 i; i < count && i < DOORS_WALLS_SCANNED && plan_.found < wanted; ++i) {
            BucketKey memory key = buckets[(startSeed % count + i) % count];
            if (key.inputIsToken0 != isToken0Out || _doorsPlanned(fills, plan_.found, key.tick)) continue;
            (bool fillable, uint256 gross) = _doorsQuoteWall(isToken0Out, key.tick);
            if (!fillable) continue;
            fills[plan_.found++].tick = key.tick;
            plan_.wholeWalls += plan_.lastWall;
            plan_.lastWall = gross;
        }
        plan_.fills = new TickFill[](plan_.found);
        for (uint256 i; i < plan_.found; ++i) {
            plan_.fills[i] = fills[i];
        }
    }

    function _doorsPlanned(TickFill[] memory fills, uint256 found, int24 tick) internal pure returns (bool planned_) {
        for (uint256 i; i < found; ++i) {
            if (fills[i].tick == tick) return true;
        }
    }

    function _doorsQuoteWall(bool isToken0Out, int24 tick) internal view returns (bool fillable_, uint256 gross_) {
        try pairViews.quoteFillTick(isToken0Out, tick, DOORS_FILL_PROBE) returns (uint128, uint128 used) {
            (fillable_, gross_) = (true, used);
        } catch (bytes memory err) {
            _doorsRefusal(err, _doorsFillRefusals());
        }
    }

    function _doorsFill(bool isToken0Out, TickFill[] memory fills, uint256 budget) internal {
        MockERC20 tokenIn = isToken0Out ? token1 : token0;
        MockERC20 tokenOut = isToken0Out ? token0 : token1;
        tokenIn.mint(address(this), budget);
        uint256 heldIn = tokenIn.balanceOf(address(this));
        uint256 heldOut = tokenOut.balanceOf(address(this));
        try pair.fillTicks(isToken0Out, uint128(budget), fills, address(this)) returns (uint256 out, uint128 used) {
            assertLe(used, budget, "a batch of fills pulled more than its budget");
            assertEq(tokenIn.balanceOf(address(this)), heldIn - used, "a batch of fills pulled other than it reports");
            assertEq(tokenOut.balanceOf(address(this)), heldOut + out, "a batch of fills paid other than it reports");
            doorsBatchFills++;
            doorsTicksFilled += fills.length;
        } catch (bytes memory err) {
            _doorsRefusal(err, _doorsFillRefusals());
            doorsBatchFillsRefused++;
        }
    }

    function _doorsFillRefusals() internal pure returns (bytes4[] memory admitted_) {
        admitted_ = new bytes4[](2);
        admitted_[0] = IUniPoolPairCore.UniPoolPairInsufficientOutput.selector;
        admitted_[1] = IUniPoolPairCore.UniPoolPairExcessiveSpread.selector;
    }

    function _doorsHolderWithShares(IERC4626 satellite, uint256 seed)
        internal
        view
        returns (bool found_, address holder_)
    {
        for (uint256 i; i < 3; ++i) {
            holder_ = doorsHolder(seed % 3 + i);
            if (satellite.balanceOf(holder_) != 0) return (true, holder_);
        }
    }

    function _doorsOtherHolder(address holder, uint256 seed) internal view returns (address other_) {
        uint256 index = holder == address(this) ? 0 : holder == delegateOwner ? 1 : 2;
        other_ = doorsHolder(index + 1 + seed % 2);
    }

    function _doorsThirdHolder(address from, address to) internal view returns (address third_) {
        for (uint256 i; i < 3; ++i) {
            third_ = doorsHolder(i);
            if (third_ != from && third_ != to) return third_;
        }
    }

    function _doorsSupplyMark(DoorsSupplyMove memory move) internal view returns (DoorsSupplyMark memory mark_) {
        (mark_.fromRaw, mark_.fromShares,) = pairViews.getSupplyPosition(move.from, move.isToken0);
        (mark_.toRaw, mark_.toShares,) = pairViews.getSupplyPosition(move.to, move.isToken0);
        mark_.supplyBalance = (move.isToken0 ? pair.ledger0() : pair.ledger1()).supplyBalance;
        mark_.custody = (move.isToken0 ? token0 : token1).balanceOf(address(pair));
        mark_.rest = _doorsLedgerPastASupplyMove(move.isToken0, _doorsThirdHolder(move.from, move.to));
    }

    function _doorsExitThenDeposit(DoorsSupplyMove memory move)
        internal
        returns (bool ok_, DoorsSupplyMark memory after_)
    {
        uint256 snap = vm.snapshotState();
        vm.prank(move.from);
        (ok_,) =
            address(pair).call(abi.encodeCall(IUniPoolPairCore.unlendShares, (move.isToken0, move.shares, move.from)));
        if (ok_) {
            MockERC20 token = move.isToken0 ? token0 : token1;
            token.mint(move.from, 1);
            vm.prank(move.from);
            token.approve(address(pair), type(uint256).max);
            vm.prank(move.from);
            (ok_,) =
                address(pair).call(abi.encodeCall(IUniPoolPairCore.lendShares, (move.isToken0, move.shares, move.to)));
        }
        if (ok_) after_ = _doorsSupplyMark(move);
        vm.revertToState(snap);
    }

    function _doorsLedgerPastASupplyMove(bool isToken0, address third) internal view returns (bytes32 state_) {
        (uint128 thirdRaw, uint128 thirdShares,) = pairViews.getSupplyPosition(third, isToken0);
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        Ledger memory moved = isToken0 ? l0 : l1;
        moved.supplyBalance = 0;
        state_ = keccak256(
            abi.encode(
                thirdRaw,
                thirdShares,
                l0,
                l1,
                pairViews.getSupplyPositionShares(isToken0),
                pairViews.getSurplusAdvance(isToken0),
                (isToken0 ? token1 : token0).balanceOf(address(pair))
            )
        );
    }

    function _doorsAssertSupplyMoved(DoorsSupplyMove memory move, DoorsSupplyMark memory twoStep) internal view {
        DoorsSupplyMark memory moved = _doorsSupplyMark(move);
        assertEq(moved.fromRaw, twoStep.fromRaw, "a supply transfer left the sender other than its exit leaves");
        assertEq(moved.fromShares, twoStep.fromShares, "a supply transfer debited other than its shares");
        assertEq(moved.toShares, twoStep.toShares, "a supply transfer credited other than its shares");
        assertGe(moved.toRaw, twoStep.toRaw, "a supply transfer credited less than the recipient's deposit books");
        assertLe(moved.toRaw, twoStep.toRaw + 1, "a supply transfer credited more than the recipient's deposit books");
        assertGe(moved.supplyBalance, twoStep.supplyBalance, "a supply transfer booked less than the deposit books");
        assertLe(moved.supplyBalance, twoStep.supplyBalance + 1, "a supply transfer booked more than the deposit books");
        assertLe(moved.custody, twoStep.custody, "a supply transfer added custody");
        assertGe(moved.custody + 1, twoStep.custody, "a supply transfer moved custody");
        assertEq(
            moved.rest,
            twoStep.rest,
            "a supply transfer left a ledger or a third holder other than its exit then deposit"
        );
    }

    function _doorsAssertSupplyTransferRefused(DoorsSupplyMove memory move, DoorsSupplyMark memory mark) internal view {
        DoorsSupplyMark memory refused = _doorsSupplyMark(move);
        assertEq(refused.fromRaw, mark.fromRaw, "a refused supply transfer moved the sender's principal");
        assertEq(refused.fromShares, mark.fromShares, "a refused supply transfer moved the sender's shares");
        assertEq(refused.toRaw, mark.toRaw, "a refused supply transfer moved the recipient's principal");
        assertEq(refused.toShares, mark.toShares, "a refused supply transfer moved the recipient's shares");
        assertEq(refused.supplyBalance, mark.supplyBalance, "a refused supply transfer moved the side's principal");
        assertEq(refused.custody, mark.custody, "a refused supply transfer moved custody");
        assertEq(refused.rest, mark.rest, "a refused supply transfer touched the pair");
    }

    function _doorsExit(bool isToken0, uint256 ownerSeed, uint256 toSeed, bool inShares)
        internal
        view
        returns (bool found_, DoorsExit memory exit_)
    {
        exit_.satellite = doorsSatellite(isToken0);
        exit_.token = isToken0 ? token0 : token1;
        (found_, exit_.owner) = _doorsHolderWithShares(exit_.satellite, ownerSeed);
        if (!found_) return (false, exit_);
        exit_.room = inShares ? exit_.satellite.maxRedeem(exit_.owner) : exit_.satellite.maxWithdraw(exit_.owner);
        if (exit_.room == 0) return (false, exit_);
        exit_.receiver = doorsHolder(toSeed);
        exit_.heldShares = exit_.satellite.balanceOf(exit_.owner);
        exit_.heldAssets = exit_.token.balanceOf(exit_.receiver);
        exit_.supply = exit_.satellite.totalSupply();
    }

    function _doorsExitCaller(DoorsExit memory exit, uint256 shares, uint256 seed) internal returns (address caller_) {
        if (seed % 2 == 0) return exit.owner;
        caller_ = _doorsOtherHolder(exit.owner, seed >> 1);
        vm.prank(exit.owner);
        exit.satellite.approve(caller_, shares);
    }

    function _doorsAssertExit(DoorsExit memory exit, uint256 shares, uint256 assets) internal view {
        assertEq(
            exit.satellite.balanceOf(exit.owner),
            exit.heldShares - shares,
            "a satellite exit burned other than its shares"
        );
        assertEq(exit.satellite.totalSupply(), exit.supply - shares, "a satellite exit left its shares in the supply");
        assertEq(
            exit.token.balanceOf(exit.receiver), exit.heldAssets + assets, "a satellite exit paid other than its assets"
        );
    }

    function _doorsInvalidate(uint256 first, uint256 count) internal {
        uint256 word = first >> 8;
        uint256 mask;
        for (uint256 nonce = first; nonce < first + count; ++nonce) {
            if (nonce >> 8 != word) {
                _doorsInvalidateWord(word, mask);
                (word, mask) = (nonce >> 8, 0);
            }
            mask |= 1 << (nonce & 0xff);
        }
        _doorsInvalidateWord(word, mask);
    }

    function _doorsInvalidateWord(uint256 word, uint256 mask) internal {
        uint256 bitmap = pairViews.getNonceBitmap(delegateOwner, word);
        vm.prank(delegateOwner);
        pair.invalidateNonces(word, mask);
        assertEq(
            pairViews.getNonceBitmap(delegateOwner, word), bitmap | mask, "invalidated nonces are not set in the bitmap"
        );
        doorsNonceInvalidations++;
    }

    function _doorsOrderReturn() internal view returns (Action[] memory actions_) {
        if (orderLists.count(delegateOwner) == 0) return actions_;
        actions_ = new Action[](1);
        actions_[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.TRANSFER_ORDER),
            data: abi.encode(orderLists.at(delegateOwner, 0), address(this), bytes(""))
        });
    }

    function _doorsAssertRefusedOnItsNonce(Delegation memory delegation) internal {
        bytes4 refusal;
        try pair.executeFor(
            delegateOwner,
            delegation,
            _signDelegation(pairViews.hashDelegation(delegateOwner, delegation)),
            LoanBook.batchesFor(address(pair), delegation)
        ) { }
        catch (bytes memory err) {
            refusal = bytes4(err);
        }
        assertEq(
            refusal,
            IUniPoolPairCore.UniPoolPairInvalidNonce.selector,
            "a delegation on an invalidated nonce was not refused for its nonce"
        );
        doorsInvalidatedDelegationsRefused++;
    }

    function _doorsRunOnAFreshNonce(Delegation memory delegation) internal {
        pair.executeFor(delegateOwner, delegation, _signDelegation(pairViews.hashDelegation(delegateOwner, delegation)));
        if (delegation.actions.length != 0) {
            (uint256 orderId,,) = abi.decode(delegation.actions[0].data, (uint256, address, bytes));
            orderLists.sync(pairViews, delegateOwner, orderId);
        }
        assertEq(
            pairViews.getNonceBitmap(delegateOwner, delegation.nonce >> 8) & (1 << (delegation.nonce & 0xff)) != 0,
            !delegation.reusable,
            "a fresh nonce was not consumed by a one-shot delegation alone"
        );
        doorsFreshDelegationsRun++;
    }

    function _doorsPairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = pairViews;
    }

    function _doorsPriceScale() internal view returns (uint256 priceScale_) {
        (,, priceScale_,,,) = pairViews.getCurveParams();
    }

    function _doorsRefusal(bytes memory err, bytes4[] memory admitted) internal pure returns (bytes4 refusal_) {
        refusal_ = bytes4(err);
        for (uint256 i; i < admitted.length; ++i) {
            if (err.length >= 4 && refusal_ == admitted[i]) return refusal_;
        }
        assembly ("memory-safe") {
            revert(add(err, 0x20), mload(err))
        }
    }
}

contract DoorsHandler is DoorsActions {
    constructor(UniPoolPairFillHarness harness, MockERC20 mockToken0, MockERC20 mockToken1, UniPoolFactory factory)
        UniPoolPairInvariantHandler(harness, mockToken0, mockToken1)
    {
        _initDoors(factory);
    }
}

contract UniPoolPairStatefulDoorsTest is UniPoolPairStatefulInvariantsBase {
    DoorsHandler internal _doors;

    function test_forceRepeg_commitsTheStepOnceTheOracleCaughtUp() public {
        _doors.forceRepegAfterDrift(true, 200_000e18, 1 hours);

        assertEq(_doors.doorsForcedRepegsCommitted(), 1, "the forced repeg committed no step");
        assertEq(_doors.doorsPriceScaleMoves(), 1, "the price scale did not move");
        _assertEveryIdentityAcrossTheDoors();
    }

    function test_repegDonate_fundsTheStepAfterADrift() public {
        _doors.donateToTheRepeg(true, 0, 1 hours + 1);

        assertEq(_doors.doorsDonationsCommitted(), 1, "the donation committed no step");
        assertEq(_doors.doorsPriceScaleMoves(), 1, "the price scale did not move");
        _assertEveryIdentityAcrossTheDoors();
    }

    function test_fillTicks_fillsSeveralRestingTicksInOneCall() public {
        _doors.placeLimitOrder(true, false, 2, 40_000e18);
        _doors.placeLimitOrder(true, false, 3, 40_000e18);
        _doors.placeLimitOrder(true, true, 4, 40_000e18);
        _doors.fillSeveralTicks(true, 0, 3, 1);

        assertEq(_doors.doorsBatchFills(), 1, "the batch fill did not run");
        assertGe(_doors.doorsTicksFilled(), 2, "the batch fill took fewer than two ticks");
        _assertEveryIdentityAcrossTheDoors();
    }

    function test_supplySatellites_depositTransferRedeemAndWithdrawThroughThePairsDoors() public {
        _doors.satelliteDeposit(true, 0, 1, 50_000e18);
        _doors.satelliteDeposit(false, 1, 2, 50_000e18);
        _doors.satelliteTransfer(true, 1, 2, 5);
        _doors.satelliteTransfer(false, 2, 0, 1 << 8 | 4);
        _doors.satelliteRedeem(true, 2, 0, 5);
        _doors.satelliteWithdraw(false, 0, 1, 5);

        assertEq(_doors.doorsSatelliteDeposits(), 2, "a satellite deposit did not run");
        assertEq(_doors.doorsSupplyTransfers(), 2, "a supply transfer did not run");
        assertEq(_doors.doorsSatelliteRedeems(), 1, "the redeem did not run");
        assertEq(_doors.doorsSatelliteWithdrawals(), 1, "the withdrawal did not run");
        _assertEveryIdentityAcrossTheDoors();
    }

    function test_invalidateNonces_refusesADelegationOnAnInvalidatedNonceAndRunsAFreshOne() public {
        _doors.placeLimitOrder(true, false, 5, 40_000e18);
        _doors.transferOrderToDelegate(0);
        _doors.invalidateDelegateNonces(2);

        assertEq(_doors.doorsNonceInvalidations(), 1, "no nonce was invalidated");
        assertEq(_doors.doorsInvalidatedDelegationsRefused(), 1, "the delegation on an invalidated nonce ran");
        assertEq(_doors.doorsFreshDelegationsRun(), 1, "the delegation on a fresh nonce did not run");
        _assertEveryIdentityAcrossTheDoors();
    }

    function test_setFeeCollector_theNewCollectorIsPaidTheFeesAccruedBeforeIt() public {
        _doors.swapExactIn(true, 100_000e18);
        _doors.swapExactIn(false, 200_000e18);
        _doors.rotateFeeCollector();

        assertEq(_doors.doorsCollectorRotations(), 1, "the collector was not rotated");
        assertEq(_doors.doorsRotationsThatPaidFees(), 1, "the rotation paid the new collector nothing");
        _assertEveryIdentityAcrossTheDoors();
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 64
    function invariant_everyIdentityHoldsAcrossTheDoors() public view {
        _assertEveryIdentityAcrossTheDoors();
    }

    function afterInvariant() external view virtual override {
        console.log("donations committed / refused:", _doors.doorsDonationsCommitted(), _doors.doorsDonationsRefused());
        console.log(
            "forced repegs committed / skipped:", _doors.doorsForcedRepegsCommitted(), _doors.doorsForcedRepegsSkipped()
        );
        console.log(
            "drift swaps / swaps after a drift / organic repegs:",
            _doors.doorsDriftSwaps(),
            _doors.doorsSwapsAfterADrift(),
            _doors.doorsOrganicRepegs()
        );
        console.log(
            "price-scale moves in a door / elsewhere:",
            _doors.doorsPriceScaleMoves(),
            _doors.doorsPriceScaleMovesElsewhere()
        );
        console.log(
            "batch fills / ticks filled / refused:",
            _doors.doorsBatchFills(),
            _doors.doorsTicksFilled(),
            _doors.doorsBatchFillsRefused()
        );
        console.log(
            "satellite deposits / supply transfers / refused:",
            _doors.doorsSatelliteDeposits(),
            _doors.doorsSupplyTransfers(),
            _doors.doorsSupplyTransfersRefused()
        );
        console.log(
            "satellite redeems / withdrawals:", _doors.doorsSatelliteRedeems(), _doors.doorsSatelliteWithdrawals()
        );
        console.log(
            "nonce invalidations / delegations refused / fresh ones run:",
            _doors.doorsNonceInvalidations(),
            _doors.doorsInvalidatedDelegationsRefused(),
            _doors.doorsFreshDelegationsRun()
        );
        console.log(
            "collector rotations / that paid fees:",
            _doors.doorsCollectorRotations(),
            _doors.doorsRotationsThatPaidFees()
        );
    }

    function _newHandler() internal override returns (UniPoolPairInvariantHandler handler_) {
        _doors = new DoorsHandler(pair, token0, token1, factory);
        factory.grantRole(factory.CONFIGURATOR_ROLE(), address(_doors));
        handler_ = _doors;
    }

    function _handlerSelectors() internal view override returns (bytes4[] memory selectors_) {
        bytes4[] memory inherited = super._handlerSelectors();
        bytes4[] memory doors = _doorSelectors();
        selectors_ = new bytes4[](inherited.length + doors.length);
        for (uint256 i; i < inherited.length; ++i) {
            selectors_[i] = inherited[i];
        }
        for (uint256 i; i < doors.length; ++i) {
            selectors_[inherited.length + i] = doors[i];
        }
    }

    function _doorSelectors() internal pure returns (bytes4[] memory selectors_) {
        selectors_ = new bytes4[](19);
        selectors_[0] = DoorsActions.donateToTheRepeg.selector;
        selectors_[1] = DoorsActions.donateToTheRepeg.selector;
        selectors_[2] = DoorsActions.forceRepegAfterDrift.selector;
        selectors_[3] = DoorsActions.forceRepegAfterDrift.selector;
        selectors_[4] = DoorsActions.swapAfterDrift.selector;
        selectors_[5] = DoorsActions.fillSeveralTicks.selector;
        selectors_[6] = DoorsActions.fillSeveralTicks.selector;
        selectors_[7] = DoorsActions.fillSeveralTicks.selector;
        selectors_[8] = DoorsActions.satelliteDeposit.selector;
        selectors_[9] = DoorsActions.satelliteDeposit.selector;
        selectors_[10] = DoorsActions.satelliteDeposit.selector;
        selectors_[11] = DoorsActions.satelliteTransfer.selector;
        selectors_[12] = DoorsActions.satelliteTransfer.selector;
        selectors_[13] = DoorsActions.satelliteRedeem.selector;
        selectors_[14] = DoorsActions.satelliteRedeem.selector;
        selectors_[15] = DoorsActions.satelliteWithdraw.selector;
        selectors_[16] = DoorsActions.satelliteWithdraw.selector;
        selectors_[17] = DoorsActions.invalidateDelegateNonces.selector;
        selectors_[18] = DoorsActions.rotateFeeCollector.selector;
    }

    function _assertEveryIdentityAcrossTheDoors() internal view {
        _assertEveryStatefulIdentity();
        _assertSatelliteMirrorsItsSupplyPositions(true);
        _assertSatelliteMirrorsItsSupplyPositions(false);
        _assertGatedRepegKeptTheReservedProfit();
    }

    function _assertSatelliteMirrorsItsSupplyPositions(bool isToken0) internal view {
        IERC4626 satellite = _doors.doorsSatellite(isToken0);
        Ledger memory l = isToken0 ? pair.ledger0() : pair.ledger1();
        uint256 balances;
        uint256 principal;
        for (uint256 i; i < 4; ++i) {
            address holder = i == 3 ? _doors.LIQUIDITY_PEER() : _doors.doorsHolder(i);
            (uint128 raw, uint128 shares,) = _pairViews().getSupplyPosition(holder, isToken0);
            assertEq(satellite.balanceOf(holder), shares, "a satellite balance is not its holder's position shares");
            balances += shares;
            principal += raw;
        }
        uint256 supply = satellite.totalSupply();
        assertEq(
            supply, _pairViews().getSupplyPositionShares(isToken0), "a satellite supply is not the positions' shares"
        );
        assertEq(supply, balances, "a satellite supply is not the sum of its holders' balances");
        assertEq(l.supplyBalance, principal, "the positions' principal does not sum to the side's supply balance");
        assertLe(supply, l.totalSupplyShares - l.reserveShares, "the positions hold more than the non-reserve shares");
    }

    function _assertGatedRepegKeptTheReservedProfit() internal view {
        uint256 virtualPrice = _doors.doorsGatedStepVirtualPrice();
        if (virtualPrice == 0) return;
        assertGt(virtualPrice, WAD, "a gated repeg committed at or under break-even");
        assertGt(
            virtualPrice,
            FixedPointMathLib.sqrt(_doors.doorsGatedStepXcpProfit() * WAD),
            "a gated repeg spent into the reserved LP profit"
        );
    }
}
