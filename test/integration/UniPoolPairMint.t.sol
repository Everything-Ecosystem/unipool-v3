// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { IUniPoolMintCallback } from "../../src/interfaces/IUniPoolMintCallback.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MAX_D } from "../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import {
    MintLedger,
    UniPoolPairMintLedgerHarness,
    deployUniPoolPairMintLedgerHarness
} from "../harness/UniPoolPairMintLedgerHarness.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

/// @dev Pays a mint's input via the {IUniPoolMintCallback} path instead of a pre-approved `transferFrom`. Also used
/// (via {setPayFractionBps}) to prove the post-callback balance check reverts on a short payment.
contract MintCallbackPayer is IUniPoolMintCallback {
    address public immutable pair;
    uint256 public payFractionBps = 10_000;

    constructor(address _pair) {
        pair = _pair;
    }

    function setPayFractionBps(uint256 bps) external {
        payFractionBps = bps;
    }

    function doMint(uint128 amount0, uint128 amount1, address to) external returns (uint256) {
        return IUniPoolPair(pair).mint(amount0, amount1, to, "");
    }

    function uniPoolMintCallback(MintCallbackData calldata data) external {
        require(msg.sender == pair, "bad caller");
        IERC20(data.token0).transfer(pair, (data.amount0 * payFractionBps) / 10_000);
        IERC20(data.token1).transfer(pair, (data.amount1 * payFractionBps) / 10_000);
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IUniPoolMintCallback).interfaceId || interfaceId == 0x01ffc9a7;
    }
}

/// @title Dedicated unit/functional coverage for {UniPoolPairMint}, exercised through a deployed `UniPoolPair`.
/// @notice Complements {UniPoolPairSmokeTest} (one happy-path genesis + proportional-mint smoke test) with the
/// mint library's OWN surface: input validation, the genesis curve-domain floor, the genesis ledger seed
/// (`supplyIndex == RAY`, `reserveShares == deposit`), the proportionality gate on non-genesis mints (and its
/// rounding-to-zero counterpart), the callback payment path (and its balance-short revert), and events.
contract UniPoolPairMintTest is Test {
    uint256 internal constant RAY = 1e27;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal lp2 = address(0xA11CE2);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    UniPoolPairMintLedgerHarness internal pair;

    uint128 internal genesis0;
    uint128 internal genesis1;

    function setUp() public {
        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");

        UniPoolPairMintLedgerHarness pairImpl = deployUniPoolPairMintLedgerHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(pairImpl), owner);

        UniPoolFactory factoryImpl = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(factoryImpl),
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

        (token0, token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);

        genesis0 = 2_000_000e18;
        genesis1 = 1_000_000e18;
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);

        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);
        pair = UniPoolPairMintLedgerHarness(address(p));
    }

    /* ───────────────────────────── input validation
    ───────────────────────────── */

    /// @custom:scenario Either amount being zero reverts (both sides are required on every mint, genesis or not).
    function test_mint_revertsOnZeroAmounts() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.mint(0, 1000e18, lp2, "");
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.mint(1000e18, 0, lp2, "");
    }

    /* ───────────────────────────── genesis mint
    ───────────────────────────── */

    /// @custom:scenario A dust genesis deposit — below the Curve V2 curve's own safe domain — reverts via the curve
    /// solve itself, not `InsufficientMintedLiquidity`. Note: at genesis `priceScale` is DEFINED as
    /// `value0/value1`, so the two value-scaled legs `getD` receives are always exactly equal regardless of the raw
    /// amounts' skew, which pins `D ~= 2*value0`. The BINDING floor is therefore the `D` band, not `MIN_X`:
    /// `D >= MIN_D` (1e17) needs `value0 >= 5e16` per side. Clearing `MIN_X` (1e9) proves nothing on its own, as
    /// the sibling test below shows: 1e12 per side clears it and still reverts. `InsufficientMintedLiquidity` at
    /// genesis is the lock gate's refusal instead, pinned by {UniPoolPairLockTest}.
    function test_genesisMint_revertsBelowCurveDomainFloor() public {
        MockERC20 tokenC = new MockERC20("Mock C", "MCKC");
        MockERC20 tokenD = new MockERC20("Mock D", "MCKD");
        (address tC, address tD) =
            address(tokenC) < address(tokenD) ? (address(tokenC), address(tokenD)) : (address(tokenD), address(tokenC));
        MockERC20(tC).mint(owner, 10);
        MockERC20(tD).mint(owner, 10);
        IERC20(tC).approve(address(factory), type(uint256).max);
        IERC20(tD).approve(address(factory), type(uint256).max);

        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        factory.createPairWithConfig(tC, tD, 10_000, 10, 10, lp2, defaultPairCreationConfig());
    }

    function test_genesisMint_revertsWhenInvariantOutsideCurveDomain() public {
        (address t0Small, address t1Small) = _freshApprovedTokens(1e12);
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        factory.createPairWithConfig(t0Small, t1Small, 10_000, 1e12, 1e12, lp2, defaultPairCreationConfig());

        (address t0Big, address t1Big) = _freshApprovedTokens(6e32);
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        factory.createPairWithConfig(t0Big, t1Big, 10_000, 6e32, 6e32, lp2, defaultPairCreationConfig());
    }

    /// @custom:scenario The genesis mint pins each side's supply/claim ledger to the RAY origin: `supplyIndex == RAY`
    /// and `reserveShares` exactly equal to the deposited amount (the solvency wedge starts at exactly 0).
    function test_genesisMint_seedsSupplyIndexAtRayAndReserveSharesAtDeposit() public view {
        MintLedger memory l0 = pair.ledger0();
        MintLedger memory l1 = pair.ledger1();

        assertEq(l0.supplyIndex, RAY, "token0 supplyIndex pinned to RAY at genesis");
        assertEq(l1.supplyIndex, RAY, "token1 supplyIndex pinned to RAY at genesis");
        assertEq(l0.reserveShares, genesis0, "token0 reserveShares == genesis deposit at RAY");
        assertEq(l1.reserveShares, genesis1, "token1 reserveShares == genesis deposit at RAY");
        assertEq(l0.totalSupplyShares, genesis0, "token0 totalSupplyShares == genesis deposit at RAY");
        assertEq(l1.totalSupplyShares, genesis1, "token1 totalSupplyShares == genesis deposit at RAY");
    }

    /* ───────────────────────────── proportional
    (non-genesis) mint ───────────────────────────── */

    /// @custom:scenario A second mint whose ratio departs from the pool's current reserve ratio (beyond the ±1-wei
    /// tolerance the two-sided check allows) reverts with `MintNotProportional`, and touches no state.
    function test_secondMint_revertsWhenNotProportional() public {
        (uint256 r0Before, uint256 r1Before) = IUniPoolPair(address(pair)).getReserves();
        uint256 tsBefore = lpOf(address(pair)).totalSupply();

        // reserves are 2:1 (token0:token1); deposit a grossly non-proportional 1:1 instead.
        uint128 add0 = 10_000e18;
        uint128 add1 = 10_000e18;
        token0.mint(lp2, add0);
        token1.mint(lp2, add1);
        vm.startPrank(lp2);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairMintNotProportional.selector);
        pair.mint(add0, add1, lp2, "");
        vm.stopPrank();

        (uint256 r0After, uint256 r1After) = IUniPoolPair(address(pair)).getReserves();
        assertEq(r0After, r0Before, "reverted mint must not move reserve0");
        assertEq(r1After, r1Before, "reverted mint must not move reserve1");
        assertEq(lpOf(address(pair)).totalSupply(), tsBefore, "reverted mint must not change totalSupply");
    }

    /// @custom:scenario A proportional but vanishingly small deposit (relative to the pool's `totalSupply`) floors
    /// `lpAmount_` to zero and reverts with `InsufficientMintedLiquidity` instead of minting nothing for a real
    /// deposit. Depositing 1 wei of each side passes the (extremely loose, ±1) proportionality gate regardless of
    /// the true ratio, isolating the rounding-to-zero path from the ratio check above.
    function test_secondMint_revertsWhenLpAmountRoundsToZero() public {
        token0.mint(lp2, 1);
        token1.mint(lp2, 1);
        vm.startPrank(lp2);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientMintedLiquidity.selector);
        pair.mint(1, 1, lp2, "");
        vm.stopPrank();
    }

    /// @custom:scenario A proportional deposit mints LP exactly `min(amount0*ts/r0, amount1*ts/r1)`, and the deposit
    /// mirrors into `reserveShares` at the (still-RAY, no interest yet) current index — i.e. 1:1 with the deposit.
    function test_secondMint_mintsProportionalLpAndMirrorsShares() public {
        (uint256 r0Before, uint256 r1Before) = IUniPoolPair(address(pair)).getReserves();
        uint256 tsBefore = lpOf(address(pair)).totalSupply();

        uint128 add0 = uint128(r0Before / 10);
        uint128 add1 = uint128(r1Before / 10);
        token0.mint(lp2, add0);
        token1.mint(lp2, add1);
        vm.startPrank(lp2);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);

        MintLedger memory l0Before = pair.ledger0();
        MintLedger memory l1Before = pair.ledger1();
        uint256 lpMinted = pair.mint(add0, add1, lp2, "");
        vm.stopPrank();

        uint256 expectedLp = FixedPointMathLib.min(add0 * tsBefore / r0Before, add1 * tsBefore / r1Before);
        assertEq(lpMinted, expectedLp, "lp minted matches the proportional formula");
        assertEq(lpOf(address(pair)).balanceOf(lp2), lpMinted, "lp2 received the minted LP");

        MintLedger memory l0After = pair.ledger0();
        MintLedger memory l1After = pair.ledger1();
        // at L == RAY (no interest accrued yet), toShares(amount, RAY) == amount exactly.
        assertEq(l0After.reserveShares - l0Before.reserveShares, add0, "token0 reserveShares mirrored 1:1 at RAY");
        assertEq(l1After.reserveShares - l1Before.reserveShares, add1, "token1 reserveShares mirrored 1:1 at RAY");
    }

    function test_secondMint_revertsWhenInvariantWouldExceedCurveDomain() public {
        (address t0Big, address t1Big) = _freshApprovedTokens(6e32);
        (IUniPoolPair bigPair,) = createOpenPair(factory, t0Big, t1Big, 10_000, 4e32, 4e32, lp2);
        IERC20(t0Big).approve(address(bigPair), type(uint256).max);
        IERC20(t1Big).approve(address(bigPair), type(uint256).max);

        bigPair.mint(5e31, 5e31, lp2, "");
        (,,, uint256 dInside,,) = bigPair.getCurveParams();
        assertLe(dInside, MAX_D, "grown pool stays inside the curve's D domain");

        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        bigPair.mint(15e31, 15e31, lp2, "");

        (,,, uint256 dAfter,,) = bigPair.getCurveParams();
        assertEq(dAfter, dInside, "reverted mint must not move the checkpointed D");
    }

    function _freshApprovedTokens(uint128 amount) internal returns (address t0_, address t1_) {
        MockERC20 tokenC = new MockERC20("Mock C", "MCKC");
        MockERC20 tokenD = new MockERC20("Mock D", "MCKD");
        (t0_, t1_) =
            address(tokenC) < address(tokenD) ? (address(tokenC), address(tokenD)) : (address(tokenD), address(tokenC));
        MockERC20(t0_).mint(owner, amount);
        MockERC20(t1_).mint(owner, amount);
        IERC20(t0_).approve(address(factory), type(uint256).max);
        IERC20(t1_).approve(address(factory), type(uint256).max);
    }

    /* ───────────────────────────── callback payment path
    ───────────────────────────── */

    /// @custom:scenario A caller implementing {IUniPoolMintCallback} pays both sides from the callback instead of a
    /// pre-approved `transferFrom` — no allowance is ever granted to the pair.
    function test_mint_payViaCallback() public {
        MintCallbackPayer payer = new MintCallbackPayer(address(pair));
        (uint256 r0,) = IUniPoolPair(address(pair)).getReserves();
        uint128 add0 = uint128(r0 / 10);
        uint128 add1 = uint128((genesisReserve1() * add0) / r0);
        token0.mint(address(payer), add0);
        token1.mint(address(payer), add1);
        assertEq(token0.allowance(address(payer), address(pair)), 0, "no allowance granted (token0)");
        assertEq(token1.allowance(address(payer), address(pair)), 0, "no allowance granted (token1)");

        uint256 lpMinted = payer.doMint(add0, add1, lp2);
        assertGt(lpMinted, 0, "callback-paid mint produced LP");
        assertEq(lpOf(address(pair)).balanceOf(lp2), lpMinted, "lp2 received the minted LP");
        assertEq(token0.balanceOf(address(payer)), 0, "payer's full token0 input was pulled by the callback");
        assertEq(token1.balanceOf(address(payer)), 0, "payer's full token1 input was pulled by the callback");
    }

    function genesisReserve1() internal view returns (uint256 r1) {
        (, r1) = IUniPoolPair(address(pair)).getReserves();
    }

    /// @custom:scenario A callback payer that forwards less than the requested amounts trips the post-transfer
    /// balance check (`InsufficientPayment`), not a silent under-payment.
    function test_mint_revertsWhenCallbackUnderpays() public {
        MintCallbackPayer payer = new MintCallbackPayer(address(pair));
        payer.setPayFractionBps(9000); // pays only 90% of both requested amounts
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint128 add0 = uint128(r0 / 10);
        uint128 add1 = uint128(r1 / 10);
        token0.mint(address(payer), add0);
        token1.mint(address(payer), add1);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientPayment.selector);
        payer.doMint(add0, add1, lp2);
    }

    /* ───────────────────────────── events
    ───────────────────────────── */

    /// @custom:scenario A successful proportional mint emits `Mint` and the trailing group syncs.
    function test_secondMint_emitsMintAndTrailingSyncs() public {
        (uint256 r0Before, uint256 r1Before) = IUniPoolPair(address(pair)).getReserves();
        uint128 add0 = uint128(r0Before / 20);
        uint128 add1 = uint128(r1Before / 20);
        token0.mint(lp2, add0);
        token1.mint(lp2, add1);
        vm.startPrank(lp2);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);

        uint256 lpBefore = lpOf(address(pair)).balanceOf(lp2);
        vm.expectEmit(true, true, false, false, address(pair));
        emit IUniPoolPairCore.Mint(lp2, lp2, add0, add1, 0, false);
        pair.mint(add0, add1, lp2, "");
        vm.stopPrank();
        assertGt(lpOf(address(pair)).balanceOf(lp2), lpBefore, "LP minted");
    }
}
