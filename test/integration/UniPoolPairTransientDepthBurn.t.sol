// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, LoanParams, TickGrid } from "../../src/UniPoolTypes.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";
import { SpotReadingPair, deploySpotReadingPair } from "../harness/SpotReadingPair.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";

contract TransientLiquidityBorrower is IUniPoolFlashBorrower {
    error TransientLiquidityBorrowerRangeFull(uint256 unfilled);

    IUniPoolPair internal immutable PAIR;
    IERC20 internal immutable TOKEN1;

    uint128 internal _mint0;
    uint128 internal _mint1;
    uint256 internal _total;
    int24 internal _firstTick;
    int24 internal _rangeUpper;

    constructor(IUniPoolPair pair, IERC20 token0, IERC20 token1) {
        PAIR = pair;
        TOKEN1 = token1;
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
    }

    function mint(uint128 amount0, uint128 amount1) external {
        PAIR.mint(amount0, amount1, address(this), "");
    }

    function borrowAcrossAndBurn(uint256 total, int24 firstTick, int24 rangeUpper) external {
        borrowAcross(total, firstTick, rangeUpper);
        _burnAll();
    }

    function mintBorrowBurnInFlash(
        uint256 flashAmount,
        uint128 amount0,
        uint128 amount1,
        uint256 total,
        int24 firstTick,
        int24 rangeUpper
    ) external {
        (_mint0, _mint1, _total, _firstTick, _rangeUpper) = (amount0, amount1, total, firstTick, rangeUpper);
        PAIR.flashLoan(address(TOKEN1), flashAmount, "");
    }

    function onUniPoolFlashLoan(address, uint256, uint256, bytes calldata) external {
        PAIR.mint(_mint0, _mint1, address(this), "");
        borrowAcross(_total, _firstTick, _rangeUpper);
        _burnAll();
    }

    function borrowAcross(uint256 total, int24 firstTick, int24 rangeUpper) public {
        uint256 remaining = total;
        for (int24 tick = firstTick; remaining != 0 && tick < rangeUpper; ++tick) {
            (uint256 onTick, uint256 inRange) = PAIR.getAvailableBorrow(tick, true);
            uint256 take = FixedPointMathLib.min(remaining, FixedPointMathLib.min(onTick, inRange));
            if (take == 0) continue;
            PAIR.borrow(
                BorrowParams({
                    isToken0: true,
                    loanParams: LoanParams({
                        amountOut: uint128(take), liquidationTick: tick, maxCollateralIn: type(uint128).max
                    }),
                    owner: address(this),
                    to: address(this),
                    callbackData: ""
                })
            );
            remaining -= take;
        }
        require(remaining == 0, TransientLiquidityBorrowerRangeFull(remaining));
    }

    function _burnAll() internal {
        PAIR.burn(lpOf(address(PAIR)).balanceOf(address(this)), address(this));
    }
}

contract UniPoolPairTransientDepthBurnTest is Test {
    using FixedPointMathLib for uint256;

    uint256 internal constant MINT_FACTOR = 50;
    uint128 internal constant GENESIS0 = 2_000_000e18;
    uint128 internal constant GENESIS1 = 1_000_000e18;
    uint256 internal constant COLLATERAL_BUDGET = 50_000_000e18;
    uint256 internal constant HONEST_BURN = 1e18;

    struct Probe {
        uint256 honestRangeCap;
        uint256 honestSideCap;
        uint256 inflatedRangeCap;
        uint256 borrowed;
        uint256 lpMinted;
        uint256 reserve0;
        uint256 reserve1;
    }

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);

    MockERC20Flex internal token0;
    MockERC20Flex internal token1;
    UniPoolFactory internal factory;
    IUniPoolPair internal pair;
    SpotReadingPair internal spotPair;
    TransientLiquidityBorrower internal attacker;

    int24 internal probeTick;
    int24 internal probeRangeUpper;
    uint256 internal probeFlash;
    uint128 internal probeMint0;
    uint128 internal probeMint1;

    function setUp() public {
        MockERC20Flex a = new MockERC20Flex("Mock A", "MCKA", 18);
        MockERC20Flex b = new MockERC20Flex("Mock B", "MCKB", 18);
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deploySpotReadingPair()), owner);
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
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        token0.mint(owner, GENESIS0);
        token1.mint(owner, GENESIS1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (pair,) = createOpenPair(factory, address(token0), address(token1), OnePercentGrid.TIER, GENESIS0, GENESIS1, lp);
        spotPair = SpotReadingPair(address(pair));
        attacker = new TransientLiquidityBorrower(pair, IERC20(address(token0)), IERC20(address(token1)));
    }

    function test_burn_ofATransientMintRevertsAfterABorrowItSizedOnTheCurveModel() public {
        _assertTransientMintCannotLeave(false);
    }

    function test_burn_ofATransientMintRevertsAfterBorrowsItSizedOverTwoRangesOnTheCurveModel() public {
        _assertTransientMintCannotLeave(true);
    }

    function test_flashLoan_callbackThatMintsBorrowsAndBurnsRevertsOnTheCurveModel() public {
        _assertFlashedMintCannotLeave();
    }

    function _assertTransientMintCannotLeave(bool twoRanges) internal {
        Probe memory probe = _openProbe(twoRanges);
        (uint128 mint0, uint128 mint1) = _proportionalDeposit(MINT_FACTOR);
        token0.mint(address(attacker), mint0);
        token1.mint(address(attacker), mint1 + COLLATERAL_BUDGET);
        attacker.mint(mint0, mint1);
        probe.lpMinted = lpOf(address(pair)).balanceOf(address(attacker));
        (, probe.inflatedRangeCap) = pair.getAvailableBorrow(probeTick, true);
        uint256 ceiling = twoRanges ? probe.honestSideCap : probe.inflatedRangeCap.min(probe.honestSideCap);
        probe.borrowed = _bisect(_borrowPasses, ceiling);
        assertGt(probe.borrowed, 10 * probe.honestRangeCap, "the transient depth admits over 10x the honest range");
        assertTrue(_lpBurnPasses(HONEST_BURN), "no earlier call of this transaction closed the burn");
        (probe.reserve0, probe.reserve1) = pair.getReserves();

        vm.expectRevert(IUniPoolPairCore.UniPoolPairBurnAfterDebt.selector);
        attacker.borrowAcrossAndBurn(probe.borrowed, probeTick, probeRangeUpper);

        assertEq(lpOf(address(pair)).balanceOf(address(attacker)), probe.lpMinted, "the transient LP never left");
        _assertNothingBorrowed(probe);
    }

    function _assertFlashedMintCannotLeave() internal {
        Probe memory probe = _openProbe(false);
        (probeMint0, probeMint1) = _proportionalDeposit(MINT_FACTOR);
        probeFlash = pair.maxFlashLoan(address(token1));
        token0.mint(address(attacker), probeMint0);
        token1.mint(address(attacker), probeMint1 + COLLATERAL_BUDGET - probeFlash);
        probe.inflatedRangeCap = _rangeCapAfterMint();
        probe.borrowed = _bisect(_borrowPassesAfterMint, probe.inflatedRangeCap.min(probe.honestSideCap));
        assertGt(probe.borrowed, 10 * probe.honestRangeCap, "the flashed depth admits over 10x the honest range");
        assertTrue(_lpBurnPasses(HONEST_BURN), "no earlier call of this transaction closed the burn");
        (probe.reserve0, probe.reserve1) = pair.getReserves();

        vm.expectRevert(IUniPoolPairCore.UniPoolPairBurnAfterDebt.selector);
        attacker.mintBorrowBurnInFlash(probeFlash, probeMint0, probeMint1, probe.borrowed, probeTick, probeRangeUpper);

        assertEq(lpOf(address(pair)).balanceOf(address(attacker)), 0, "the flashed mint rolled back");
        _assertNothingBorrowed(probe);
    }

    function _openProbe(bool twoRanges) internal returns (Probe memory probe_) {
        probeTick = _lowestAdmissibleTick0();
        (uint64 lnBase,,, uint16 rangeSize) = pair.getTickGrid();
        TickGrid grid = TickMath._buildGrid(lnBase, rangeSize);
        (, probeRangeUpper) = Ticks._calcTickRangeBounds(probeTick, grid);
        if (twoRanges) probeRangeUpper += int24(uint24(rangeSize));
        (, probe_.honestRangeCap) = pair.getAvailableBorrow(probeTick, true);
        probe_.honestSideCap = pair.getSideCap(true);
    }

    function _assertNothingBorrowed(Probe memory probe) internal view {
        assertEq(pair.getTotalBorrowed0(), 0, "no loan stayed open");
        (uint256 reserve0, uint256 reserve1) = pair.getReserves();
        assertEq(reserve0, probe.reserve0, "token0 reserve unchanged");
        assertEq(reserve1, probe.reserve1, "token1 reserve unchanged");
        _assertPoolNotShort(true);
        _assertPoolNotShort(false);
    }

    function _assertPoolNotShort(bool isToken0) internal view {
        (uint128 orderBalance, uint128 collateralBalance, uint128 supplyBalance,,, uint256 fillClaimsOwed) =
            pair.getSideLedger(isToken0);
        uint256 senior = uint256(orderBalance) + collateralBalance + supplyBalance + fillClaimsOwed
            + pair.getRealizedFeeReserve(isToken0);
        assertGe((isToken0 ? token0 : token1).balanceOf(address(pair)), senior, "the pool is short");
    }

    function _bisect(function(uint256) internal returns (bool) passes, uint256 hi) internal returns (uint256 lo_) {
        if (hi == 0 || passes(hi)) return hi;
        uint256 bad = hi;
        while (bad - lo_ > bad / 1e6 + 1) {
            uint256 mid = (lo_ + bad) / 2;
            if (passes(mid)) lo_ = mid;
            else bad = mid;
        }
    }

    function _borrowPasses(uint256 total) internal returns (bool ok_) {
        uint256 snapshot = vm.snapshotState();
        try attacker.borrowAcross(total, probeTick, probeRangeUpper) {
            ok_ = true;
        } catch { }
        vm.revertToStateAndDelete(snapshot);
    }

    function _borrowPassesAfterMint(uint256 total) internal returns (bool ok_) {
        uint256 snapshot = vm.snapshotState();
        token1.mint(address(attacker), probeFlash);
        attacker.mint(probeMint0, probeMint1);
        try attacker.borrowAcross(total, probeTick, probeRangeUpper) {
            ok_ = true;
        } catch { }
        vm.revertToStateAndDelete(snapshot);
    }

    function _lpBurnPasses(uint256 lpAmount) internal returns (bool ok_) {
        uint256 snapshot = vm.snapshotState();
        vm.prank(lp);
        try pair.burn(lpAmount, lp) {
            ok_ = true;
        } catch { }
        vm.revertToStateAndDelete(snapshot);
    }

    function _rangeCapAfterMint() internal returns (uint256 rangeCap_) {
        uint256 snapshot = vm.snapshotState();
        token1.mint(address(attacker), probeFlash);
        attacker.mint(probeMint0, probeMint1);
        (, rangeCap_) = pair.getAvailableBorrow(probeTick, true);
        vm.revertToStateAndDelete(snapshot);
    }

    function _lowestAdmissibleTick0() internal view returns (int24 tick_) {
        tick_ = pair.calcTickAtPrice(
            uint256(1e18).divWadUp(spotPair.spotWad()),
            pair.getInterestMultiplier0(),
            pair.previewYieldAccumulator(true),
            true
        );
        (uint256 onTick,) = pair.getAvailableBorrow(tick_, true);
        for (uint256 i; onTick == 0 && i < 64; ++i) {
            ++tick_;
            (onTick,) = pair.getAvailableBorrow(tick_, true);
        }
        assertGt(onTick, 0, "an admissible tick exists");
    }

    function _proportionalDeposit(uint256 factor) internal view returns (uint128 amount0_, uint128 amount1_) {
        (uint256 basis0, uint256 basis1) = pair.previewMintBasis();
        (amount0_, amount1_) = (uint128(basis0 * factor), uint128(basis1 * factor));
    }
}
