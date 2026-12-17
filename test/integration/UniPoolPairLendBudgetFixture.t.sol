// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    BorrowParams,
    InterestParams,
    LoanId,
    LoanParams,
    PairCreationConfig,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../src/interfaces/ICapacityModel.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { BPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairAvailability as Availability } from "../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { UniPoolCapacityModelCurve } from "../../src/models/UniPoolCapacityModelCurve.sol";
import { CurvePreset, CurvePresets } from "../gas/fixtures/CurvePresets.sol";
import { LendBudgetPairHarness, deployLendBudgetPairHarness } from "../harness/LendBudgetPairHarness.t.sol";
import { CapacityContextSpy } from "../utils/CapacityContextSpy.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { atMinTickBuffer, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { DefaultPairConfig, unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

abstract contract UniPoolPairLendBudgetFixture is UniPoolPairAvailabilityFixture, BackingSurplusOracle {
    using FixedPointMathLib for uint256;

    uint256 internal constant CURVES = 10;
    uint256 internal constant FACTORS = 5;
    uint256 internal constant LEND_BORROWS = 4;
    uint32 internal constant MAX_FACTOR = PairConstants.MAX_LEND_FACTOR_BPS;

    address internal supplier = address(0x5099);
    address internal supplier2 = address(0x509A);

    UniPoolCapacityModelCurve internal curveModel;
    uint256 internal openedCurve;

    struct Combo {
        uint256 curve;
        uint32 factor;
        uint16 lendBorrow;
    }

    struct Step {
        Ledger before;
        Ledger post;
        uint256 reserveGain;
        uint256 lentGain;
        uint256 supplierStep;
    }

    function setUp() public virtual override {
        curveModel = deployUniPoolCapacityModelCurve();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deployLendBudgetPairHarness()), owner);
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            feeCollector,
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(curveModel),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        _open(4);
    }

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = isT0 ? token0 : token1;
    }

    function _p() internal view returns (IUniPoolPair p_) {
        p_ = IUniPoolPair(address(pair));
    }

    function _h() internal view returns (LendBudgetPairHarness h_) {
        h_ = LendBudgetPairHarness(address(pair));
    }

    function _pairs() internal view returns (IUniPoolPair[] memory list_) {
        list_ = new IUniPoolPair[](1);
        list_[0] = _p();
    }

    function _factorAt(uint256 i) internal pure returns (uint32 factor_) {
        uint32[FACTORS] memory factors = [uint32(0), 5000, 10_000, 20_000, MAX_FACTOR];
        factor_ = factors[i % FACTORS];
    }

    function _lendBorrowAt(uint256 i) internal pure returns (uint16 lendBorrow_) {
        uint16[LEND_BORROWS] memory lendBorrows = [uint16(0), 5000, 9000, 10_000];
        lendBorrow_ = lendBorrows[i % LEND_BORROWS];
    }

    function _seededCombo(uint256 seed) internal pure returns (Combo memory c_) {
        c_ = Combo({ curve: seed % CURVES, factor: _factorAt(seed >> 16), lendBorrow: _lendBorrowAt(seed >> 24) });
    }

    function _name(Combo memory c) internal view returns (string memory name_) {
        CurvePreset memory preset = CurvePresets.every()[c.curve];
        name_ = string.concat(
            preset.name,
            ", lendFactor ",
            vm.toString(uint256(c.factor)),
            ", lendBorrow ",
            vm.toString(uint256(c.lendBorrow))
        );
    }

    function _open(uint256 curve) internal {
        delete loans;
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, 1000e18);
        token1.mint(owner, 500e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        CurvePreset memory preset = CurvePresets.every()[curve];
        PairCreationConfig memory config = unguardedPairCreationConfig();
        (config.curve.ann, config.curve.gamma) = (preset.ann, preset.gamma);
        config = atMinTickBuffer(factory, 10_000, config);
        (IUniPoolPair p,) =
            createOpenPairWithConfig(factory, address(token0), address(token1), 10_000, 1000e18, 500e18, lp, config);
        pair = UniPoolPairFillHarness(address(p));
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairs());
        openedCurve = curve;
    }

    function _configure(Combo memory c) internal {
        if (c.curve != openedCurve) _open(c.curve);
        _setLendBorrow(c.lendBorrow);
    }

    function _setFactor(bool isToken0, uint32 factor) internal {
        vm.prank(address(factory));
        pair.setLendFactor(isToken0, factor);
    }

    function _setLendBorrow(uint16 lendBorrow) internal {
        vm.prank(address(factory));
        pair.setLendBorrowBps(lendBorrow);
    }

    function _ledger(bool isToken0) internal view returns (Ledger memory l_) {
        l_ = isToken0 ? pair.ledger0() : pair.ledger1();
    }

    function _lentTotal(Ledger memory l) internal pure returns (uint256 total_) {
        total_ = uint256(l.lentOrderTotal) + l.lentCollatTotal + l.supplyBalance;
    }

    function _budget(bool isToken0, Ledger memory l) internal view returns (uint256 budget_) {
        budget_ = Availability._calcCountedLent(l.pricingReserve, _p().getLendFactor(isToken0), type(uint256).max);
    }

    function _counted(bool isToken0, Ledger memory l) internal view returns (uint256 counted_) {
        counted_ = Availability._calcCountedLent(l.pricingReserve, _p().getLendFactor(isToken0), _lentTotal(l));
    }

    function _capOf(Ledger memory l, uint256 factor) internal view returns (uint256 cap_) {
        cap_ = Availability._calcSideCap(
            l.pricingReserve,
            _p().getBorrowLimitBps(),
            _p().getLendBorrowBps(),
            factor,
            l.lentOrderTotal,
            l.lentCollatTotal,
            l.supplyBalance,
            false
        );
    }

    function _gross(bool isToken0) internal view returns (uint256 gross_) {
        Ledger memory l = _ledger(isToken0);
        gross_ = l.totalBorrowed + l.frontedYield;
    }

    function _params(bool isToken0) internal view returns (InterestParams memory params_) {
        (InterestParams memory p0, InterestParams memory p1) = _p().getInterestParams();
        params_ = isToken0 ? p0 : p1;
    }

    function _rate(bool isToken0) internal view returns (uint256 rate_) {
        rate_ = isToken0 ? _p().calcVariableInterestRate0() : _p().calcVariableInterestRate1();
    }

    function _lendAs(address who, bool isToken0, uint256 amount) internal returns (bool ok_) {
        MockERC20 asset = isToken0 ? token0 : token1;
        asset.mint(who, amount);
        vm.startPrank(who);
        asset.approve(address(pair), type(uint256).max);
        try pair.lendAssets(isToken0, uint128(amount), address(0)) {
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _lendPast(address who, bool isToken0, uint256 amount, uint32 factor) internal {
        _setFactor(isToken0, MAX_FACTOR);
        assertTrue(_lendAs(who, isToken0, amount), "the lend at the widest factor lands");
        _setFactor(isToken0, factor);
    }

    function _burnLp(uint256 bps) internal returns (bool ok_, bytes4 err_) {
        uint256 lpAmount = lpOf(address(pair)).balanceOf(lp) * bps / BPS;
        vm.prank(lp);
        try pair.burn(lpAmount, lp) {
            ok_ = true;
        } catch (bytes memory e) {
            err_ = bytes4(e);
        }
    }

    function _trySwap(uint256 amountIn, bool isToken0Out) internal returns (bool ok_) {
        MockERC20 tin = isToken0Out ? token1 : token0;
        tin.mint(taker, amountIn);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({
                amountIn: uint128(amountIn), amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: ""
            })
        ) {
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _liqTick(bool isToken0, int16 margin) internal returns (int24 tick_) {
        pair.updateState();
        IUniPoolPair p = _p();
        (uint256 r0, uint256 r1) = p.getReserves();
        tick_ = isToken0
            ? p.calcTickAtPrice((r1 * WAD) / r0, p.getInterestMultiplier0(), p.previewYieldAccumulator(true), true)
            : p.calcTickAtPrice((r0 * WAD) / r1, p.getInterestMultiplier1(), p.previewYieldAccumulator(false), true);
        tick_ += p.getTickBuffer() + margin;
    }

    function _borrowParams(bool isToken0, uint256 amount, int24 tick) internal returns (BorrowParams memory bp_) {
        MockERC20 collateral = isToken0 ? token1 : token0;
        collateral.mint(borrower, 1_000_000e18);
        vm.prank(borrower);
        collateral.approve(address(pair), type(uint256).max);
        bp_ = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({
                amountOut: uint128(amount), liquidationTick: tick, maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
    }

    function _tryBorrow(bool isToken0, uint256 amount, int24 tick) internal returns (bool ok_, bytes4 err_) {
        BorrowParams memory bp = _borrowParams(isToken0, amount, tick);
        vm.prank(borrower);
        try pair.borrow(bp) returns (LoanId id, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            loans.push(id);
            ok_ = true;
        } catch (bytes memory e) {
            err_ = bytes4(e);
        }
    }

    function _ladder(bool isToken0, uint256 target, uint256 maxSteps) internal returns (uint256 reached_) {
        for (uint256 j; j < maxSteps; ++j) {
            reached_ = _gross(isToken0);
            if (reached_ >= target) break;
            int16 margin = int16(int256(6 + 3 * j));
            int24 tick = _liqTick(isToken0, margin);
            (uint256 onTick, uint256 inRange) = _p().getAvailableBorrow(tick, isToken0);
            uint256 amount = FixedPointMathLib.min(target - reached_, FixedPointMathLib.min(onTick, inRange));
            for (uint256 k; k < 4 && amount >= 1e15; ++k) {
                (bool ok,) = _tryBorrow(isToken0, amount, tick);
                if (ok) break;
                amount /= 4;
            }
        }
        reached_ = _gross(isToken0);
    }

    function _spyCtx(bool isToken0, int24 tick) internal returns (ICapacityModel.BorrowCapacityContext memory ctx_) {
        uint256 snap = vm.snapshotState();
        factory.setCapacityModel(address(new CapacityContextSpy(tick)), _pairs());
        bool reached;
        try _p().getAvailableBorrow(tick, isToken0) { }
        catch (bytes memory ret) {
            ctx_ = _decodeCtx(ret);
            reached = true;
        }
        vm.revertToStateAndDelete(snap);
        assertTrue(reached, "the preview reached the capacity model");
    }

    function _decodeCtx(bytes memory ret) internal pure returns (ICapacityModel.BorrowCapacityContext memory ctx_) {
        assertEq(bytes4(ret), CapacityContextSpy.CapturedBorrow.selector, "the spy captured the borrow query");
        bytes memory tail = new bytes(ret.length - 4);
        for (uint256 i; i < tail.length; ++i) {
            tail[i] = ret[i + 4];
        }
        ctx_ = abi.decode(tail, (ICapacityModel.BorrowCapacityContext));
    }

    function _reserveValue(Ledger memory l) internal pure returns (uint256 value_) {
        value_ = uint256(l.reserveShares).fullMulDiv(l.supplyIndex, RAY) + l.reserveDust;
    }

    function _lentShares(Ledger memory l) internal pure returns (uint256 shares_) {
        shares_ = l.totalSupplyShares - l.reserveShares;
    }

    function _accrue(bool isToken0) internal returns (Step memory step_) {
        step_.before = _ledger(isToken0);
        uint256 mNew = isToken0
            ? _p().previewInterestMultiplier0(vm.getBlockTimestamp())
            : _p().previewInterestMultiplier1(vm.getBlockTimestamp());
        pair.updateState();
        step_.post = _ledger(isToken0);
        step_.reserveGain = _reserveValue(step_.post) - _reserveValue(step_.before);
        uint256 lentShares = _lentShares(step_.before);
        step_.lentGain =
            lentShares.fullMulDiv(step_.post.supplyIndex, RAY) - lentShares.fullMulDiv(step_.before.supplyIndex, RAY);
        step_.supplierStep = _supplierStep(step_.before, mNew);
    }

    function _supplierStep(Ledger memory l, uint256 mNew) internal pure returns (uint256 step_) {
        if (mNew <= l.interestMultiplier || l.totalSupplyShares == 0) return 0;
        (uint256 uncapped,,) = _uncappedIndex(l, mNew);
        step_ = l.totalSupplyShares.fullMulDiv(uncapped - l.supplyIndex, RAY);
    }

    function _uncappedIndex(Ledger memory l, uint256 mNew)
        internal
        pure
        returns (uint256 index_, uint256 cut_, uint256 cutFraction_)
    {
        (index_, cut_, cutFraction_) = SupplyIndex._accrueSupplyIndex(
            l.supplyIndex,
            l.interestMultiplier,
            mNew,
            l.scaledBorrow,
            l.totalSupplyShares,
            l.protocolInterestFeePips,
            l.interestCutFraction
        );
    }
}
