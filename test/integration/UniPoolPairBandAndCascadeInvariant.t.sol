// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { StdInvariant } from "forge-std/StdInvariant.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    BorrowParams,
    LiquidationResult,
    LoanId,
    LoanInfo,
    LoanParams,
    PairCreationConfig,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import {
    DefaultPairConfig,
    ceilingCurvePairCreationConfig,
    defaultPairCreationConfig
} from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;

contract BandAndCascadeHandler {
    Vm internal constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    uint256 internal constant WAD = 1e18;

    IUniPoolPair internal immutable PAIR;
    UniPoolPairFillHarness internal immutable HARNESS;
    MockERC20 internal immutable T0;
    MockERC20 internal immutable T1;

    bool public bandBracketViolated;
    bool public fixedPointViolated;
    uint256 public advances;
    uint256 public settledTicks;

    LoanId[] internal loans;

    constructor(IUniPoolPair pair, MockERC20 t0, MockERC20 t1) {
        PAIR = pair;
        HARNESS = UniPoolPairFillHarness(address(pair));
        T0 = t0;
        T1 = t1;
        t0.approve(address(pair), type(uint256).max);
        t1.approve(address(pair), type(uint256).max);
    }

    function _b(uint256 x, uint256 lo, uint256 hi) internal pure returns (uint128) {
        return uint128(lo + (x % (hi - lo + 1)));
    }

    function swap(uint96 amt, bool t0In) external {
        uint128 amountIn = _b(amt, 1e18, 80_000e18);
        try PAIR.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: !t0In, to: address(this), callBackData: "" })
        ) { }
            catch { }
        _probeFixedPoint();
    }

    function borrow(uint96 amt, uint8 off, bool isToken0) external {
        PAIR.updateState();
        (uint256 r0, uint256 r1) = PAIR.getReserves();
        uint256 price = isToken0 ? (r1 * WAD) / r0 : (r0 * WAD) / r1;
        uint256 m = isToken0 ? PAIR.getInterestMultiplier0() : PAIR.getInterestMultiplier1();
        uint256 yieldAcc = PAIR.previewYieldAccumulator(isToken0);
        int24 currentTick = PAIR.calcTickAtPrice(price, m, yieldAcc, true);
        int24 liqTick = currentTick + PAIR.getTickBuffer() + int16(uint16(off % 40)) + 1;
        BorrowParams memory bp = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({
                amountOut: _b(amt, 1e18, 60_000e18), liquidationTick: liqTick, maxCollateralIn: type(uint128).max
            }),
            owner: address(this),
            to: address(this),
            callbackData: ""
        });
        try PAIR.borrow(bp) returns (LoanId id, uint128, bytes memory lbBatch1) {
            LoanBook.keep(LoanBook.BOOK, address(PAIR), lbBatch1);
            loans.push(id);
        } catch { }
        _probeFixedPoint();
    }

    function repayLast() external {
        if (loans.length == 0) return;
        LoanId id = loans[loans.length - 1];
        loans.pop();
        LoanInfo memory loan = PAIR.getLoan(id);
        if (loan.owner != address(this)) return;
        RepayParams memory lbRepay2 = RepayParams({
            loanId: id,
            amount: loan.amount,
            to: address(0),
            deadline: uint40(VM.getBlockTimestamp() + 1),
            requireCash: false,
            callbackData: ""
        });
        try PAIR.repay(lbRepay2, LoanBook.batchOf(address(PAIR), lbRepay2.loanId)) returns (
            bool, uint256, bytes memory lbBatch2
        ) {
            LoanBook.keep(LoanBook.BOOK, address(PAIR), lbBatch2);
        } catch { }
        _probeFixedPoint();
    }

    function warpAccrue(uint24 secs) external {
        VM.warp(VM.getBlockTimestamp() + uint256(secs % 30 days) + 1);
        PAIR.updateState();
        (uint256 priceBuy, uint256 priceSell) = PAIR.getPriceBand();
        (bool ok, uint256 spot) = _trySpot();
        if (ok) {
            uint256 tol = spot / 1e9 + 2;
            if (priceBuy + tol < spot || spot + tol < priceSell) {
                bandBracketViolated = true;
            }
        }
        advances++;
        _probeFixedPoint();
    }

    function liquidateBounded(uint8 iter) external {
        PAIR.liquidate(uint256(iter % 5) + 1);
    }

    function _probeFixedPoint() internal {
        LiquidationResult memory pass1 = PAIR.liquidate(type(uint256).max);
        LiquidationResult memory pass2 = PAIR.liquidate(type(uint256).max);
        LiquidationResult memory pass3 = PAIR.liquidate(type(uint256).max);
        settledTicks += pass1.liquidatedTicks0 + pass1.liquidatedTicks1 + pass2.liquidatedTicks0
        + pass2.liquidatedTicks1;
        if (pass3.liquidatedTicks0 + pass3.liquidatedTicks1 > 0) {
            fixedPointViolated = true;
        }
    }

    function _trySpot() internal view returns (bool ok_, uint256 spot_) {
        try HARNESS.spotWadUp() returns (uint256 spot) {
            return (true, spot);
        } catch {
            return (false, 0);
        }
    }
}

/// forge-config: default.invariant.fail-on-revert = false
contract UniPoolPairBandAndCascadeInvariant is StdInvariant, Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    BandAndCascadeHandler internal handler;

    function _pairConfig() internal view virtual returns (PairCreationConfig memory config_) {
        config_ = defaultPairCreationConfig();
    }

    function _tier() internal view virtual returns (uint24 tier_) {
        tier_ = 10_000;
    }

    function setUp() public virtual {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairFillHarness impl = deployUniPoolPairFillHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(impl), owner);
        UniPoolFactory fi = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(fi),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            feeCollector,
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPairWithConfig(
            factory, address(token0), address(token1), _tier(), 2_000_000e18, 1_000_000e18, lp, _pairConfig()
        );
        pair = UniPoolPairFillHarness(address(p));

        vm.prank(address(factory));
        pair.setBorrowLimitBps(10_000);
        vm.prank(address(factory));
        pair.setLendBorrowBps(10_000);
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);

        handler = new BandAndCascadeHandler(IUniPoolPair(address(pair)), token0, token1);
        token0.mint(address(handler), 50_000_000e18);
        token1.mint(address(handler), 50_000_000e18);

        bytes4[] memory sels = new bytes4[](5);
        sels[0] = handler.swap.selector;
        sels[1] = handler.borrow.selector;
        sels[2] = handler.repayLast.selector;
        sels[3] = handler.warpAccrue.selector;
        sels[4] = handler.liquidateBounded.selector;
        targetSelector(FuzzSelector({ addr: address(handler), selectors: sels }));
        targetContract(address(handler));
    }

    function invariant_priceBandOrdered() public view {
        (uint256 priceBuy, uint256 priceSell) = IUniPoolPair(address(pair)).getPriceBand();
        assertGe(priceBuy, priceSell, "priceBuy must never fall below priceSell");
    }

    function invariant_bandBracketsSpotAtEveryAdvance() public view {
        assertFalse(handler.bandBracketViolated(), "a band advance committed with priceBuy < spot or spot < priceSell");
    }

    function invariant_liquidationsNeverBegetLiquidations() public view {
        assertFalse(
            handler.fixedPointViolated(), "a full-width pass found liquidatable ticks after the proven two-pass bound"
        );
    }
}

/// forge-config: default.invariant.fail-on-revert = false
contract UniPoolPairBandAndCascadeInvariantCeilingCurve is UniPoolPairBandAndCascadeInvariant {
    function _pairConfig() internal pure override returns (PairCreationConfig memory config_) {
        config_ = ceilingCurvePairCreationConfig();
    }
}
