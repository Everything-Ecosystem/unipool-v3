// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, LoanId, LoanInfo, LoanParams, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

/// @title D3 END-TO-END: the liquidation clock is INSENSITIVE to collateral-side yield (integration lock).
/// @notice The D3 unit tests ({UniPoolPairTicksTest}) prove the price KERNEL ignores `Y`; this proves the WIRING —
/// that a real loan opened when the collateral side's supply index `L_c` has accrued ABOVE `RAY` gets the INTEREST-ONLY
/// required collateral (`1.01^tick / M`), NOT a `Y`-adjusted amount (`1.01^tick · L_c / M`). Growing `L_c` is
/// exactly what pumping collateral-side utilization does, so this is the manipulation-resistance guarantee: the
/// borrower cannot earn a cheaper open / longer runway by inflating collateral-side yield. Without D3 the same loan
/// would demand STRICTLY MORE collateral (asserted here against the recomputed `Y`-adjusted value).
contract UniPoolPairD3ManipulationTest is Test {
    using FixedPointMathLib for uint256;

    uint256 constant RAY = 1e27;
    uint256 constant WAD = 1e18;
    uint256 constant BPS = 1e4;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower0 = address(0xB0B0);
    address internal borrower1 = address(0xB0B1);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;

    function setUp() public {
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
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        pair = UniPoolPairFillHarness(address(p));
        IUniPoolPair[] memory tolOff = new IUniPoolPair[](1);
        tolOff[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, tolOff);
    }

    /// @dev Borrow token0 for a year and repay: accrues token0's supply index (`L_c` for the token1 loan below) with
    /// realized backing. Returns the grown index (> RAY).
    function _growToken0Index() internal returns (uint256 grownIndex_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        int24 liqTick = IUniPoolPair(address(pair))
            .calcTickAtPrice((r1 * WAD) / r0, m0, IUniPoolPair(address(pair)).previewYieldAccumulator(true), true)
        + IUniPoolPair(address(pair)).getTickBuffer() + 6;
        token1.mint(borrower0, 5_000_000e18);
        vm.startPrank(borrower0);
        token1.approve(address(pair), type(uint256).max);
        (LoanId id,) = pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: 12_000e18, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower0,
                to: borrower0,
                callbackData: ""
            })
        );
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        // repay so the accrued interest cash is realized in the pool
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        uint256 m0Now = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 toRepay = Repay._calcAmountToRepay(loan.scaledDebt, m0Now);
        token0.mint(borrower0, toRepay + 1e18);
        vm.startPrank(borrower0);
        token0.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: id,
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
        grownIndex_ = IUniPoolPair(address(pair)).previewYieldAccumulator(false); // token0's supply index = Y for a
        // token1 loan
    }

    /// @dev The exact {UniPoolPairBorrow._calcCollateralAmount} formula, replicated for a given liquidation price.
    function _collatFor(uint128 amountOut, uint256 price, uint256 penaltyBps) internal pure returns (uint256) {
        return ((BPS + penaltyBps) * uint256(amountOut)).fullMulDivUp(price, BPS * TickMath.PRICE_DIVISOR);
    }

    /// @notice A token1 loan opened at `L_c > RAY` posts the INTEREST-ONLY collateral, and STRICTLY LESS than the
    /// `Y`-adjusted collateral the same loan would otherwise demand.
    function test_loanCollateralIsInterestOnly_notYieldInflated() public {
        uint256 lc = _growToken0Index();
        assertGt(lc, RAY, "precondition: collateral-side index grew above RAY (non-vacuous)");

        // open a token1 loan (collateral = token0, so Y = token0.supplyIndex = lc)
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m1 = IUniPoolPair(address(pair)).getInterestMultiplier1();
        uint256 y1 = IUniPoolPair(address(pair)).previewYieldAccumulator(false);
        assertEq(y1, lc, "the token1 loan's Y is the grown token0 index");
        int24 liqTick = IUniPoolPair(address(pair)).calcTickAtPrice((r0 * WAD) / r1, m1, y1, true)
            + IUniPoolPair(address(pair)).getTickBuffer() + 6;

        uint128 amountOut = 8000e18;
        token0.mint(borrower1, 5_000_000e18);
        vm.startPrank(borrower1);
        token0.approve(address(pair), type(uint256).max);
        (LoanId id,) = pair.borrowTracked(
            BorrowParams({
                isToken0: false,
                loanParams: LoanParams({
                    amountOut: amountOut, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower1,
                to: borrower1,
                callbackData: ""
            })
        );
        vm.stopPrank();

        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        uint256 penalty = IUniPoolPair(address(pair)).getLiquidationPenaltyBps();
        uint256 mNow = IUniPoolPair(address(pair)).getInterestMultiplier1();

        // INTEREST-ONLY price the pinned kernel actually uses (Y argument is inert — pass RAY): A = 1.01^tick / M
        uint256 pricePinned = IUniPoolPair(address(pair)).calcPriceAtTick(loan.tick, mNow, RAY, true);
        // the Y-ADJUSTED price the same tick would otherwise produce: A = 1.01^tick · L_c / M
        uint256 priceYadj = TickMath._calcPriceAtTick(loan.tick, OnePercentGrid.GRID).fullMulDivUp(lc, mNow);
        assertGt(priceYadj, pricePinned, "sanity: L_c > RAY makes the Y-adjusted price strictly higher");

        assertEq(
            loan.collateral, _collatFor(amountOut, pricePinned, penalty), "collateral == interest-only required amount"
        );
        assertLt(
            _collatFor(amountOut, pricePinned, penalty),
            _collatFor(amountOut, priceYadj, penalty),
            "no geometric credit: interest-only collateral < Y-adjusted collateral"
        );
    }
}
