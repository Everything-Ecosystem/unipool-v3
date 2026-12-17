// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import {
    UniPoolPairMintBurnHarness,
    deployUniPoolPairMintBurnHarness
} from "../harness/UniPoolPairMintBurnHarness.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { SideView } from "./UniPoolPairReserveBacking.t.sol";
import { MockERC20 } from "./UniPoolPairTwoLedger.t.sol";

/// @title Regression coverage for mint/burn virtual-price neutrality: if LP mints are priced off the raw pricing
/// reserve while burns redeem off the supply-index-valued reserve claim, a just-in-time LP can mint after borrower
/// interest has accrued (and been realized) and immediately burn to capture a pro-rata slice of the accrued wedge.
/// @notice The valuation basis must be consistent: mint prices each side off `reserveShares · supplyIndex / RAY` —
/// the exact claim {UniPoolPairBurn} redeems against — and gates the deposit on that same basis ratio
/// ({IUniPoolPairViews.getMintBasis}); the Curve price is kept by the supply-proportional reserve credit, not by the
/// gate. With the bases aligned, a mint→burn round trip returns at most what was deposited (net of the burn fee), so
/// no JIT minter can extract accrued interest earned before they joined. The
/// realized-interest state is seeded with the {UniPoolPairReserveBacking} `forceSupplyIndex` + physical-backing pattern
/// (the same mature-lending-pool state the reserve-floor-dust / non-lent-custody regressions drive); its reachability
/// through real borrow → warp → repay flows is proven in {UniPoolPairTwoLedgerTest}.
contract UniPoolPairMintBurnNeutralityTest is Test {
    using FixedPointMathLib for uint256;

    uint256 constant RAY = 1e27;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal attacker = address(0xA77ACC);
    address internal whale = address(0xB0B);
    address internal trader = address(0x7124DE);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    UniPoolPairMintBurnHarness internal pair;

    uint128 internal constant GENESIS = 1000e18;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairMintBurnHarness impl = deployUniPoolPairMintBurnHarness();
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

        token0.mint(owner, 1_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, GENESIS, GENESIS, lp);
        pair = UniPoolPairMintBurnHarness(address(p));

        IUniPoolPair[] memory tolOff = new IUniPoolPair[](1);
        tolOff[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, tolOff);
    }

    /// @notice Seed a REALIZED accrued-interest wedge on token0: force `supplyIndex0 = L0` (a mature lending pool where
    /// borrowers repaid accrued interest) and mint the physical token0 that backs the grown reserve claim, so the
    /// wedge `reserveShares0·L0/RAY − pricingReserve0` is physically present (payable by burn) rather than
    /// unrealized.
    function _seedRealizedWedge0(uint256 L0) internal {
        pair.forceSupplyIndex(true, L0);
        SideView memory v = pair.sideView(true);
        uint256 claim0 = (uint256(v.reserveShares) * L0) / RAY;
        uint256 have = token0.balanceOf(address(pair));
        if (claim0 > have) token0.mint(address(pair), claim0 - have);
    }

    /// @dev One side's LP-redeemable claim on the reserve pool: `reserveShares · supplyIndex / RAY` (the basis burn
    /// pays against). Read straight off the ledger.
    function _reserveClaim(bool isToken0) internal view returns (uint256 claim_) {
        SideView memory v = pair.sideView(isToken0);
        claim_ = (uint256(v.reserveShares) * v.supplyIndex) / RAY;
    }

    /// @dev The token1 leg of a deposit of `a0` token0 at the pair's mint-basis ratio (the proportionality gate).
    function _basisAmount1(uint128 a0) internal view returns (uint128 a1_) {
        (uint256 basis0, uint256 basis1) = IUniPoolPair(address(pair)).getMintBasis();
        a1_ = uint128(uint256(a0).fullMulDiv(basis1, basis0));
    }

    /// @dev Mint `a0`/`a1` as `who`, returning the minted LP amount.
    function _mintAs(address who, uint128 a0, uint128 a1) internal returns (uint256 minted_) {
        token0.mint(who, a0);
        token1.mint(who, a1);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        minted_ = pair.mint(a0, a1, who, "");
        vm.stopPrank();
    }

    /// @dev Mint `a0`/`a1` as `who`, burn the minted LP, returning the burn payout.
    function _mintThenBurn(address who, uint128 a0, uint128 a1) internal returns (uint128 out0, uint128 out1) {
        uint256 minted = _mintAs(who, a0, a1);
        vm.startPrank(who);
        (out0, out1) = pair.burn(minted, who);
        vm.stopPrank();
    }

    /// @dev Swap `amountIn` of token1 for token0 as `trader` — the next curve op after a mint, whose
    /// {UniPoolPairRepeg.tweakPrice} folds the mint's virtual-price move into `xcpProfit`.
    function _swapToken1In(uint128 amountIn) internal {
        token1.mint(trader, amountIn);
        vm.startPrank(trader);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: trader, callBackData: "" }));
        vm.stopPrank();
    }

    /// @notice The numeric round-trip check, driven on a deterministically-seeded realized-interest state:
    /// after token0 accrues a 10% supplier-interest wedge, a JIT LP that mints proportional liquidity and immediately
    /// burns must not walk away with more token0 than it deposited, and must not be net profitable across both sides.
    function test_jitMintBurnCannotExtractRealizedInterest() public {
        _seedRealizedWedge0(11 * RAY / 10); // L0 = 1.1 RAY: token0 reserve claim is 10% above its pricing reserve

        uint128 dep1 = _basisAmount1(GENESIS);
        (uint128 out0, uint128 out1) = _mintThenBurn(attacker, GENESIS, dep1);

        assertLe(out0, GENESIS, "burn returned more token0 than deposited (JIT captured realized interest)");
        assertLe(uint256(out0) + out1, uint256(GENESIS) + dep1, "JIT mint+burn was net profitable");
        // sanity: the surplus was physically present, so the interest leg was actually payable (not a no-op).
        assertGt(uint256(out0) + out1, 0, "burn paid out");
    }

    /// @notice The dilution side of the same attack: an existing LP's redeemable reserve claim (per side) must not be
    /// reduced by a JIT minter's mint→burn cycle. Over-issued LP tokens would siphon token0's realized-interest claim
    /// away from the incumbent; the incumbent is never worse off.
    function test_existingLpClaimNotDilutedByJitCycle() public {
        _seedRealizedWedge0(11 * RAY / 10);

        uint256 ts = lpOf(address(pair)).totalSupply();
        uint256 lpBal = lpOf(address(pair)).balanceOf(lp);
        uint256 lpClaim0Before = _reserveClaim(true).fullMulDiv(lpBal, ts);
        uint256 lpClaim1Before = _reserveClaim(false).fullMulDiv(lpBal, ts);

        _mintThenBurn(attacker, GENESIS, _basisAmount1(GENESIS));

        uint256 tsAfter = lpOf(address(pair)).totalSupply();
        uint256 lpClaim0After = _reserveClaim(true).fullMulDiv(lpBal, tsAfter);
        uint256 lpClaim1After = _reserveClaim(false).fullMulDiv(lpBal, tsAfter);

        assertGe(lpClaim0After + 2, lpClaim0Before, "existing LP token0 claim diluted by JIT mint+burn");
        assertGe(lpClaim1After + 2, lpClaim1Before, "existing LP token1 claim diluted by JIT mint+burn");
    }

    /// @notice The durable guardrail: for ANY accrued-interest index on token0 and ANY proportional deposit, a JIT
    /// mint→burn round trip returns at most what was deposited (net of the burn fee). This holds iff mint and burn
    /// share the supply-index valuation basis; it fails whenever mint prices off the raw reserve while a wedge exists.
    function testFuzz_jitRoundTripNeverProfits(uint256 extraIndex, uint128 depAmt) public {
        uint256 L0 = RAY + bound(extraIndex, 0, 19 * RAY); // token0 index in [RAY, 20·RAY]
        uint128 dep = uint128(bound(depAmt, 1e18, GENESIS));
        _seedRealizedWedge0(L0);

        // deposit at the mint-basis ratio so the proportionality gate passes
        uint128 dep1 = _basisAmount1(dep);

        (uint128 out0, uint128 out1) = _mintThenBurn(attacker, dep, dep1);
        assertLe(uint256(out0) + out1, uint256(dep) + dep1, "JIT round trip profited off the accrued-interest wedge");
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_jitRoundTripOfAWeiDepositNeverProfits_withBothSidesGrown(
        uint256 extraIndex0,
        uint256 extraIndex1,
        uint128 depAmt
    ) public {
        _seedRealizedWedge(true, RAY + bound(extraIndex0, 0, 19 * RAY));
        _seedRealizedWedge(false, RAY + bound(extraIndex1, 0, 19 * RAY));
        uint128 dep = uint128(bound(depAmt, 1, 1e16 - 1));
        _assertWeiRoundTripNeverProfits(dep, _basisAmount1Up(dep), false);
    }

    function test_jitRoundTripOfTheSmallestDepositThatMints_withBothSidesGrown_neverProfits() public {
        _seedRealizedWedge(true, 11 * RAY / 10);
        _seedRealizedWedge(false, 13 * RAY / 10);
        (uint256 basis0,) = IUniPoolPair(address(pair)).getMintBasis();
        uint128 dep = uint128(basis0.divUp(IUniPoolPair(address(pair)).getLPSupply()));
        assertTrue(
            _assertWeiRoundTripNeverProfits(dep, _basisAmount1Up(dep), true), "the smallest minting deposit mints"
        );
    }

    function test_jitRoundTripOfADepositOneWeiShortOfAnLpUnit_withBothSidesGrown_isRefused() public {
        _seedRealizedWedge(true, 11 * RAY / 10);
        _seedRealizedWedge(false, 13 * RAY / 10);
        (uint256 basis0,) = IUniPoolPair(address(pair)).getMintBasis();
        uint128 dep = uint128(basis0.divUp(IUniPoolPair(address(pair)).getLPSupply()) - 1);
        assertFalse(
            _assertWeiRoundTripNeverProfits(dep, _basisAmount1Up(dep), false), "a deposit under one LP unit mints"
        );
    }

    function _seedRealizedWedge(bool isToken0, uint256 index) internal {
        pair.forceSupplyIndex(isToken0, index);
        SideView memory v = pair.sideView(isToken0);
        uint256 claim = (uint256(v.reserveShares) * index) / RAY;
        MockERC20 token = isToken0 ? token0 : token1;
        uint256 have = token.balanceOf(address(pair));
        if (claim > have) token.mint(address(pair), claim - have);
    }

    function _basisAmount1Up(uint128 a0) internal view returns (uint128 a1_) {
        (uint256 basis0, uint256 basis1) = IUniPoolPair(address(pair)).getMintBasis();
        a1_ = uint128(uint256(a0).fullMulDivUp(basis1, basis0));
    }

    function _assertWeiRoundTripNeverProfits(uint128 dep0, uint128 dep1, bool burnPays)
        internal
        returns (bool minted_)
    {
        token0.mint(attacker, dep0);
        token1.mint(attacker, dep1);
        vm.startPrank(attacker);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        uint256 lpAmount;
        try pair.mint(dep0, dep1, attacker, "") returns (uint256 mintedLp) {
            lpAmount = mintedLp;
        } catch (bytes memory err) {
            vm.stopPrank();
            assertEq(
                bytes4(err),
                IUniPoolPairCore.UniPoolPairInsufficientMintedLiquidity.selector,
                "a wei deposit is refused only as minting nothing"
            );
            assertEq(_mintQuote(dep0, dep1), 0, "a wei deposit is refused only when its floored LP quote is zero");
            return false;
        }
        vm.stopPrank();
        _assertWeiBurn(lpAmount, dep0, dep1, burnPays);
        minted_ = true;
    }

    function _mintQuote(uint128 dep0, uint128 dep1) internal view returns (uint256 quote_) {
        (uint256 basis0, uint256 basis1) = IUniPoolPair(address(pair)).getMintBasis();
        uint256 supply = IUniPoolPair(address(pair)).getLPSupply();
        quote_ =
            FixedPointMathLib.min(uint256(dep0).fullMulDiv(supply, basis0), uint256(dep1).fullMulDiv(supply, basis1));
    }

    function _assertWeiBurn(uint256 lpAmount, uint128 dep0, uint128 dep1, bool burnPays) internal {
        uint128 out0;
        uint128 out1;
        vm.prank(attacker);
        if (burnPays) {
            (out0, out1) = pair.burn(lpAmount, attacker);
        } else {
            try pair.burn(lpAmount, attacker) returns (uint128 paid0, uint128 paid1) {
                (out0, out1) = (paid0, paid1);
            } catch (bytes memory err) {
                assertEq(
                    bytes4(err),
                    IUniPoolPairCore.UniPoolPairInsufficientBurnedLiquidity.selector,
                    "a wei burn is refused only as paying nothing on a side"
                );
                assertTrue(
                    _burnShareFloorsToZero(true, lpAmount) || _burnShareFloorsToZero(false, lpAmount),
                    "a wei burn is refused only while its share of a non-empty side is worth under one raw unit"
                );
                return;
            }
        }
        assertLe(out0, dep0, "a wei JIT round trip redeemed more token0 than it deposited");
        assertLe(out1, dep1, "a wei JIT round trip redeemed more token1 than it deposited");
    }

    function _burnShareFloorsToZero(bool isToken0, uint256 lpAmount) internal view returns (bool floors_) {
        SideView memory v = pair.sideView(isToken0);
        (,, uint24 burnFeePips) = IUniPoolPair(address(pair)).getFeesPips();
        uint256 numerator = lpAmount * (PIPS - burnFeePips);
        uint256 denominator = IUniPoolPair(address(pair)).getLPSupply() * PIPS;
        floors_ = (v.pricingReserve != 0 || v.reserveShares != 0)
            && uint256(v.pricingReserve).fullMulDiv(numerator, denominator) == 0
            && uint256(v.reserveShares).fullMulDiv(v.supplyIndex, RAY).fullMulDiv(numerator, denominator) == 0;
    }

    /// @notice The repeg-accounting face: pricing LP off the claim while crediting the FULL deposit to the
    /// curve makes a proportional mint at `L > RAY` grow `xcp` faster than the LP supply, so the next swap's
    /// {UniPoolPairRepeg.tweakPrice} folds the composition shift into `xcpProfit` as phantom (unearned) repeg budget
    /// (+4.76% for this exact flow pre-split). The supply-proportional reserve credit keeps the mint
    /// virtual-price-neutral: after the mint and a swap, `virtualPrice`/`xcpProfit` carry only the swap's real fee.
    function test_mintAtAccruedIndexDoesNotInflateRepegProfit() public {
        _seedRealizedWedge0(11 * RAY / 10);

        _mintAs(whale, GENESIS, _basisAmount1(GENESIS));
        _swapToken1In(1e18);

        (uint256 virtualPrice, uint256 xcpProfit) = pair.repegView();
        assertLt(xcpProfit, 1.001e18, "mint at accrued index folded phantom profit into xcpProfit");
        assertLt(virtualPrice, 1.001e18, "mint at accrued index inflated the LP virtual price");
    }

    /// @notice The surplus face: with the full deposit credited to the curve, a JIT mint→burn cycle pays its
    /// exit interest leg out of the PRE-EXISTING realized surplus (the pot backing incumbents' interest legs) while
    /// its entry parked nothing there — each cycle migrates realized-interest cash into curve depth and pushes
    /// incumbents' future interest payouts toward IOUs. The supply-proportional credit parks the entry's wedge-share
    /// leg as surplus, making the cycle surplus-neutral (the burn fee even leaves a little behind).
    function test_jitCycleDoesNotDrainRealizedSurplus() public {
        _seedRealizedWedge0(11 * RAY / 10);
        uint256 surplusBefore = pair.freeSurplus(true);
        assertGt(surplusBefore, 0, "seeded wedge is physically backed");

        _mintThenBurn(attacker, GENESIS, _basisAmount1(GENESIS));

        assertGe(
            pair.freeSurplus(true) + 2, surplusBefore, "JIT cycle drained realized-interest surplus into the curve"
        );
    }

    /// @notice The split credit's compatibility pin: at genesis index (`L == RAY`, zero wedge) the
    /// supply-proportional leg IS the whole deposit, so the reserves grow by exactly the deposited amounts —
    /// byte-identical to the pre-split behaviour.
    function test_mintAtGenesisIndexCreditsFullDepositToReserves() public {
        (uint256 reserve0Before, uint256 reserve1Before) = IUniPoolPair(address(pair)).getReserves();

        _mintAs(whale, GENESIS / 2, GENESIS / 2);

        (uint256 reserve0, uint256 reserve1) = IUniPoolPair(address(pair)).getReserves();
        assertEq(reserve0, reserve0Before + GENESIS / 2, "token0 reserve credit is not the full deposit at L == RAY");
        assertEq(reserve1, reserve1Before + GENESIS / 2, "token1 reserve credit is not the full deposit at L == RAY");
    }
}
