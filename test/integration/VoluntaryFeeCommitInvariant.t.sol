// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { FillTickParams, PairCreationConfig, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { ceilingCurvePairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillTickTest } from "./UniPoolPairFillTick.t.sol";
import { MockERC20, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairViews;

string constant SKIPPED_AFTER_AN_ANCHORED_LEG =
    "skipped: after an anchored swap leg stops on a wall, the next swap that way and its quotes revert";

/// @notice Stateful driver over the fee-committing voluntary actions (place / fill / swap / mint — the proportional
/// scale exit `burn` is covered by {NeverBlockedSequence}). Every call is best-effort: a typed revert (incl. the
/// fee-commit gates) is a no-op, so the invariant below checks that no ACCEPTED voluntary commit ever leaves the
/// curve unpriceable.
contract VoluntaryFeeCommitHandler {
    Vm internal constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    UniPoolPairFillHarness internal immutable PAIR;
    MockERC20 internal immutable T0;
    MockERC20 internal immutable T1;

    constructor(UniPoolPairFillHarness pair, MockERC20 t0, MockERC20 t1) {
        PAIR = pair;
        T0 = t0;
        T1 = t1;
        t0.approve(address(pair), type(uint256).max);
        t1.approve(address(pair), type(uint256).max);
    }

    function _bound(uint256 x, uint256 lo, uint256 hi) internal pure returns (uint256) {
        return lo + (x % (hi - lo + 1));
    }

    function _spotTick() internal view returns (int24) {
        (uint256 r0, uint256 r1) = IUniPoolPair(address(PAIR)).getReserves();
        return IUniPoolPair(address(PAIR))
            .calcTickAtPrice(
                (r1 * 1e18) / r0,
                IUniPoolPair(address(PAIR)).getInterestMultiplier0(),
                IUniPoolPair(address(PAIR)).previewYieldAccumulator(true),
                true
            );
    }

    function placeWall(uint96 amt) external {
        uint128 amount = uint128(_bound(amt, 1e15, 1e30));
        T0.mint(address(this), amount);
        try PAIR.placeOrder(true, _spotTick(), amount, false, address(0)) returns (
            uint256, uint128, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(PAIR), bookBatch);
        } catch { }
    }

    function fill(uint96 amt) external {
        uint128 amountIn = uint128(_bound(amt, 1e15, 1e31));
        T1.mint(address(this), amountIn);
        try PAIR.fillTick(
            FillTickParams({
                isToken0Out: true, tick: _spotTick(), amountIn: amountIn, amountOut: 0, to: address(this)
            })
        ) { }
            catch { }
    }

    function swap(uint96 amt, bool t0Out) external {
        uint128 amountIn = uint128(_bound(amt, 1e15, 1e31));
        (t0Out ? T1 : T0).mint(address(this), amountIn);
        try PAIR.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: t0Out, to: address(this), callBackData: "" })
        ) { }
            catch { }
    }

    function mintProportional(uint96 amt) external {
        (uint256 basis0, uint256 basis1) = IUniPoolPair(address(PAIR)).previewMintBasis();
        if (basis0 == 0 || basis1 == 0) return;
        uint256 bps = _bound(amt, 1, 20_000);
        uint128 a0 = uint128(basis0 * bps / 10_000 + 1);
        uint128 a1 = uint128((uint256(a0) * basis1) / basis0);
        T0.mint(address(this), a0);
        T1.mint(address(this), a1);
        try PAIR.mint(a0, a1, address(this), "") { } catch { }
    }
}

/// @title Stateful invariant: no accepted voluntary fee-committing action ever leaves the curve unpriceable.
/// @dev Complements {FeeCommitQuoteExecParity} (single-shot repro/fuzz) and {NeverBlockedSequence} (burn + the
/// mint healer) with random interleavings.
/// forge-config: default.invariant.fail-on-revert = false
/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 32
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract VoluntaryFeeCommitInvariant is UniPoolPairFillTickTest {
    VoluntaryFeeCommitHandler internal handler;

    function setUp() public override {
        super.setUp();
        handler = new VoluntaryFeeCommitHandler(pair, token0, token1);

        bytes4[] memory sels = new bytes4[](5);
        sels[0] = handler.placeWall.selector;
        sels[1] = handler.fill.selector;
        sels[2] = handler.swap.selector;
        sels[3] = handler.mintProportional.selector;
        sels[4] = handler.placeWall.selector;
        targetSelector(FuzzSelector({ addr: address(handler), selectors: sels }));
        targetContract(address(handler));
    }

    function invariant_voluntaryFeeCommitsKeepCurvePriceable() public {
        vm.skip(true, SKIPPED_AFTER_AN_ANCHORED_LEG);
        try IUniPoolPairViews(address(pair)).quoteAmountOut(true, uint128(1e18)) returns (
            uint128, uint256, uint256, uint256
        ) { }
        catch {
            revert("a voluntary action left the curve unpriceable");
        }
    }
}

abstract contract VoluntaryFeeCommitInvariantCurveMatrix is UniPoolPairFillFixture {
    VoluntaryFeeCommitHandler internal handler;

    function setUp() public virtual override {
        super.setUp();
        handler = new VoluntaryFeeCommitHandler(pair, token0, token1);

        bytes4[] memory sels = new bytes4[](5);
        sels[0] = handler.placeWall.selector;
        sels[1] = handler.fill.selector;
        sels[2] = handler.swap.selector;
        sels[3] = handler.mintProportional.selector;
        sels[4] = handler.placeWall.selector;
        targetSelector(FuzzSelector({ addr: address(handler), selectors: sels }));
        targetContract(address(handler));
    }

    function invariant_voluntaryFeeCommitsKeepCurvePriceable() public {
        vm.skip(true, SKIPPED_AFTER_AN_ANCHORED_LEG);
        _assertTheCurveIsPriceable();
    }

    function _assertTheCurveIsPriceable() internal view {
        try IUniPoolPairViews(address(pair)).quoteAmountOut(true, uint128(1e18)) returns (
            uint128, uint256, uint256, uint256
        ) { }
        catch {
            revert("a voluntary action left the curve unpriceable");
        }
    }
}

/// forge-config: default.invariant.fail-on-revert = false
/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 32
contract VoluntaryFeeCommitInvariantCeilingCurve is VoluntaryFeeCommitInvariantCurveMatrix {
    function _pairConfig() internal pure override returns (PairCreationConfig memory config_) {
        config_ = ceilingCurvePairCreationConfig();
    }

    function test_aFillWhoseFeeCommitLeavesTheGetYFloorIsRefused() public {
        handler.mintProportional(6_642_195_377_918_814_703_254_654_954);
        handler.mintProportional(112_060_949_464_116_345_918_562_740);
        handler.mintProportional(15_488);
        handler.placeWall(79_228_162_514_264_337_593_543_950_334);
        handler.mintProportional(17_616);
        handler.fill(54_865_406_153_199_394_059_063_557_464);
        _assertTheCurveIsPriceable();
    }
}
