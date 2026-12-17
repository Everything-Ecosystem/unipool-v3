// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import { Test } from "forge-std/Test.sol";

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
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

/// @dev ATTACK (iii): reach a NESTED flash NOT by a direct level-1 re-enter (already tested by NestedFlasher) but
/// via a DEEPER path: flash -> swap -> inside the swap's callback re-enter flashLoan. If the self-lock were somehow
/// keyed to call depth or cleared by an intervening op, this 3-level path could slip through. It must revert - the
/// self-lock is one per-pair transient slot set at the OUTER flash and never cleared until that outer flash's
/// success path. Note: whether it reverts on the FLASH_ACTIVE self-lock or on the swap's own reentrancy guard, a
/// nested flash is UNREACHABLE. We only assert it reverts (belt-and-suspenders: either belt catches it).
contract DeepNestedFlasher is IUniPoolFlashBorrower, IERC165, IUniPoolSwapCallback {
    IUniPoolPair internal immutable PAIR;
    address internal flashToken;

    constructor(IUniPoolPair pair) {
        PAIR = pair;
    }

    function flash(IUniPoolPair initPair, address initToken, uint256 initAmount) external {
        initPair.flashLoan(initToken, initAmount, "");
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        flashToken = token;
        // re-enter a swap; the nested flash attempt happens INSIDE the swap callback (deeper than level-1)
        PAIR.swap(
            SwapParams({
                amountIn: uint128(amount), amountOut: 0, isToken0Out: false, to: address(this), callBackData: ""
            })
        );
        IERC20(token).approve(address(PAIR), amount + fee);
    }

    function uniPoolSwapCallback(IERC20 token, uint128 amount, bytes calldata) external {
        // pay the swap input first
        token.transfer(msg.sender, amount);
        // ATTACK: nested flash from DEEP inside the swap callback - must be unreachable
        PAIR.flashLoan(flashToken, 1, "");
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IUniPoolSwapCallback).interfaceId || id == type(IERC165).interfaceId;
    }
}

/// @dev ATTACK (iv): a FIRST flash reverts (short repay), then a SECOND, independent flash runs later in the same tx.
/// The self-lock must be re-openable after the reverted first flash (transient rolls back with the frame), so the
/// second flash SUCCEEDS. Proves the lock is not a one-shot latch that bricks the pair for the rest of the tx.
contract SequentialAfterRevertDriver is IUniPoolFlashBorrower {
    IUniPoolPair internal immutable PAIR;
    bool public repay;

    constructor(IUniPoolPair pair) {
        PAIR = pair;
    }

    function setRepay(bool v) external {
        repay = v;
    }

    function flash(IUniPoolPair initPair, address initToken, uint256 initAmount) external {
        initPair.flashLoan(initToken, initAmount, "");
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        if (repay) IERC20(token).approve(msg.sender, amount + fee); // else: no approve -> pull reverts
    }
}

/// @dev ATTACK (v): the DUAL-SIDE drain. Flash token0, then INSIDE the callback nest a flash of the OTHER token
/// (token1) — the two-sided balanceOf reduction a "drain both reserves at once" extraction would need. The self-lock
/// {FLASH_ACTIVE_TSLOT} is ONE per-pair transient boolean, token-AGNOSTIC and checked before any token-specific logic,
/// so the nested flash of EITHER token reverts {UniPoolPairFlashNested}. Proves both sides can never be flash-reduced
/// simultaneously: at most one flash principal is ever outstanding on a pair, so at most one side's backing is ever
/// adjusted at a time.
contract CrossTokenNestedFlasher is IUniPoolFlashBorrower {
    IUniPoolPair internal immutable PAIR;
    address internal immutable OTHER;

    constructor(IUniPoolPair pair, address other) {
        PAIR = pair;
        OTHER = other;
    }

    function flash(address initToken, uint256 initAmount) external {
        PAIR.flashLoan(initToken, initAmount, "");
    }

    function onUniPoolFlashLoan(address, uint256, uint256, bytes calldata) external {
        // nest a flash of the OTHER token during the outer flash → must revert on the token-agnostic self-lock
        PAIR.flashLoan(OTHER, 1, "");
    }
}

contract UniPoolPairFlashSelfLockTest is Test {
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
        vm.prank(address(factory));
        pair.setLendFactor(true, 10_000);
    }

    /// ATTACK (iii): nested flash reached via a swap callback (3 levels deep) is UNREACHABLE - reverts.
    function test_deepNestedFlash_viaSwapCallback_reverts() public {
        DeepNestedFlasher mock = new DeepNestedFlasher(IUniPoolPair(address(pair)));
        token0.mint(address(mock), 50_000e18);
        vm.expectRevert(); // reverts (either FLASH self-lock or swap guard) - nested flash never executes
        mock.flash(IUniPoolPair(address(pair)), address(token0), 10_000e18);
    }

    /// ATTACK (iv): after a first flash REVERTS, a fresh sequential flash in the same tx SUCCEEDS (lock re-opened).
    function test_sequentialFlash_afterRevertedFirst_succeeds() public {
        SequentialAfterRevertDriver driver = new SequentialAfterRevertDriver(IUniPoolPair(address(pair)));
        token0.mint(address(driver), 20_000e18);

        // first flash: no repay -> reverts (NotRepaid). We catch it so the tx continues.
        driver.setRepay(false);
        bool ok1;
        try driver.flash(IUniPoolPair(address(pair)), address(token0), 10_000e18) {
            ok1 = true;
        } catch {
            ok1 = false;
        }
        assertFalse(ok1, "first flash reverted (no repay)");

        // second flash, SAME tx, repays properly: must SUCCEED because the self-lock rolled back with the first frame
        // (success == the call below does not revert)
        driver.setRepay(true);
        driver.flash(IUniPoolPair(address(pair)), address(token0), 10_000e18);
    }

    /// ATTACK (iv), same tx test-level: two SUCCESSFUL sequential flashes both go through (release-on-success works).
    function test_twoSequentialSuccessfulFlashes_bothSucceed() public {
        SequentialAfterRevertDriver driver = new SequentialAfterRevertDriver(IUniPoolPair(address(pair)));
        token0.mint(address(driver), 20_000e18);
        driver.setRepay(true);
        driver.flash(IUniPoolPair(address(pair)), address(token0), 10_000e18);
        driver.flash(IUniPoolPair(address(pair)), address(token0), 10_000e18);
    }

    /// ATTACK (v): flash token0, nest a flash of token1 (the dual-side drain) — reverts on the token-agnostic lock.
    function test_crossTokenNestedFlash_token0ThenToken1_reverts() public {
        CrossTokenNestedFlasher mock = new CrossTokenNestedFlasher(IUniPoolPair(address(pair)), address(token1));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairFlashNested.selector);
        mock.flash(address(token0), 10_000e18);
    }

    /// ATTACK (v), symmetric: flash token1, nest a flash of token0 — reverts identically (lock is not per-token).
    function test_crossTokenNestedFlash_token1ThenToken0_reverts() public {
        CrossTokenNestedFlasher mock = new CrossTokenNestedFlasher(IUniPoolPair(address(pair)), address(token0));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairFlashNested.selector);
        mock.flash(address(token1), 10_000e18);
    }
}
