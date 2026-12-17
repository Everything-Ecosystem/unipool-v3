// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import { Test, console } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolMintCallback } from "../../src/interfaces/IUniPoolMintCallback.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolSwapCallback } from "../../src/interfaces/IUniPoolSwapCallback.sol";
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
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

error ReentrancyGuardReentrantCall();

contract SequentialMintComposer is IUniPoolFlashBorrower, IUniPoolMintCallback {
    IUniPoolPair internal immutable PAIR;
    uint128 public a0;
    uint128 public a1;

    constructor(IUniPoolPair pair) {
        PAIR = pair;
    }

    function setMintAmounts(uint128 _a0, uint128 _a1) external {
        a0 = _a0;
        a1 = _a1;
    }

    function flash(IUniPoolPair initPair, address initToken, uint256 initAmount) external {
        initPair.flashLoan(initToken, initAmount, "");
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        PAIR.mint(a0, a1, address(this), "");
        IERC20(token).approve(address(PAIR), amount + fee);
    }

    function uniPoolMintCallback(MintCallbackData calldata data) external {
        IERC20(data.token0).transfer(msg.sender, data.amount0);
        IERC20(data.token1).transfer(msg.sender, data.amount1);
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IUniPoolMintCallback).interfaceId || id == type(IERC165).interfaceId;
    }
}

contract MintNestedInSwapAttacker is IUniPoolFlashBorrower, IUniPoolMintCallback, IUniPoolSwapCallback {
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

    function uniPoolSwapCallback(IERC20, uint128 amount, bytes calldata) external {
        PAIR.mint(amount, amount, address(this), "");
    }

    function uniPoolMintCallback(MintCallbackData calldata data) external {
        IERC20(data.token0).transfer(msg.sender, data.amount0);
        IERC20(data.token1).transfer(msg.sender, data.amount1);
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IUniPoolMintCallback).interfaceId || id == type(IUniPoolSwapCallback).interfaceId
            || id == type(IERC165).interfaceId;
    }
}

contract FreeMintDuringFlash is IUniPoolFlashBorrower, IUniPoolMintCallback {
    IUniPoolPair internal immutable PAIR;

    constructor(IUniPoolPair pair) {
        PAIR = pair;
    }

    function flash(IUniPoolPair initPair, address initToken, uint256 initAmount) external {
        initPair.flashLoan(initToken, initAmount, "");
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        IERC20(token).transfer(address(PAIR), amount);
        PAIR.mint(uint128(amount), uint128(amount / 2), address(this), "");
        IERC20(token).approve(address(PAIR), amount + fee);
    }
    function uniPoolMintCallback(MintCallbackData calldata) external { }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IUniPoolMintCallback).interfaceId || id == type(IERC165).interfaceId;
    }
}

/// @dev ATTACK PROBE: flash token0, raw-send the flashed tokens INTO the pair to inflate balanceOf, then unlend a
/// supply position (whose payout base gate would otherwise block), hoping the inflated base pays out grown value the
/// pool cannot really back; then repay the flash. Measures actor net + pool senior/junior state.
contract InflateThenUnlend is IUniPoolFlashBorrower {
    IUniPoolPair internal immutable PAIR;

    constructor(IUniPoolPair pair) {
        PAIR = pair;
    }

    function flash(IUniPoolPair initPair, address initToken, uint256 initAmount) external {
        initPair.flashLoan(initToken, initAmount, "");
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        // INFLATE: raw-send the flashed tokens into the pair (no accounting), lifting balanceOf so the exit's
        // balanceOf-reading payout base reads high.
        IERC20(token).transfer(address(PAIR), amount);
        // EXIT: unlend the grown supply position off the inflated base.
        (, uint128 held,) = PAIR.getSupplyPosition(address(this), true);
        try PAIR.unlendShares(true, held, address(0)) returns (uint256 withdrawn, uint128) {
            console.log("unlend succeeded, withdrawn:", withdrawn);
        } catch {
            console.log("unlend reverted");
        }
        // repay the flash from the actor's own pre-funded capital (the flashed tokens were donated into the pair).
        IERC20(token).approve(address(PAIR), amount + fee);
    }
}

contract UniPoolPairFlashMintReentryTest is Test {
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
        token0.mint(owner, 4_000_000e18);
        token1.mint(owner, 2_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        pair = UniPoolPairFillHarness(address(p));
        vm.prank(address(factory));
        pair.setLendFactor(true, 10_000);
    }

    function _poolStateHash() internal view returns (bytes32) {
        return keccak256(
            abi.encode(token0.balanceOf(address(pair)), token1.balanceOf(address(pair)), pair.ledger0(), pair.ledger1())
        );
    }

    function test_equivalence_flashWrappedMint_matchesStandalone() public {
        uint128 a0 = 20_000e18;
        uint128 a1 = 10_000e18;
        uint256 snap = vm.snapshotState();
        SequentialMintComposer solo = new SequentialMintComposer(IUniPoolPair(address(pair)));
        token0.mint(address(solo), a0);
        token1.mint(address(solo), a1);
        solo.setMintAmounts(a0, a1);
        vm.prank(address(solo));
        pair.mint(a0, a1, address(solo), "");
        bytes32 stateA = _poolStateHash();
        uint256 lpA = lpOf(address(pair)).balanceOf(address(solo));
        assertEq(token0.balanceOf(address(solo)), 0, "solo spent all token0");
        assertEq(token1.balanceOf(address(solo)), 0, "solo spent all token1");
        vm.revertToState(snap);
        SequentialMintComposer mock = new SequentialMintComposer(IUniPoolPair(address(pair)));
        mock.setMintAmounts(a0, a1);
        token0.mint(address(mock), a0);
        token1.mint(address(mock), a1);
        mock.flash(IUniPoolPair(address(pair)), address(token0), a0);
        bytes32 stateB = _poolStateHash();
        uint256 lpB = lpOf(address(pair)).balanceOf(address(mock));
        assertEq(stateB, stateA, "pool state after flash-wrapped mint == standalone mint");
        assertEq(lpB, lpA, "actor LP identical - no advantage");
        assertEq(token0.balanceOf(address(mock)), 0, "actor spent exactly a0 token0");
        assertEq(token1.balanceOf(address(mock)), 0, "actor spent exactly a1 token1");
    }

    function test_doubleCount_mintNestedInSwapCallback_reverts() public {
        MintNestedInSwapAttacker attacker = new MintNestedInSwapAttacker(IUniPoolPair(address(pair)));
        token0.mint(address(attacker), 100_000e18);
        token1.mint(address(attacker), 100_000e18);
        vm.expectRevert(ReentrancyGuardReentrantCall.selector);
        attacker.flash(IUniPoolPair(address(pair)), address(token0), 20_000e18);
    }

    function test_freeMintDuringFlash_reverts() public {
        FreeMintDuringFlash attacker = new FreeMintDuringFlash(IUniPoolPair(address(pair)));
        token0.mint(address(attacker), 100_000e18);
        token1.mint(address(attacker), 100_000e18);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientPayment.selector);
        attacker.flash(IUniPoolPair(address(pair)), address(token0), 20_000e18);
    }

    /// @notice Probe: the mock IS the supplier. It flashes token0, DONATES the flashed tokens into the pair to inflate
    /// balanceOf, then unlends its OWN position off the inflated base, then repays the flash from its own capital.
    /// Compares the actor's net token0 vs a standalone unlend of the same position. The flash must confer ZERO
    /// advantage: the donation is unrecoverable, so inflate-then-exit is strictly a loss.
    function test_probe_inflateThenUnlendDuringFlash() public {
        uint128 supplyAmt = 100_000e18;

        // ---- Scenario A: standalone unlend (control) ----
        uint256 snap = vm.snapshotState();
        InflateThenUnlend supplierA = new InflateThenUnlend(IUniPoolPair(address(pair)));
        token0.mint(address(supplierA), supplyAmt);
        vm.prank(address(supplierA));
        token0.approve(address(pair), type(uint256).max);
        vm.prank(address(supplierA));
        (uint128 mintedA,) = pair.lendAssets(true, supplyAmt, address(0));
        vm.prank(address(supplierA));
        (uint256 withdrawnA,) = pair.unlendShares(true, mintedA, address(0));
        uint256 actorNetA = token0.balanceOf(address(supplierA)); // started with supplyAmt, lent it, got it back
        console.log("standalone withdrawn:", withdrawnA, "actor net token0:", actorNetA);
        vm.revertToState(snap);

        // ---- Scenario B: flash-wrapped inflate-then-unlend ----
        InflateThenUnlend mock = new InflateThenUnlend(IUniPoolPair(address(pair)));
        // fund: supplyAmt to lend + flash-principal (50k) worth of extra to donate & repay
        token0.mint(address(mock), supplyAmt + 50_000e18);
        vm.prank(address(mock));
        token0.approve(address(pair), type(uint256).max);
        vm.prank(address(mock));
        pair.lendAssets(true, supplyAmt, address(0));

        uint256 fundedB = supplyAmt + 50_000e18; // total token0 the mock was given
        mock.flash(IUniPoolPair(address(pair)), address(token0), 50_000e18);
        uint256 mockBalAfter = token0.balanceOf(address(mock));

        // NET for the flash actor = final balance − everything it was funded with.
        int256 netB = int256(mockBalAfter) - int256(fundedB);
        // NET for the standalone actor = final − (funded supplyAmt).
        int256 netA = int256(actorNetA) - int256(uint256(supplyAmt));
        console.log("standalone net:", vm.toString(netA));
        console.log("flash net:     ", vm.toString(netB));
        // The flash path must NEVER net more than standalone (the flash confers zero advantage; the donation is lost).
        assertLe(netB, netA, "flash actor never nets more than standalone");
        assertLe(netB, int256(0), "flash actor never profits");
    }
}
