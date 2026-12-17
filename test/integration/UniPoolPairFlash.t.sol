// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

/// @dev A flash borrower (Morpho caller-is-borrower model): it INITIATES the flash via {flash}, so `msg.sender` in
/// the callback is this mock, then repays exactly `amount + fee` (or nothing / re-enters the source pair) per its mode.
contract FlashBorrowerMock is IUniPoolFlashBorrower {
    enum Mode {
        RepayFull, // APPROVE amount+fee → the pair pulls it (the pull repayment)
        NoRepay, // approve nothing → the pull reverts
        RepayShort, // approve amount+fee-1 → the pull reverts
        NestedFlash, // re-enter flashLoan on the SAME pair → must revert (the transient self-lock)
        AmbientInflowNoApprove // transfer amount straight to the pair (restores balanceOf) but DON'T approve
    }

    Mode public mode;

    function setMode(Mode m) external {
        mode = m;
    }

    /// @dev Initiates the flash so the callback fires on THIS mock (`msg.sender` of `flashLoan` == this).
    function flash(IUniPoolPair pair, address token, uint256 amount) external {
        pair.flashLoan(token, amount, "");
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        if (mode == Mode.NestedFlash) {
            // a NESTED flash on the SAME pair must revert with UniPoolPairFlashNested (the transient self-lock); the
            // callback MAY re-enter swap/borrow/repay/lend on this pair, but not another flash
            IUniPoolPair(msg.sender).flashLoan(token, amount, "");
        }
        if (mode == Mode.RepayFull) {
            IERC20(token).approve(msg.sender, amount + fee); // the pair pulls amount+fee from us
        } else if (mode == Mode.RepayShort) {
            IERC20(token).approve(msg.sender, amount + fee - 1); // one wei short of the allowance the pull needs
        } else if (mode == Mode.AmbientInflowNoApprove) {
            // KEY: restore the pair's balanceOf by pushing tokens straight in — but grant NO allowance. A balanceOf
            // delta would falsely read "repaid"; the PULL must still revert because we never authorized it.
            IERC20(token).transfer(msg.sender, amount + fee);
        } // NoRepay: keep everything, approve nothing
    }
}

/// @dev A borrower that, during the flash of `token` from the SOURCE pair, swaps that token IN on a SECOND pair
/// (`pairB`, a different token-pair sharing the flashed token) and then repays the source from its own funds —
/// the canonical cross-pair use case the native source exists for.
contract CrossPairFlashBorrower is IUniPoolFlashBorrower {
    IUniPoolPair public pairB;
    bool public tokenIsToken0OnB;
    uint256 public swapIn;

    function configure(IUniPoolPair _pairB, bool _tokenIsToken0OnB, uint256 _swapIn) external {
        pairB = _pairB;
        tokenIsToken0OnB = _tokenIsToken0OnB;
        swapIn = _swapIn;
    }

    /// @dev Initiates the flash on the SOURCE pair so the callback fires on this borrower.
    function flash(IUniPoolPair pairA, address token, uint256 amount) external {
        pairA.flashLoan(token, amount, "");
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        // trade a slice of the flashed token on a DIFFERENT pair (proves cross-pair execution mid-flash works)
        IERC20(token).approve(address(pairB), swapIn);
        pairB.swap(
            SwapParams({
                amountIn: uint128(swapIn),
                amountOut: 0,
                isToken0Out: !tokenIsToken0OnB,
                to: address(this),
                callBackData: ""
            })
        );
        // repay the source flash from the borrower's own pre-funded balance via the pull (approve; pair transferFroms)
        IERC20(token).approve(msg.sender, amount + fee);
    }
}

/// @dev USDT shape: an owner-settable `basisPointsRate`/`maximumFee` deducted from the RECIPIENT of every transfer.
/// Both are zero at creation (as on mainnet today), so a pair can be created against it and the fee switched on later.
contract FeeOnTransferToken is IERC20 {
    string public name = "Fee On Transfer";
    string public symbol = "FOT";
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    address public immutable FEE_SINK = msg.sender;
    uint256 public basisPointsRate;
    uint256 public maximumFee;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function setParams(uint256 bps, uint256 maxFee) external {
        basisPointsRate = bps;
        maximumFee = maxFee;
    }

    function mint(address to, uint256 amount) external {
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        _transfer(from, to, amount);
        return true;
    }

    function _transfer(address from, address to, uint256 amount) internal {
        uint256 fee = amount * basisPointsRate / 10_000;
        if (fee > maximumFee) fee = maximumFee;
        balanceOf[from] -= amount;
        balanceOf[to] += amount - fee;
        balanceOf[FEE_SINK] += fee;
        emit Transfer(from, to, amount - fee);
    }
}

contract UniPoolPairFlashTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    FlashBorrowerMock internal borrower;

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
        borrower = new FlashBorrowerMock();
    }

    /// @notice An idle pair can flash its whole physical balance; a full-repay flash restores every balance and emits.
    function test_flashLoan_repaidRestoresBalancesAndEmits() public {
        uint256 max0 = IUniPoolPair(address(pair)).maxFlashLoan(address(token0));
        // no loans/orders/supply → all senior floors are 0 → maxFlashLoan == full physical balance
        assertEq(max0, token0.balanceOf(address(pair)), "maxFlashLoan == idle physical balance");
        assertEq(max0, 2_000_000e18, "idle == the seeded reserve");

        uint256 pairBefore = token0.balanceOf(address(pair));
        borrower.setMode(FlashBorrowerMock.Mode.RepayFull);

        vm.expectEmit(true, true, false, true, address(pair));
        emit IUniPoolPairCore.FlashLoan(address(borrower), address(token0), 500_000e18, 0);
        borrower.flash(IUniPoolPair(address(pair)), address(token0), 500_000e18);

        assertEq(token0.balanceOf(address(pair)), pairBefore, "pair balance restored to the wei");
        assertEq(token0.balanceOf(address(borrower)), 0, "borrower net-zero");
    }

    /// @notice A repaid flash leaves no record: later in the same transaction the pair values its balance as it is, so
    /// the surplus a skim would take reads no phantom principal.
    function test_flashLoan_repaidLeavesNoRecord_theSurplusReadsTheSameLaterInTheTransaction() public {
        (int256 ownerlessBefore, uint256 skimmableBefore) = IUniPoolPair(address(pair)).getRoundingSurplus(true);
        borrower.setMode(FlashBorrowerMock.Mode.RepayFull);
        borrower.flash(IUniPoolPair(address(pair)), address(token0), 500_000e18);
        (int256 ownerlessAfter, uint256 skimmableAfter) = IUniPoolPair(address(pair)).getRoundingSurplus(true);
        assertEq(ownerlessAfter, ownerlessBefore, "the ownerless surplus reads no phantom principal");
        assertEq(skimmableAfter, skimmableBefore, "the skimmable surplus reads no phantom principal");
    }

    /// @notice flashFee is zero for a known token and reverts on an unknown one.
    function test_flashFee_zeroForKnown_revertsUnknown() public {
        assertEq(IUniPoolPair(address(pair)).flashFee(address(token0), 123), 0, "zero fee token0");
        assertEq(IUniPoolPair(address(pair)).flashFee(address(token1), 123), 0, "zero fee token1");
        MockERC20 stranger = new MockERC20("X", "X");
        vm.expectRevert(IUniPoolPairCore.UniPoolPairFlashInvalidToken.selector);
        IUniPoolPair(address(pair)).flashFee(address(stranger), 1);
    }

    /// @notice A flash that grants no repayment allowance reverts (the pull transferFrom fails) and rolls back.
    function test_flashLoan_notRepaid_reverts() public {
        borrower.setMode(FlashBorrowerMock.Mode.NoRepay);
        vm.expectRevert(); // the pull safeTransferFrom reverts on zero allowance
        borrower.flash(IUniPoolPair(address(pair)), address(token0), 500_000e18);
        assertEq(token0.balanceOf(address(borrower)), 0, "rolled back");
    }

    /// @notice A one-wei-short allowance reverts (the pull needs the exact amount+fee allowance).
    function test_flashLoan_repayShortByOneWei_reverts() public {
        borrower.setMode(FlashBorrowerMock.Mode.RepayShort);
        vm.expectRevert(); // pull safeTransferFrom reverts on insufficient allowance
        borrower.flash(IUniPoolPair(address(pair)), address(token0), 500_000e18);
    }

    /// @notice INDEPENDENT-ACCOUNTING: a flash "repaid" by pushing tokens straight into the pair (restoring its
    /// balanceOf) but WITHOUT granting the pull an allowance still REVERTS — the repayment is counted from the
    /// borrower's own provision (the pull), never from an ambient balance rise. This is the whole point of the pull.
    function test_flashLoan_ambientInflowDoesNotCountAsRepayment_reverts() public {
        borrower.setMode(FlashBorrowerMock.Mode.AmbientInflowNoApprove);
        vm.expectRevert(); // balanceOf is restored by the direct transfer, yet the pull reverts (no allowance)
        borrower.flash(IUniPoolPair(address(pair)), address(token0), 500_000e18);
    }

    /// @notice Requesting more than maxFlashLoan reverts (the out-transfer of more than the physical balance fails).
    function test_flashLoan_exceedsMax_reverts() public {
        uint256 max0 = IUniPoolPair(address(pair)).maxFlashLoan(address(token0));
        borrower.setMode(FlashBorrowerMock.Mode.RepayFull);
        vm.expectRevert(); // safeTransfer reverts on insufficient balance (no custom max check needed)
        borrower.flash(IUniPoolPair(address(pair)), address(token0), max0 + 1);
    }

    /// @notice An unknown token reverts.
    function test_flashLoan_invalidToken_reverts() public {
        MockERC20 stranger = new MockERC20("X", "X");
        borrower.setMode(FlashBorrowerMock.Mode.RepayFull);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairFlashInvalidToken.selector);
        borrower.flash(IUniPoolPair(address(pair)), address(stranger), 1e18);
    }

    /// @notice A NESTED flash on the SAME pair during the callback reverts with UniPoolPairFlashNested (the transient
    /// self-lock). Same-pair re-entry of swap/borrow/repay/lend IS allowed now (proven in UniPoolPairFlashCompose);
    /// only a flash-in-flash on this pair is forbidden. A flash sourced from a DIFFERENT pair is unaffected.
    function test_flashLoan_nestedFlash_reverts() public {
        borrower.setMode(FlashBorrowerMock.Mode.NestedFlash);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairFlashNested.selector);
        borrower.flash(IUniPoolPair(address(pair)), address(token0), 500_000e18);
        assertEq(token0.balanceOf(address(borrower)), 0, "rolled back");
    }

    /// @notice CORE USE CASE: flash token0 from the source pair, swap a slice on a SECOND pair (token0/token2) during
    /// the callback, and repay the source — the cross-pair round-trip the native source exists for.
    MockERC20 internal token2;

    function test_flashLoan_crossPairRoundTrip_succeeds() public {
        // second pair must be a DIFFERENT token-pair (factory forbids duplicates): token0 / token2
        token2 = new MockERC20("Mock C", "MCKC");
        token0.mint(owner, 1_000_000e18);
        token2.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token2.approve(address(factory), type(uint256).max);
        (IUniPoolPair pB,) =
            createOpenPair(factory, address(token0), address(token2), 10_000, 1_000_000e18, 1_000_000e18, lp);

        CrossPairFlashBorrower xborrower = new CrossPairFlashBorrower();
        token0.mint(address(xborrower), 100_000e18); // pre-fund so it can repay after routing a slice through pairB
        (IERC20 token0OnB,) = pB.getTokens();
        xborrower.configure(pB, address(token0OnB) == address(token0), 50_000e18);

        uint256 srcBefore = token0.balanceOf(address(pair));
        xborrower.flash(IUniPoolPair(address(pair)), address(token0), 300_000e18);

        assertEq(token0.balanceOf(address(pair)), srcBefore, "source pair made whole to the wei");
        assertGt(token2.balanceOf(address(xborrower)), 0, "borrower received token2 out of pairB mid-flash");
    }

    /// @notice maxFlashLoan == the pair's full physical balanceOf (senior claims are protected by atomicity, not by a
    /// haircut): resting a token0 order raises balanceOf AND maxFlashLoan by the same amount.
    function test_maxFlashLoan_isFullBalance() public {
        assertEq(
            IUniPoolPair(address(pair)).maxFlashLoan(address(token0)),
            token0.balanceOf(address(pair)),
            "maxFlashLoan == balanceOf"
        );
        uint256 maxBefore = IUniPoolPair(address(pair)).maxFlashLoan(address(token0));

        // rest a token0-input order: balanceOf(token0) grows by the order → so does maxFlashLoan (the order escrow is
        // safe to flash: atomicity forces its return)
        address maker = address(0x1A4E);
        token0.mint(maker, 5000e18);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(true, _spotTickBelow(), 5000e18, false, address(0));
        vm.stopPrank();

        assertEq(
            IUniPoolPair(address(pair)).maxFlashLoan(address(token0)),
            maxBefore + 5000e18,
            "maxFlashLoan grew with balanceOf (== full physical balance)"
        );
        assertEq(
            IUniPoolPair(address(pair)).maxFlashLoan(address(token0)),
            token0.balanceOf(address(pair)),
            "still == balanceOf"
        );
    }

    /// @notice A physically-stripped OTHER side never bricks a healthy-side flash: the flash carries NO
    /// senior-floor check at all (removed as provable dead code — solvency is the pair's own invariant, proven by
    /// {UniPoolPairFlashSolvencyInvariant}). Regression guard against any future re-introduction of such a check.
    function test_flashLoan_strippedOtherSideBalance_healthyFlashSucceeds() public {
        // create a token1 senior obligation, then strip the pair's token1 balance under it
        address maker = address(0x1A4E);
        token1.mint(maker, 5000e18);
        vm.startPrank(maker);
        token1.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(false, _spotTickAbove(), 5000e18, false, address(0));
        vm.stopPrank();
        deal(address(token1), address(pair), 1); // strip the token1 balance under the order escrow

        // a fully-repaid token0 flash SUCCEEDS regardless of the token1-side hole (no senior-floor belt to trip)
        borrower.setMode(FlashBorrowerMock.Mode.RepayFull);
        uint256 srcBefore = token0.balanceOf(address(pair));
        borrower.flash(IUniPoolPair(address(pair)), address(token0), 200_000e18);
        assertEq(token0.balanceOf(address(pair)), srcBefore, "healthy-side flash succeeded and restored balance");
    }

    /// @notice A token1 flash (the other side) works and emits with token=token1.
    function test_flashLoan_token1_happyPath() public {
        borrower.setMode(FlashBorrowerMock.Mode.RepayFull);
        uint256 before = token1.balanceOf(address(pair));
        vm.expectEmit(true, true, false, true, address(pair));
        emit IUniPoolPairCore.FlashLoan(address(borrower), address(token1), 300_000e18, 0);
        borrower.flash(IUniPoolPair(address(pair)), address(token1), 300_000e18);
        assertEq(token1.balanceOf(address(pair)), before, "token1 restored");
    }

    /// @notice Flashing exactly maxFlashLoan succeeds (inclusive boundary), and zero-amount is a valid no-op.
    function test_flashLoan_exactMaxAndZero() public {
        borrower.setMode(FlashBorrowerMock.Mode.RepayFull);
        uint256 max0 = IUniPoolPair(address(pair)).maxFlashLoan(address(token0));
        borrower.flash(IUniPoolPair(address(pair)), address(token0), max0);
        borrower.flash(IUniPoolPair(address(pair)), address(token0), 0);
    }

    /// @notice maxFlashLoan returns 0 (not revert) for an unknown token — the EIP-3156 view convention.
    function test_maxFlashLoan_unknownToken_returnsZero() public {
        MockERC20 stranger = new MockERC20("X", "X");
        assertEq(IUniPoolPair(address(pair)).maxFlashLoan(address(stranger)), 0, "unknown token maxFlashLoan == 0");
    }

    /// @notice A fee-on-transfer token short-paying the PULL reverts UniPoolPairInsufficientPayment instead of
    /// silently draining the pair: the flash carries the same exact-delta guard as every other inbound path
    /// (`lend`/`placeOrder`/`mint`/`borrow`/`repay`/`swap`). Without it an honest, fully-approved borrower leaves the
    /// pair short by the token's fee on every call, with no ledger moving and nothing to reconcile against.
    function test_flashLoan_feeOnTransferShortPay_reverts() public {
        FeeOnTransferToken fot = new FeeOnTransferToken();
        MockERC20 other = new MockERC20("Mock D", "MCKD");
        fot.mint(owner, 1_000_000e18);
        other.mint(owner, 1_000_000e18);
        fot.approve(address(factory), type(uint256).max);
        other.approve(address(factory), type(uint256).max);
        (address a, address b) =
            address(fot) < address(other) ? (address(fot), address(other)) : (address(other), address(fot));
        (IUniPoolPair fotPair,) = createOpenPair(factory, a, b, 10_000, 1_000_000e18, 1_000_000e18, lp);

        // the pair is live before the token's latent fee switch is flipped on: 20 bps capped at 50 tokens
        fot.setParams(20, 50e18);

        FlashBorrowerMock fotBorrower = new FlashBorrowerMock();
        fotBorrower.setMode(FlashBorrowerMock.Mode.RepayFull);
        fot.mint(address(fotBorrower), 100e18); // funded for the fee: the revert is the GUARD, not a shortfall

        uint256 pairBefore = fot.balanceOf(address(fotPair));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientPayment.selector);
        fotBorrower.flash(fotPair, address(fot), 25_000e18);
        assertEq(fot.balanceOf(address(fotPair)), pairBefore, "pair balance untouched - the flash rolled back");
    }

    /// @dev A legal resting tick for a token0-sell (below spot) and token1-sell (above spot).
    function _spotTickBelow() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID) - 20;
    }

    function _spotTickAbove() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID) + 20;
    }
}
