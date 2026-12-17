// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import { Test, stdError } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolSwapCallback } from "../../src/interfaces/IUniPoolSwapCallback.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

/// @dev Local mirror of OpenZeppelin's transient-guard error, for selector matching in expectRevert.
error ReentrancyGuardReentrantCall();

/// @dev Flashes token0, swaps the WHOLE flashed amount token0->token1 (paying the swap input via the swap callback
/// with the flashed tokens - a plain transfer, NOT a re-entrant accounting op), then repays the flash from its OWN
/// pre-funded token0. Net for the actor: -X own token0, +swapOut token1 - identical to a real-funds swap of X.
contract LegitSwapComposer is IUniPoolFlashBorrower, IERC165, IUniPoolSwapCallback {
    IUniPoolPair internal immutable PAIR;

    constructor(IUniPoolPair pair) {
        PAIR = pair;
    }

    function flash(IUniPoolPair initPair, address initToken, uint256 initAmount) external {
        initPair.flashLoan(initToken, initAmount, "");
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        PAIR.swap(
            SwapParams({
                amountIn: uint128(amount),
                amountOut: 0,
                isToken0Out: false, // token0 IN, token1 OUT
                to: address(this),
                callBackData: ""
            })
        );
        IERC20(token).approve(address(PAIR), amount + fee); // repay the flash from pre-funded own token0
    }

    function uniPoolSwapCallback(IERC20 token, uint128 amount, bytes calldata) external {
        token.transfer(msg.sender, amount); // pay the swap input with the flashed tokens (plain transfer - allowed)
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IUniPoolSwapCallback).interfaceId || id == type(IERC165).interfaceId;
    }
}

/// @dev THE double-count attack: inside a swap's callback (where the swap has read balanceBefore but not yet checked
/// its exact-delta receipt), re-enter `lend` so ONE physical inflow is counted BOTH as the swap payment AND as a
/// senior supplyBalance claim. This MUST revert - the swap holds the pair's reentrancy guard across its callback.
contract DoubleCountAttacker is IUniPoolFlashBorrower, IERC165, IUniPoolSwapCallback {
    IUniPoolPair internal immutable PAIR;

    constructor(IUniPoolPair pair) {
        PAIR = pair;
    }

    function flash(IUniPoolPair initPair, address initToken, uint256 initAmount) external {
        initPair.flashLoan(initToken, initAmount, "");
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        PAIR.swap(
            SwapParams({
                amountIn: uint128(amount), amountOut: 0, isToken0Out: false, to: address(this), callBackData: ""
            })
        );
        IERC20(token).approve(address(PAIR), amount + fee);
    }

    function uniPoolSwapCallback(IERC20 token, uint128 amount, bytes calldata) external {
        // ATTACK: spoof the swap's payment with a nested lend - reverts ReentrancyGuardReentrantCall (swap holds guard)
        token.approve(msg.sender, amount);
        PAIR.lendAssets(true, amount, address(0));
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IUniPoolSwapCallback).interfaceId || id == type(IERC165).interfaceId;
    }
}

/// @dev SEQUENTIAL same-pair re-entry (level 0->1, straight from the flash callback, run to completion): lend the
/// flashed tokens during the callback, then repay the flash from the mock's OWN pre-funded capital. This is a legit
/// composition (a lend funded by the actor, wrapped in a flash) and must SUCCEED - the double-count needs NESTING
/// inside a callback-bearing op, which this never does.
contract SequentialLendComposer is IUniPoolFlashBorrower {
    IUniPoolPair internal immutable PAIR;

    constructor(IUniPoolPair pair) {
        PAIR = pair;
    }

    function flash(IUniPoolPair initPair, address initToken, uint256 initAmount) external {
        initPair.flashLoan(initToken, initAmount, "");
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        IERC20(token).approve(address(PAIR), type(uint256).max);
        PAIR.lendAssets(true, uint128(amount), address(0)); // sequential re-entry from the flash callback - allowed
        IERC20(token).approve(address(PAIR), amount + fee); // repay the flash from the mock's own capital
    }
}

/// @dev Attempts a NESTED flash on the same pair during the callback - must revert UniPoolPairFlashNested.
contract NestedFlasher is IUniPoolFlashBorrower {
    IUniPoolPair internal immutable PAIR;

    constructor(IUniPoolPair pair) {
        PAIR = pair;
    }

    function flash(IUniPoolPair initPair, address initToken, uint256 initAmount) external {
        initPair.flashLoan(initToken, initAmount, "");
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256, bytes calldata) external {
        PAIR.flashLoan(token, amount, ""); // nested flash -> reverts
    }
}

/// @dev Re-enters the NON-callback-bearing mutators (updateState / distributeProtocolFees / liquidate) on the source
/// pair during the flash callback. These were FROZEN under the old coarse guard; now they are re-enterable and
/// value-neutral. Restores the deleted-test coverage of "the source pair is no longer frozen".
contract NonCallbackOpsReentrant is IUniPoolFlashBorrower {
    IUniPoolPair internal immutable PAIR;

    constructor(IUniPoolPair pair) {
        PAIR = pair;
    }

    function flash(IUniPoolPair initPair, address initToken, uint256 initAmount) external {
        initPair.flashLoan(initToken, initAmount, "");
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        PAIR.updateState(); // was frozen under the coarse guard; now allowed mid-flash
        PAIR.distributeProtocolFees(); // value-neutral (pays a senior obligation; deficit-neutral)
        PAIR.liquidate(); // no liquidatable loans -> empty result, no revert
        IERC20(token).approve(address(PAIR), amount + fee);
    }
}

/// @dev Re-enters ONLY `distributeProtocolFees` from the flash callback, isolating the senior-obligation TRANSFER
/// from the other non-callback mutators.
contract FeeDistributorReentrant is IUniPoolFlashBorrower {
    IUniPoolPair internal immutable PAIR;

    constructor(IUniPoolPair pair) {
        PAIR = pair;
    }

    function flash(IUniPoolPair initPair, address initToken, uint256 initAmount) external {
        initPair.flashLoan(initToken, initAmount, "");
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        PAIR.distributeProtocolFees();
        IERC20(token).approve(address(PAIR), amount + fee);
    }
}

/// @dev The canonical flash price-manipulation shape: flash token0, swap it to token1, swap the token1 straight back
/// to token0, then repay the flash. Two swap fees are paid, so the round trip is a strict LOSS to the actor and the
/// junior reserve KEEPS the fees - no junior/LP value can be extracted by moving the curve and unwinding.
contract RoundTripSwapper is IUniPoolFlashBorrower, IERC165, IUniPoolSwapCallback {
    IUniPoolPair internal immutable PAIR;
    IERC20 internal immutable T1;

    constructor(IUniPoolPair pair, IERC20 t1) {
        PAIR = pair;
        T1 = t1;
    }

    function flash(IUniPoolPair initPair, address initToken, uint256 initAmount) external {
        initPair.flashLoan(initToken, initAmount, "");
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        // swap1: token0 -> token1 (pay the flashed token0 via the callback)
        PAIR.swap(
            SwapParams({
                amountIn: uint128(amount), amountOut: 0, isToken0Out: false, to: address(this), callBackData: ""
            })
        );
        // swap2: token1 -> token0 (pay back the exact token1 just received)
        uint128 got1 = uint128(T1.balanceOf(address(this)));
        PAIR.swap(SwapParams({ amountIn: got1, amountOut: 0, isToken0Out: true, to: address(this), callBackData: "" }));
        IERC20(token).approve(address(PAIR), amount + fee); // repay flash (from round-trip proceeds + own buffer)
    }

    function uniPoolSwapCallback(IERC20 token, uint128 amount, bytes calldata) external {
        token.transfer(msg.sender, amount);
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IUniPoolSwapCallback).interfaceId || id == type(IERC165).interfaceId;
    }
}

contract UniPoolPairFlashComposeTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);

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
        // enable lending on the token0 side so lend/unlend re-entry is reachable
        vm.prank(address(factory));
        pair.setLendFactor(true, 10_000);
    }

    /// @dev Full pool-state fingerprint: physical balances + BOTH sides' entire supply/order/curve ledgers.
    function _poolStateHash() internal view returns (bytes32) {
        return keccak256(
            abi.encode(token0.balanceOf(address(pair)), token1.balanceOf(address(pair)), pair.ledger0(), pair.ledger1())
        );
    }

    /// @notice EQUIVALENCE: a flash-wrapped swap leaves the pool in the EXACT state a standalone real-funds swap
    /// would, and the actor's output is identical - the flash confers ZERO advantage. Proves "flash == real funds".
    function test_equivalence_flashWrappedSwap_matchesStandalone() public {
        uint128 x = 10_000e18;
        uint256 snap = vm.snapshotState();

        // scenario A - a plain user swaps x token0 -> token1 with real funds
        address user = address(0xB0B);
        token0.mint(user, x);
        vm.startPrank(user);
        token0.approve(address(pair), x);
        pair.swap(SwapParams({ amountIn: x, amountOut: 0, isToken0Out: false, to: user, callBackData: "" }));
        vm.stopPrank();
        bytes32 stateA = _poolStateHash();
        uint256 userOut = token1.balanceOf(user);

        vm.revertToState(snap);

        // scenario B - flash x token0, swap it (pay via the swap callback), repay the flash from pre-funded own x
        LegitSwapComposer mock = new LegitSwapComposer(IUniPoolPair(address(pair)));
        token0.mint(address(mock), x); // own capital to repay the flash after the swap consumes the flashed x
        mock.flash(IUniPoolPair(address(pair)), address(token0), x);
        bytes32 stateB = _poolStateHash();
        uint256 mockOut = token1.balanceOf(address(mock));

        assertEq(stateB, stateA, "pool state after flash-wrapped swap == standalone swap (flash adds nothing)");
        assertEq(mockOut, userOut, "actor swap output identical - no advantage extracted from the flash");
    }

    /// @notice THE double-count attack (swap callback re-enters lend to spoof the payment) REVERTS on the reentrancy
    /// guard the callback-bearing swap still holds. The attacker is fully funded, so ONLY the guard stops it - proving
    /// the delta-check ops are protected even though flashLoan itself no longer holds the coarse guard.
    function test_doubleCount_lendNestedInSwapCallback_reverts() public {
        DoubleCountAttacker attacker = new DoubleCountAttacker(IUniPoolPair(address(pair)));
        token0.mint(address(attacker), 10_000e18); // funded: the revert is the GUARD, not a shortfall
        vm.expectRevert(ReentrancyGuardReentrantCall.selector);
        attacker.flash(IUniPoolPair(address(pair)), address(token0), 10_000e18);
    }

    /// @notice SEQUENTIAL same-pair re-entry (lend straight from the flash callback, run to completion) SUCCEEDS and
    /// leaves a real supply position funded by the actor's own capital. This is the legit compose path - only NESTING
    /// inside another op's callback (the attack above) is blocked. The pool is left no worse than before.
    function test_compose_sequentialLendDuringFlash_succeeds() public {
        uint128 x = 10_000e18;
        SequentialLendComposer mock = new SequentialLendComposer(IUniPoolPair(address(pair)));
        token0.mint(address(mock), x); // own capital to repay the flash after the flashed x is lent
        uint256 before0 = token0.balanceOf(address(pair));
        uint256 supplyBefore = pair.ledger0().supplyBalance;

        mock.flash(IUniPoolPair(address(pair)), address(token0), x);

        // the actor lent x funded by its own capital (flash out/in cancelled); pool gained exactly that
        assertEq(token0.balanceOf(address(pair)), before0 + x, "pool token0 grew by the actor-funded lend");
        assertEq(pair.ledger0().supplyBalance, supplyBefore + x, "a real supply position of x remains");
    }

    /// @notice A NESTED flash on the same pair during the callback reverts with UniPoolPairFlashNested.
    function test_compose_nestedFlash_reverts() public {
        NestedFlasher mock = new NestedFlasher(IUniPoolPair(address(pair)));
        token0.mint(address(mock), 10_000e18);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairFlashNested.selector);
        mock.flash(IUniPoolPair(address(pair)), address(token0), 10_000e18);
    }

    /// @notice A same-pair swap DURING a flash succeeds and moves the curve exactly as a standalone swap would -
    /// same-pair composition is enabled, not frozen (contrast with the pre-relaxation "source frozen" behavior).
    function test_compose_samePairSwapDuringFlash_succeeds() public {
        uint128 x = 25_000e18;
        LegitSwapComposer mock = new LegitSwapComposer(IUniPoolPair(address(pair)));
        token0.mint(address(mock), x);
        uint256 reserve1Before = pair.ledger1().pricingReserve;

        mock.flash(IUniPoolPair(address(pair)), address(token0), x);

        assertGt(token1.balanceOf(address(mock)), 0, "received token1 out of the same-pair swap mid-flash");
        assertLt(pair.ledger1().pricingReserve, reserve1Before, "the curve moved - a real same-pair swap executed");
    }

    /// @notice The NON-callback-bearing mutators (updateState / distributeProtocolFees / liquidate) are re-enterable on
    /// the source pair DURING a flash (they were frozen under the old coarse guard) and are value-neutral: the flash
    /// completes and the pair's balances are restored to the wei. Restores the coverage of the two deleted tests.
    /// SCOPE: re-enterability here is bounded by what the flash LEAVES BEHIND, not by the flash credit — the credit
    /// is a gate read only, while the senior transfer paths read the raw balance. This fixture has an EMPTY realized
    /// fee pot, so `distributeProtocolFees` moves nothing and the claim is unconditional as written. With a booked
    /// pot the bound bites at exactly `balanceOf - realizedFeeReserve`
    /// ({test_compose_feeDistributionDuringFlash_boundaryIsTheFeePot}).
    function test_compose_nonCallbackOpsReenterableDuringFlash_succeeds() public {
        NonCallbackOpsReentrant mock = new NonCallbackOpsReentrant(IUniPoolPair(address(pair)));
        token0.mint(address(mock), 10_000e18); // buffer to repay the flash
        uint256 before0 = token0.balanceOf(address(pair));
        uint256 before1 = token1.balanceOf(address(pair));

        mock.flash(IUniPoolPair(address(pair)), address(token0), 10_000e18);

        // updateState/distributeProtocolFees/liquidate ran mid-flash without reverting and moved no value
        assertEq(token0.balanceOf(address(pair)), before0, "token0 restored to the wei (value-neutral ops)");
        assertEq(token1.balanceOf(address(pair)), before1, "token1 untouched");
    }

    /// @notice The re-entry claim above holds only while the flash LEAVES THE REALIZED FEE POT BEHIND. The flash
    /// credit ({UniPoolPairUtils._setFlashOutstanding}) is added back by {UniPoolPairClaim._backingBalance}, which is
    /// a GATE read; every senior TRANSFER path reads the raw balance instead, and `maxFlashLoan` takes no senior
    /// haircut, so the pot itself is flashable and the raw `safeTransfer` then has nothing to pay from. The boundary
    /// is exactly the pot, to the wei. Nothing is lost — the frame is repaid-or-revert — but the re-entrant senior
    /// op is unexecutable for its width, which is narrower than the unqualified claim above.
    function test_compose_feeDistributionDuringFlash_boundaryIsTheFeePot() public {
        address user = address(0xB0B);
        token0.mint(user, 100_000e18);
        vm.startPrank(user);
        token0.approve(address(pair), 100_000e18);
        pair.swap(SwapParams({ amountIn: 100_000e18, amountOut: 0, isToken0Out: false, to: user, callBackData: "" }));
        vm.stopPrank();

        Ledger memory l0 = pair.ledger0();
        assertEq(l0.unrealizedInterestCut, 0, "fixture: no loans, so the whole booked pot is realized");
        uint256 pot = l0.protocolFeesAccumulated;
        assertGt(pot, 0, "fixture: the swap booked a realized token0 protocol fee");

        uint256 balance = token0.balanceOf(address(pair));
        uint256 snap = vm.snapshotState();

        FeeDistributorReentrant atFloor = new FeeDistributorReentrant(IUniPoolPair(address(pair)));
        token0.mint(address(atFloor), balance);
        atFloor.flash(IUniPoolPair(address(pair)), address(token0), balance - pot);
        assertEq(token0.balanceOf(feeCollector), pot, "at the boundary the pot is still present and gets paid");

        vm.revertToState(snap);

        FeeDistributorReentrant overFloor = new FeeDistributorReentrant(IUniPoolPair(address(pair)));
        token0.mint(address(overFloor), balance);
        vm.expectRevert(stdError.arithmeticError); // the raw fee `safeTransfer` against a drained balance
        overFloor.flash(IUniPoolPair(address(pair)), address(token0), balance - pot + 1);
    }

    /// @notice JUNIOR-DRAIN GUARD: the canonical flash-manipulate-and-unwind shape (flash, swap out, swap back, repay)
    /// nets the actor a strict LOSS - the two swap fees stay in the junior reserve, so no LP/junior value can be
    /// extracted even though the senior-floor belt is structurally blind to junior value.
    function test_junior_flashSwapRoundTrip_netsLoss() public {
        uint128 x = 50_000e18;
        RoundTripSwapper mock = new RoundTripSwapper(IUniPoolPair(address(pair)), IERC20(address(token1)));
        token0.mint(address(mock), x); // buffer = x, enough to cover the round-trip fee shortfall on flash repay
        uint256 poolBefore0 = token0.balanceOf(address(pair));

        mock.flash(IUniPoolPair(address(pair)), address(token0), x);

        // the actor was funded exactly x and, after the fee-paying round trip + flash repay, holds strictly less
        assertLt(token0.balanceOf(address(mock)), x, "round-trip actor strictly loses the swap fees");
        assertLe(token1.balanceOf(address(mock)), 1, "token1 fully round-tripped back (no residual junior grab)");
        // the pool kept the fees: its token0 never dropped below the starting balance
        assertGe(token0.balanceOf(address(pair)), poolBefore0, "pool token0 not drained by the manipulate-unwind");
    }
}
