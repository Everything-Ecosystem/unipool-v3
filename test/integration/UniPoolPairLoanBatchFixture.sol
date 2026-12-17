// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    BorrowMultipleParams,
    BorrowParams,
    InterestParams,
    LoanId,
    LoanInfo,
    LoanParams,
    MoveLoanTickParams,
    PairCreationConfig,
    PairToken,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import {
    A_MULTIPLIER,
    MAX_A,
    MAX_GAMMA,
    MAX_GAMMA_SMALL,
    MIN_A,
    MIN_GAMMA
} from "../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { atMinTickBuffer, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

abstract contract UniPoolPairLoanBatchFixture is Test {
    using FixedPointMathLib for uint256;

    struct Cell {
        uint24 tier;
        uint64 ann;
        uint64 gamma;
        uint8 fees;
        uint8 decimals0;
        uint8 decimals1;
    }

    uint256 internal constant WAD = 1e18;
    uint256 internal constant ACTOR_BALANCE = 1e40;
    uint256 internal constant HEAD = 64;
    uint256 internal constant ENTRY = 96;
    uint256 internal constant SPLIT = 1 << 255;

    address internal owner = address(this);
    address internal lp = makeAddr("loan batch lp");
    address internal alice = makeAddr("loan batch alice");
    address internal bob = makeAddr("loan batch bob");
    address internal carol = makeAddr("loan batch carol");
    address internal taker = makeAddr("loan batch taker");

    UniPoolFactory internal factory;
    IUniPoolPair internal pair;
    MockERC20Flex internal token0;
    MockERC20Flex internal token1;

    function setUp() public virtual {
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deployUniPoolPairFillHarness()), owner);
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            makeAddr("loan batch fee collector"),
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
    }

    function _preset(uint256 index) internal pure returns (uint64 ann_, uint64 gamma_) {
        uint64[2][10] memory presets = [
            [uint64(MIN_A), uint64(MIN_GAMMA)],
            [uint64(MAX_A), uint64(MIN_GAMMA)],
            [uint64(MIN_A), uint64(MAX_GAMMA)],
            [uint64(10 * 4 * A_MULTIPLIER), uint64(1e15)],
            [DefaultPairConfig.ANN, DefaultPairConfig.GAMMA],
            [uint64(1000 * 4 * A_MULTIPLIER), uint64(MAX_GAMMA_SMALL)],
            [uint64(1000 * 4 * A_MULTIPLIER), uint64(MAX_GAMMA_SMALL + 1)],
            [uint64(1000 * 4 * A_MULTIPLIER), uint64(1e17)],
            [uint64(MAX_A), uint64(1e17)],
            [uint64(MAX_A), uint64(MAX_GAMMA)]
        ];
        (ann_, gamma_) = (presets[index][0], presets[index][1]);
    }

    function _tier(uint256 index) internal pure returns (uint24 tier_) {
        tier_ = [uint24(17), 100, 500, 1000, 3000, 10_000][index % 6];
    }

    function _cell(uint256 seed) internal pure returns (Cell memory cell_) {
        (uint64 ann, uint64 gamma) = _preset((seed >> 8) % 10);
        uint8[2][5] memory decimals = [[uint8(18), 18], [uint8(6), 18], [uint8(18), 6], [uint8(8), 18], [uint8(6), 6]];
        uint8[2] memory d = decimals[(seed >> 16) % 5];
        cell_ = Cell({
            tier: _tier(seed), ann: ann, gamma: gamma, fees: uint8((seed >> 32) % 4), decimals0: d[0], decimals1: d[1]
        });
    }

    function _defaultCell(uint24 tier) internal pure returns (Cell memory cell_) {
        cell_ = Cell({
            tier: tier,
            ann: DefaultPairConfig.ANN,
            gamma: DefaultPairConfig.GAMMA,
            fees: 0,
            decimals0: 18,
            decimals1: 18
        });
    }

    function _withFees(PairCreationConfig memory config, uint8 kind) internal pure {
        if (kind == 0) return;
        config.fees.lpSwapFeePips = 2550;
        config.fees.protocolSwapFeePips = 450;
        if (kind != 2) (config.fees.lpSwapOutFeePips, config.fees.swapFeeGamma) = (4500, 2.3e14);
        if (kind != 1) (config.fees.utilizationFeeMaxPips, config.fees.utilizationKinkBps) = (10_000, 10_000);
        if (kind == 3) (config.fees.makerFeeLentPips, config.fees.makerFeeNonLentPips) = (300_000, 500_000);
    }

    function _open(Cell memory cell) internal {
        token0 = new MockERC20Flex("Batch Token0", "BT0", cell.decimals0);
        token1 = new MockERC20Flex("Batch Token1", "BT1", cell.decimals1);
        uint128 genesis0 = uint128(2_000_000 * 10 ** cell.decimals0);
        uint128 genesis1 = uint128(1_000_000 * 10 ** cell.decimals1);
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.curve.ann = cell.ann;
        config.curve.gamma = cell.gamma;
        _withFees(config, cell.fees);
        config = atMinTickBuffer(factory, cell.tier, config);
        (pair,) = createOpenPairWithConfig(
            factory, address(token0), address(token1), cell.tier, genesis0, genesis1, lp, config
        );
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = pair;
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        address[5] memory who = [lp, alice, bob, carol, taker];
        for (uint256 i; i < who.length; ++i) {
            token0.mint(who[i], ACTOR_BALANCE);
            token1.mint(who[i], ACTOR_BALANCE);
            vm.startPrank(who[i]);
            token0.approve(address(pair), type(uint256).max);
            token1.approve(address(pair), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _liquidationTick(bool isToken0, int16 offset) internal returns (int24 tick_) {
        uint256 snap = vm.snapshotState();
        pair.updateState();
        (uint256 priceBuy, uint256 priceSell) = pair.getPriceBand();
        uint256 spot = _spotWad();
        tick_ = isToken0
            ? pair.calcTickAtPrice(
                WAD * WAD / FixedPointMathLib.min(priceSell, spot),
                pair.getInterestMultiplier0(),
                pair.previewYieldAccumulator(true),
                true
            )
            : pair.calcTickAtPrice(
                FixedPointMathLib.max(priceBuy, spot),
                pair.getInterestMultiplier1(),
                pair.previewYieldAccumulator(false),
                true
            );
        tick_ += pair.getTickBuffer() + offset;
        vm.revertToState(snap);
    }

    function _spotWad() internal view returns (uint256 spot_) {
        (uint64 ann, uint64 gamma, uint256 priceScale, uint256 d, uint64 precision0, uint64 precision1) =
            pair.getCurveParams();
        (uint256 reserve0, uint256 reserve1) = pair.getReserves();
        uint256 x0 = reserve0 * precision0;
        uint256 x1 = (reserve1 * precision1).fullMulDiv(priceScale, WAD);
        spot_ = CryptoSwapMath._getP(ann, gamma, x0, x1, d).fullMulDiv(priceScale, WAD);
    }

    function _unit(bool isToken0) internal view returns (uint128 unit_) {
        (uint256 r0, uint256 r1) = pair.getReserves();
        unit_ = uint128((isToken0 ? r0 : r1) / 40_000);
    }

    function _ladder(bool isToken0, uint256 n, int16 offset) internal returns (LoanParams[] memory loans_) {
        int24 first = _liquidationTick(isToken0, offset);
        uint128 unit = _unit(isToken0);
        loans_ = new LoanParams[](n);
        for (uint256 i; i < n; ++i) {
            loans_[i] = LoanParams({
                amountOut: unit * uint128(1 + i % 5),
                liquidationTick: first + int24(int256(i % 4)),
                maxCollateralIn: type(uint128).max
            });
        }
    }

    function _borrowBatch(address who, bool isToken0, uint256 n)
        internal
        returns (LoanId[] memory ids_, bytes memory batch_)
    {
        LoanParams[] memory loans = _ladder(isToken0, n, 20);
        vm.prank(who);
        (ids_,, batch_) = pair.borrow(
            BorrowMultipleParams({ isToken0: isToken0, loanParams: loans, owner: who, to: who, callbackData: "" })
        );
    }

    function _borrowOne(address who, bool isToken0) internal returns (LoanId id_, bytes memory batch_) {
        LoanParams memory loan = LoanParams({
            amountOut: _unit(isToken0) * 3,
            liquidationTick: _liquidationTick(isToken0, 30),
            maxCollateralIn: type(uint128).max
        });
        vm.prank(who);
        (id_,, batch_) = pair.borrow(
            BorrowParams({ isToken0: isToken0, loanParams: loan, owner: who, to: who, callbackData: "" })
        );
    }

    function _season() internal {
        assertTrue(_trySeason(), "setup: both yield accumulators left genesis");
    }

    function _trySeason() internal returns (bool seasoned_) {
        _rates(0, 100_000, 0, 0);
        LoanId[2] memory ids;
        bytes[2] memory batches;
        for (uint256 k; k < 2; ++k) {
            (ids[k], batches[k]) = _seasoningLoan(k == 0);
        }
        for (uint256 i; i < 120; ++i) {
            if (pair.previewYieldAccumulator(true) >= 25e26 && pair.previewYieldAccumulator(false) >= 25e26) break;
            vm.warp(vm.getBlockTimestamp() + 30 days + 17);
            pair.updateState();
        }
        for (uint256 k; k < 2; ++k) {
            if (batches[k].length == 0) continue;
            RepayParams memory full = _repayParams(ids[k], pair.getLoan(batches[k], ids[k]).amount);
            vm.prank(carol);
            pair.repay(full, batches[k]);
        }
        _rates(
            DefaultPairConfig.PROTOCOL_INTEREST_FEE_PIPS,
            DefaultPairConfig.INTEREST_RATE_BASE_BPS,
            DefaultPairConfig.INTEREST_RATE_OPTIMAL_BPS,
            DefaultPairConfig.INTEREST_RATE_ADD_BPS
        );
        seasoned_ = pair.previewYieldAccumulator(true) >= 15e26 && pair.previewYieldAccumulator(false) >= 15e26;
    }

    function _seasoningLoan(bool isToken0) internal returns (LoanId id_, bytes memory batch_) {
        int16[7] memory offsets = [int16(450), 300, 150, 80, 40, 20, 10];
        for (uint256 i; i < offsets.length; ++i) {
            int24 tick = _liquidationTick(isToken0, offsets[i]);
            (uint256 onTick, uint256 inRange) = pair.getAvailableBorrow(tick, isToken0);
            uint256 room = (onTick < inRange ? onTick : inRange) / 2;
            for (uint256 j; j < 3 && room >> (3 * j) >= _unit(isToken0); ++j) {
                LoanParams memory loan = LoanParams({
                    amountOut: uint128(room >> (3 * j)), liquidationTick: tick, maxCollateralIn: type(uint128).max
                });
                vm.prank(carol);
                try pair.borrow(
                    BorrowParams({ isToken0: isToken0, loanParams: loan, owner: carol, to: carol, callbackData: "" })
                ) returns (
                    LoanId id, uint128, bytes memory batch
                ) {
                    return (id, batch);
                } catch { }
            }
        }
    }

    function _rates(uint24 feePips, uint32 baseBps, uint32 optimalBps, uint32 addBps) internal {
        PairToken[] memory tokens = new PairToken[](2);
        tokens[0] = PairToken({ pair: pair, isToken0: true });
        tokens[1] = PairToken({ pair: pair, isToken0: false });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: feePips,
                optimalPointBps: DefaultPairConfig.OPTIMAL_POINT_BPS,
                interestRateBaseBps: baseBps,
                interestRateOptimalBps: optimalBps,
                interestRateAddBps: addBps
            }),
            tokens
        );
    }

    function _repayParams(LoanId id, uint128 amount) internal view returns (RepayParams memory params_) {
        params_ = RepayParams({
            loanId: id,
            amount: amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            requireCash: false,
            callbackData: ""
        });
    }

    function _moveParams(LoanId id, int24 tick) internal pure returns (MoveLoanTickParams memory params_) {
        params_ = MoveLoanTickParams({
            loanId: id, tick: tick, maxCollateralIn: type(uint128).max, to: address(0), callbackData: ""
        });
    }

    function _swap(bool isToken0Out, uint128 amountIn) internal {
        vm.prank(taker);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        );
    }

    function _key(bytes memory batch) internal pure returns (uint256 key_) {
        key_ = _word(batch, 0);
    }

    function _count(bytes memory batch) internal pure returns (uint256 count_) {
        count_ = (batch.length - HEAD) / ENTRY;
    }

    function _word(bytes memory data, uint256 index) internal pure returns (uint256 word_) {
        assembly ("memory-safe") {
            word_ := mload(add(add(data, 0x20), mul(index, 0x20)))
        }
    }

    function _withWord(bytes memory data, uint256 index, uint256 word) internal pure returns (bytes memory out_) {
        out_ = bytes.concat(data);
        assembly ("memory-safe") {
            mstore(add(add(out_, 0x20), mul(index, 0x20)), word)
        }
    }

    function _assertHashes(bytes memory batch, string memory label) internal view {
        assertEq(pair.getLoanBatch(_key(batch)), keccak256(batch), label);
    }

    function _assertSame(LoanInfo memory a, LoanInfo memory b, string memory label) internal pure {
        assertEq(keccak256(abi.encode(a)), keccak256(abi.encode(b)), label);
    }
}
