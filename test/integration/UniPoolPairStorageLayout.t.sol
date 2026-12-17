// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {
    ExecBucket,
    ExecVersionsSlot,
    FlipCell,
    LiquidityPosition,
    LoanId,
    SupplyPosition,
    TickData,
    TickGrid,
    TickId,
    TokenStorage
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolBitmap } from "../../src/libraries/UniPoolBitmap.sol";
import {
    FlatStorageLayoutProbe,
    IStorageLayoutProbe,
    PROBE_ID,
    PROBE_OWNER,
    PROBE_TICK,
    StorageLayoutCheck
} from "../utils/StorageLayoutCheck.sol";

contract PairMainStorageProbe is IStorageLayoutProbe {
    IUniPoolPairCore.Storage internal _s;
    uint256 internal _end;

    function clear(bytes32 member) external {
        if (member == "factory") delete _s.factory;
        else if (member == "capacityModel") delete _s.capacityModel;
        else if (member == "maxBorrowPerTickBps") delete _s.maxBorrowPerTickBps;
        else if (member == "maxBorrowPerTickRangeBps") delete _s.maxBorrowPerTickRangeBps;
        else if (member == "liquidationPenaltyBps") delete _s.liquidationPenaltyBps;
        else if (member == "tickBuffer") delete _s.tickBuffer;
        else if (member == "feeCollector") delete _s.feeCollector;
        else if (member == "burnFeePips") delete _s.burnFeePips;
        else if (member == "makerFeeLentPips") delete _s.makerFeeLentPips;
        else if (member == "makerFeeNonLentPips") delete _s.makerFeeNonLentPips;
        else if (member == "protocolFeeThresholds") delete _s.protocolFeeThresholds;
        else if (member == "precision0") delete _s.precision0;
        else if (member == "precision1") delete _s.precision1;
        else if (member == "borrowLimitBps") delete _s.borrowLimitBps;
        else if (member == "lendBorrowBps") delete _s.lendBorrowBps;
        else if (member == "swapFeeGamma") delete _s.swapFeeGamma;
        else if (member == "swapPriceToleranceBps") delete _s.swapPriceToleranceBps;
        else if (member == "maxFillTicks") delete _s.maxFillTicks;
        else if (member == "invariantDAnn") delete _s.invariantDAnn;
        else if (member == "invariantDGamma") delete _s.invariantDGamma;
        else if (member == "lpSwapFeePips") delete _s.lpSwapFeePips;
        else if (member == "lpSwapOutFeePips") delete _s.lpSwapOutFeePips;
        else if (member == "protocolSwapFeePips") delete _s.protocolSwapFeePips;
        else if (member == "utilizationFeeMaxPips") delete _s.utilizationFeeMaxPips;
        else if (member == "utilizationKinkBps") delete _s.utilizationKinkBps;
        else if (member == "minFillTicks") delete _s.minFillTicks;
        else if (member == "futureAnn") delete _s.futureAnn;
        else if (member == "futureGamma") delete _s.futureGamma;
        else if (member == "futureAGammaTime") delete _s.futureAGammaTime;
        else if (member == "priceDecay") delete _s.priceDecay;
        else if (member == "priceTimestamp") delete _s.priceTimestamp;
        else if (member == "lastStepTimestamp") delete _s.lastStepTimestamp;
        else if (member == "maTime") delete _s.maTime;
        else if (member == "allowedExtraProfit") delete _s.allowedExtraProfit;
        else if (member == "adjustmentStep") delete _s.adjustmentStep;
        else if (member == "initialAnn") delete _s.initialAnn;
        else if (member == "initialGamma") delete _s.initialGamma;
        else if (member == "initialAGammaTime") delete _s.initialAGammaTime;
        else if (member == "lentOrderFactorBps") delete _s.lentOrderFactorBps;
        else if (member == "priceScale") delete _s.priceScale;
        else if (member == "invariantD") delete _s.invariantD;
        else if (member == "priceOracle") delete _s.priceOracle;
        else if (member == "lastPrices") delete _s.lastPrices;
        else if (member == "xcpProfit") delete _s.xcpProfit;
        else if (member == "virtualPrice") delete _s.virtualPrice;
        else if (member == "priceBuy") delete _s.priceBuy;
        else if (member == "priceSell") delete _s.priceSell;
        else if (member == "minTokenAmount0") delete _s.minTokenAmount0;
        else if (member == "minTokenAmount1") delete _s.minTokenAmount1;
        else if (member == "nextOrderId") delete _s.nextOrderId;
        else if (member == "orderBatch") delete _s.orderBatch[PROBE_ID];
        else if (member == "lastUpdateTimestamp") delete _s.lastUpdateTimestamp;
        else if (member == "pausedMask") delete _s.pausedMask;
        else if (member == "tickGrid") _s.tickGrid = TickGrid.wrap(0);
        else if (member == "nextLoanId") _s.nextLoanId = LoanId.wrap(0);
        else if (member == "loanBatch") delete _s.loanBatch[PROBE_ID];
        else if (member == "supply0") delete _s.supply0[PROBE_OWNER];
        else if (member == "supply1") delete _s.supply1[PROBE_OWNER];
        else if (member == "flipCell") delete _s.flipCell[PROBE_TICK];
        else if (member == "nonceBitmap") delete _s.nonceBitmap[PROBE_OWNER][PROBE_ID];
        else if (member == "supplyToken0") delete _s.supplyToken0;
        else if (member == "supplyToken1") delete _s.supplyToken1;
        else if (member == "lpToken") delete _s.lpToken;
        else if (member == "lockedLiquidity") delete _s.lockedLiquidity;
        else if (member == "lpSupply") delete _s.lpSupply;
        else if (member == "liquidityPosition") delete _s.liquidityPosition[PROBE_OWNER][PROBE_TICK];
        else if (member == "execScaleAcc") delete _s.execScaleAcc[true][false][TickId.wrap(PROBE_ID)][PROBE_ID];
        else if (member == "surplusAdvance0") delete _s.surplusAdvance0;
        else if (member == "surplusAdvance1") delete _s.surplusAdvance1;
        else revert UnknownMember(member);
    }

    function clearAll() external {
        delete _s;
    }

    function slotOf(bytes32 member) external view returns (uint256 slot_) {
        TokenStorage storage token;
        if (member == "token0") token = _s.token0;
        else if (member == "token1") token = _s.token1;
        else revert UnknownMember(member);
        assembly ("memory-safe") {
            slot_ := token.slot
        }
    }

    function size() external pure returns (uint256 slots_) {
        assembly ("memory-safe") {
            slots_ := _end.slot
        }
    }
}

contract PairTokenStorageProbe is IStorageLayoutProbe {
    TokenStorage internal _s;
    uint256 internal _end;

    function clear(bytes32 member) external {
        if (member == "tokenAddress") delete _s.tokenAddress;
        else if (member == "protocolLoanFeePips") delete _s.protocolLoanFeePips;
        else if (member == "protocolInterestFeePips") delete _s.protocolInterestFeePips;
        else if (member == "optimalPointBps") delete _s.optimalPointBps;
        else if (member == "lendFactorBps") delete _s.lendFactorBps;
        else if (member == "interestRateBaseBps") delete _s.interestRateBaseBps;
        else if (member == "interestRateOptimalBps") delete _s.interestRateOptimalBps;
        else if (member == "interestRateAddBps") delete _s.interestRateAddBps;
        else if (member == "lowestTick") delete _s.lowestTick;
        else if (member == "pricingReserve") delete _s.pricingReserve;
        else if (member == "surplusAdvanced") delete _s.surplusAdvanced;
        else if (member == "protocolFeesAccumulated") delete _s.protocolFeesAccumulated;
        else if (member == "unrealizedInterestCut") delete _s.unrealizedInterestCut;
        else if (member == "interestMultiplier") delete _s.interestMultiplier;
        else if (member == "interestCutFraction") delete _s.interestCutFraction;
        else if (member == "scaledBorrow") delete _s.scaledBorrow;
        else if (member == "totalBorrowed") delete _s.totalBorrowed;
        else if (member == "frontedYield") delete _s.frontedYield;
        else if (member == "supplyIndex") delete _s.supplyIndex;
        else if (member == "reserveDustFraction") delete _s.reserveDustFraction;
        else if (member == "totalSupplyShares") delete _s.totalSupplyShares;
        else if (member == "reserveShares") delete _s.reserveShares;
        else if (member == "reserveDust") delete _s.reserveDust;
        else if (member == "supplyBalance") delete _s.supplyBalance;
        else if (member == "supplyPositionShares") delete _s.supplyPositionShares;
        else if (member == "lentCollatTotal") delete _s.lentCollatTotal;
        else if (member == "collateralBalance") delete _s.collateralBalance;
        else if (member == "lentOrderTotal") delete _s.lentOrderTotal;
        else if (member == "orderBalance") delete _s.orderBalance;
        else if (member == "fillClaimsOwed") delete _s.fillClaimsOwed;
        else if (member == "tick") delete _s.tick[TickId.wrap(PROBE_ID)];
        else if (member == "tickVersion") delete _s.tickVersion[PROBE_TICK];
        else if (member == "execTick") delete _s.execTick[TickId.wrap(PROBE_ID)];
        else if (member == "execVersions") delete _s.execVersions[PROBE_TICK];
        else if (member == "execTickDead") delete _s.execTickDead[TickId.wrap(PROBE_ID)];
        else revert UnknownMember(member);
    }

    function clearAll() external {
        delete _s;
    }

    function slotOf(bytes32 member) external view returns (uint256 slot_) {
        UniPoolBitmap.Bitmap storage bitmap;
        if (member == "tickBitmap") bitmap = _s.tickBitmap;
        else if (member == "execBitmap") bitmap = _s.execBitmap;
        else revert UnknownMember(member);
        assembly ("memory-safe") {
            slot_ := bitmap.slot
        }
    }

    function size() external pure returns (uint256 slots_) {
        assembly ("memory-safe") {
            slots_ := _end.slot
        }
    }
}

contract PairBitmapProbe is FlatStorageLayoutProbe {
    UniPoolBitmap.Bitmap internal _s;
    uint256 internal _end;

    function clear(bytes32 member) external {
        if (member == "map") delete _s.map.map[PROBE_ID];
        else if (member == "top") delete _s.top;
        else if (member == "mid") delete _s.mid;
        else if (member == "mid[255]") delete _s.mid[255];
        else revert UnknownMember(member);
    }

    function clearAll() external {
        delete _s;
    }

    function size() external pure returns (uint256 slots_) {
        assembly ("memory-safe") {
            slots_ := _end.slot
        }
    }
}

contract PairSupplyPositionProbe is FlatStorageLayoutProbe {
    SupplyPosition internal _s;
    uint256 internal _end;

    function clear(bytes32 member) external {
        if (member == "raw") delete _s.raw;
        else if (member == "shares") delete _s.shares;
        else revert UnknownMember(member);
    }

    function clearAll() external {
        delete _s;
    }

    function size() external pure returns (uint256 slots_) {
        assembly ("memory-safe") {
            slots_ := _end.slot
        }
    }
}

contract PairFlipCellProbe is FlatStorageLayoutProbe {
    FlipCell internal _s;
    uint256 internal _end;

    function clear(bytes32 member) external {
        if (member == "totalShares") delete _s.totalShares;
        else if (member == "generation") delete _s.generation;
        else if (member == "idle0") delete _s.idle0;
        else if (member == "idle1") delete _s.idle1;
        else revert UnknownMember(member);
    }

    function clearAll() external {
        delete _s;
    }

    function size() external pure returns (uint256 slots_) {
        assembly ("memory-safe") {
            slots_ := _end.slot
        }
    }
}

contract PairLiquidityPositionProbe is FlatStorageLayoutProbe {
    LiquidityPosition internal _s;
    uint256 internal _end;

    function clear(bytes32 member) external {
        if (member == "shares") delete _s.shares;
        else if (member == "generation") delete _s.generation;
        else revert UnknownMember(member);
    }

    function clearAll() external {
        delete _s;
    }

    function size() external pure returns (uint256 slots_) {
        assembly ("memory-safe") {
            slots_ := _end.slot
        }
    }
}

contract PairTickDataProbe is FlatStorageLayoutProbe {
    TickData internal _s;
    uint256 internal _end;

    function clear(bytes32 member) external {
        if (member == "loans") delete _s.loans;
        else if (member == "scaledDebt") delete _s.scaledDebt;
        else if (member == "amount") delete _s.amount;
        else if (member == "collateral") delete _s.collateral;
        else if (member == "lentCollateral") delete _s.lentCollateral;
        else if (member == "collateralShares") delete _s.collateralShares;
        else revert UnknownMember(member);
    }

    function clearAll() external {
        delete _s;
    }

    function size() external pure returns (uint256 slots_) {
        assembly ("memory-safe") {
            slots_ := _end.slot
        }
    }
}

contract PairExecBucketProbe is FlatStorageLayoutProbe {
    ExecBucket internal _s;
    uint256 internal _end;

    function clear(bytes32 member) external {
        if (member == "orderNormShares") delete _s.orderNormShares;
        else if (member == "remainingFactor") delete _s.remainingFactor;
        else if (member == "count") delete _s.count;
        else if (member == "scale") delete _s.scale;
        else if (member == "outputOwed") delete _s.outputOwed;
        else if (member == "filledYieldValue") delete _s.filledYieldValue;
        else if (member == "orderFixedNorm") delete _s.orderFixedNorm;
        else if (member == "restingShares") delete _s.restingShares;
        else if (member == "orderYieldPrincipalNorm") delete _s.orderYieldPrincipalNorm;
        else if (member == "potNorm") delete _s.potNorm;
        else if (member == "yieldFillAcc") delete _s.yieldFillAcc;
        else revert UnknownMember(member);
    }

    function clearAll() external {
        delete _s;
    }

    function size() external pure returns (uint256 slots_) {
        assembly ("memory-safe") {
            slots_ := _end.slot
        }
    }
}

contract PairExecVersionsSlotProbe is FlatStorageLayoutProbe {
    ExecVersionsSlot internal _s;
    uint256 internal _end;

    function clear(bytes32 member) external {
        if (member == "legs") delete _s.legs;
        else revert UnknownMember(member);
    }

    function clearAll() external {
        delete _s;
    }

    function size() external pure returns (uint256 slots_) {
        assembly ("memory-safe") {
            slots_ := _end.slot
        }
    }
}

contract UniPoolPairStorageLayoutTest is StorageLayoutCheck {
    uint256 internal constant TOKEN_STORAGE_SLOTS = 534;
    uint256 internal constant BITMAP_SLOTS = 258;

    function test_storageLayout_mainStorageKeepsEveryMemberWhereItIs() public {
        _open(new PairMainStorageProbe(), "Storage");
        _value("factory", 0, 0, 20);
        _value("capacityModel", 1, 0, 20);
        _value("maxBorrowPerTickBps", 1, 20, 4);
        _value("maxBorrowPerTickRangeBps", 1, 24, 4);
        _value("liquidationPenaltyBps", 1, 28, 2);
        _value("tickBuffer", 1, 30, 2);
        _value("feeCollector", 2, 0, 20);
        _value("burnFeePips", 2, 20, 3);
        _value("makerFeeLentPips", 2, 23, 3);
        _value("makerFeeNonLentPips", 2, 26, 3);
        _value("protocolFeeThresholds", 2, 29, 3);
        _value("precision0", 3, 0, 8);
        _value("precision1", 3, 8, 8);
        _value("borrowLimitBps", 3, 16, 2);
        _value("lendBorrowBps", 3, 18, 2);
        _value("swapFeeGamma", 3, 20, 8);
        _value("swapPriceToleranceBps", 3, 28, 2);
        _value("maxFillTicks", 3, 30, 2);
        _value("invariantDAnn", 4, 0, 8);
        _value("invariantDGamma", 4, 8, 8);
        _value("lpSwapFeePips", 4, 16, 3);
        _value("lpSwapOutFeePips", 4, 19, 3);
        _value("protocolSwapFeePips", 4, 22, 3);
        _value("utilizationFeeMaxPips", 4, 25, 3);
        _value("utilizationKinkBps", 4, 28, 2);
        _value("minFillTicks", 4, 30, 2);
        _value("futureAnn", 5, 0, 8);
        _value("futureGamma", 5, 8, 8);
        _value("futureAGammaTime", 5, 16, 8);
        _value("priceDecay", 5, 24, 8);
        _value("priceTimestamp", 6, 0, 5);
        _value("lastStepTimestamp", 6, 5, 5);
        _value("maTime", 6, 10, 6);
        _value("allowedExtraProfit", 6, 16, 8);
        _value("adjustmentStep", 6, 24, 8);
        _value("initialAnn", 7, 0, 8);
        _value("initialGamma", 7, 8, 8);
        _value("initialAGammaTime", 7, 16, 8);
        _value("lentOrderFactorBps", 7, 24, 4);
        _value("priceScale", 8, 0, 32);
        _value("invariantD", 9, 0, 32);
        _value("priceOracle", 10, 0, 32);
        _value("lastPrices", 11, 0, 32);
        _value("xcpProfit", 12, 0, 32);
        _value("virtualPrice", 13, 0, 32);
        _value("priceBuy", 14, 0, 32);
        _value("priceSell", 15, 0, 32);
        _value("minTokenAmount0", 16, 0, 16);
        _value("minTokenAmount1", 16, 16, 16);
        _value("nextOrderId", 17, 0, 32);
        _mapping("orderBatch", _at(18, PROBE_ID), 1, 32);
        _value("lastUpdateTimestamp", 19, 0, 8);
        _value("pausedMask", 19, 8, 8);
        _value("tickGrid", 19, 16, 16);
        _value("nextLoanId", 20, 0, 32);
        _mapping("loanBatch", _at(21, PROBE_ID), 1, 32);
        _nested("token0", 22, TOKEN_STORAGE_SLOTS);
        _nested("token1", 556, TOKEN_STORAGE_SLOTS);
        _mapping("supply0", _at(1090, PROBE_OWNER), 1, 32);
        _mapping("supply1", _at(1091, PROBE_OWNER), 1, 32);
        _mapping("flipCell", _at(1092, PROBE_TICK), 2, 24);
        _mapping("nonceBitmap", _at(_at(1093, PROBE_OWNER), PROBE_ID), 1, 32);
        _value("supplyToken0", 1094, 0, 20);
        _value("supplyToken1", 1095, 0, 20);
        _value("lpToken", 1096, 0, 20);
        _value("lockedLiquidity", 1096, 20, 12);
        _value("lpSupply", 1097, 0, 32);
        _mapping("liquidityPosition", _at(_at(1098, PROBE_OWNER), PROBE_TICK), 1, 24);
        _mapping("execScaleAcc", _at(_at(_at(_at(1099, true), false), PROBE_ID), PROBE_ID), 1, 32);
        _value("surplusAdvance0", 1100, 0, 16);
        _value("surplusAdvance1", 1100, 16, 16);
        _close(1101);
    }

    function test_storageLayout_tokenStorageKeepsEveryMemberWhereItIs() public {
        _open(new PairTokenStorageProbe(), "TokenStorage");
        _value("tokenAddress", 0, 0, 20);
        _value("protocolLoanFeePips", 0, 20, 3);
        _value("protocolInterestFeePips", 0, 23, 3);
        _value("optimalPointBps", 0, 26, 2);
        _value("lendFactorBps", 0, 28, 4);
        _value("interestRateBaseBps", 1, 0, 4);
        _value("interestRateOptimalBps", 1, 4, 4);
        _value("interestRateAddBps", 1, 8, 4);
        _value("lowestTick", 1, 12, 3);
        _value("pricingReserve", 1, 15, 16);
        _value("surplusAdvanced", 1, 31, 1);
        _value("protocolFeesAccumulated", 2, 0, 16);
        _value("unrealizedInterestCut", 2, 16, 16);
        _value("interestMultiplier", 3, 0, 23);
        _value("interestCutFraction", 3, 23, 9);
        _value("scaledBorrow", 4, 0, 32);
        _value("totalBorrowed", 5, 0, 16);
        _value("frontedYield", 5, 16, 16);
        _value("supplyIndex", 6, 0, 32);
        _value("reserveDustFraction", 7, 0, 12);
        _value("totalSupplyShares", 7, 12, 20);
        _value("reserveShares", 8, 0, 16);
        _value("reserveDust", 8, 16, 16);
        _value("supplyBalance", 9, 0, 16);
        _value("supplyPositionShares", 9, 16, 16);
        _value("lentCollatTotal", 10, 0, 16);
        _value("collateralBalance", 10, 16, 16);
        _value("lentOrderTotal", 11, 0, 16);
        _value("orderBalance", 11, 16, 16);
        _value("fillClaimsOwed", 12, 0, 32);
        _mapping("tick", _at(13, PROBE_ID), 3, 32);
        _mapping("tickVersion", _at(14, PROBE_TICK), 1, 29);
        _nested("tickBitmap", 15, BITMAP_SLOTS);
        _mapping("execTick", _at(273, PROBE_ID), 9, 32);
        _mapping("execVersions", _at(274, PROBE_TICK), 1, 32);
        _nested("execBitmap", 275, BITMAP_SLOTS);
        _mapping("execTickDead", _at(533, PROBE_ID), 9, 32);
        _close(TOKEN_STORAGE_SLOTS);
    }

    function test_storageLayout_tickBitmapKeepsEveryMemberWhereItIs() public {
        _open(new PairBitmapProbe(), "Bitmap");
        _mapping("map", _at(0, PROBE_ID), 1, 32);
        _value("top", 1, 0, 32);
        _words("mid", 2, 256);
        _element("mid[255]", 257, 0, 32);
        _close(BITMAP_SLOTS);
    }

    function test_storageLayout_mappedStructsKeepEveryMemberWhereItIs() public {
        _open(new PairSupplyPositionProbe(), "SupplyPosition");
        _value("raw", 0, 0, 16);
        _value("shares", 0, 16, 16);
        _close(1);

        _open(new PairFlipCellProbe(), "FlipCell");
        _value("totalShares", 0, 0, 16);
        _value("generation", 0, 16, 8);
        _value("idle0", 1, 0, 16);
        _value("idle1", 1, 16, 16);
        _close(2);

        _open(new PairLiquidityPositionProbe(), "LiquidityPosition");
        _value("shares", 0, 0, 16);
        _value("generation", 0, 16, 8);
        _close(1);

        _open(new PairTickDataProbe(), "TickData");
        _value("loans", 0, 0, 8);
        _value("scaledDebt", 0, 8, 24);
        _value("amount", 1, 0, 16);
        _value("collateral", 1, 16, 16);
        _value("lentCollateral", 2, 0, 16);
        _value("collateralShares", 2, 16, 16);
        _close(3);

        _open(new PairExecBucketProbe(), "ExecBucket");
        _value("orderNormShares", 0, 0, 32);
        _value("remainingFactor", 1, 0, 16);
        _value("count", 1, 16, 8);
        _value("scale", 1, 24, 8);
        _value("outputOwed", 2, 0, 32);
        _value("filledYieldValue", 3, 0, 32);
        _value("orderFixedNorm", 4, 0, 32);
        _value("restingShares", 5, 0, 32);
        _value("orderYieldPrincipalNorm", 6, 0, 32);
        _value("potNorm", 7, 0, 32);
        _value("yieldFillAcc", 8, 0, 32);
        _close(9);

        _open(new PairExecVersionsSlotProbe(), "ExecVersionsSlot");
        _value("legs", 0, 0, 32);
        _close(1);
    }
}
