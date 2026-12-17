// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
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
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;

contract FlashBackingRecordActor is IUniPoolFlashBorrower, IERC165 {
    IUniPoolPair internal immutable PAIR;
    IUniPoolFactory internal immutable FACTORY;
    uint256 public orderId;
    bool internal cancelInFlash;
    bool internal cashInFlash;

    constructor(IUniPoolPair pair, IUniPoolFactory factory) {
        PAIR = pair;
        FACTORY = factory;
    }

    function placeLentToken1Order(int24 tick, uint128 amount) external {
        (orderId,) = PAIR.placeOrderTracked(false, tick, amount, true, address(0));
    }

    function cancel() external {
        PAIR.cancelOrder(orderId, 0, false, address(0));
    }

    function cancelUnderFlash(address token, uint256 amount, bool requireCash) external {
        cancelInFlash = true;
        cashInFlash = requireCash;
        PAIR.flashLoan(token, amount, "");
        cancelInFlash = false;
    }

    function cancelForCash() external {
        PAIR.cancelOrder(orderId, 0, true, address(0));
    }

    function flashThenCancel(address token, uint256 amount) external {
        PAIR.flashLoan(token, amount, "");
        PAIR.cancelOrder(orderId, 0, false, address(0));
    }

    function flashThenCancelForCash(address token, uint256 amount) external {
        PAIR.flashLoan(token, amount, "");
        PAIR.cancelOrder(orderId, 0, true, address(0));
    }

    function skim(bool isToken0, address to) external returns (uint256 skimmed_) {
        skimmed_ = FACTORY.skimSurplus(PAIR, isToken0, to, type(uint256).max);
    }

    function flashThenSkim(address token, uint256 amount, bool isToken0, address to)
        external
        returns (uint256 skimmed_)
    {
        PAIR.flashLoan(token, amount, "");
        skimmed_ = FACTORY.skimSurplus(PAIR, isToken0, to, type(uint256).max);
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        if (cancelInFlash) PAIR.cancelOrder(orderId, 0, cashInFlash, address(0));
        IERC20(token).approve(msg.sender, amount + fee);
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IERC165).interfaceId;
    }
}

contract UniPoolPairFlashBackingRecordTest is Test {
    uint128 internal constant LENT_ORDER = 50_000e18;
    uint256 internal constant FLASH = 900_000e18;
    uint256 internal constant TOKEN0_FLASH = 1_500_000e18;
    uint256 internal constant BPS = 10_000;
    uint16 internal constant SHORT_BORROW_LIMIT_BPS = 100;
    uint256 internal constant ENVELOPE_LEFT = 5e18;
    address internal constant SKIM_TO = address(0x5C1A);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    FlashBackingRecordActor internal actor;

    address internal borrower = address(0xB0B);

    function setUp() public {
        address owner = address(this);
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
                            address(0xFEE),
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
        (IUniPoolPair p,) = createOpenPair(
            factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, address(0xA11CE)
        );
        pair = UniPoolPairFillHarness(address(p));

        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = p;
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
        vm.startPrank(address(factory));
        p.setFees(0, 0, 0, 0);
        p.setLendFactor(false, 10_000);
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        vm.stopPrank();

        actor = new FlashBackingRecordActor(p, IUniPoolFactory(address(factory)));
        factory.grantRole(factory.CONFIGURATOR_ROLE(), address(actor));
        token1.mint(address(actor), 500_000e18);
        token0.mint(address(actor), 5_000_000e18);
        vm.prank(address(actor));
        token1.approve(address(pair), type(uint256).max);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_cancelOrder_underAToken1Flash_booksTheFrontAndPaysTheCashOfAPlainCancel() public {
        _placeGrownLentToken1Order();
        uint256 snap = vm.snapshotState();

        uint256 before = token1.balanceOf(address(actor));
        actor.cancel();
        uint256 cashPlain = token1.balanceOf(address(actor)) - before;
        int128 frontPlain = IUniPoolPair(address(pair)).getFrontedYield(false);
        assertGt(frontPlain, 0, "the plain cancel fronts the unrealized growth");
        assertGt(cashPlain, LENT_ORDER, "the plain cancel pays the grown value");

        vm.revertToState(snap);
        before = token1.balanceOf(address(actor));
        actor.cancelUnderFlash(address(token1), FLASH, false);

        assertEq(token1.balanceOf(address(actor)) - before, cashPlain, "a token1 flash moves no cash of the cancel");
        assertEq(
            IUniPoolPair(address(pair)).getFrontedYield(false),
            frontPlain,
            "a token1 flash moves no front of the cancel"
        );
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_cancelOrder_ofAShortToken1LentOrderUnderAToken0Flash_rehomesLikeAPlainCancel() public {
        _placeShortLentToken1Order();
        uint256 snap = vm.snapshotState();

        uint256 before = token1.balanceOf(address(actor));
        actor.cancel();
        assertEq(token1.balanceOf(address(actor)), before, "the short side pays the plain cancel no cash");
        (, uint128 sharesPlain,) = IUniPoolPair(address(pair)).getSupplyPosition(address(actor), false);
        assertGt(sharesPlain, 0, "the plain cancel re-homes the order onto a supply position");
        int128 frontPlain = IUniPoolPair(address(pair)).getFrontedYield(false);

        vm.revertToState(snap);
        actor.cancelUnderFlash(address(token0), TOKEN0_FLASH, false);

        assertEq(token1.balanceOf(address(actor)), before, "a token0 flash credits no token1 backing");
        (, uint128 sharesUnderFlash,) = IUniPoolPair(address(pair)).getSupplyPosition(address(actor), false);
        assertEq(sharesUnderFlash, sharesPlain, "the cancel re-homes the same shares");
        assertEq(IUniPoolPair(address(pair)).getFrontedYield(false), frontPlain, "and books no front");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_cancelOrder_requiringCashOfAShortToken1LentOrderUnderAToken0Flash_revertsLikeAPlainCancel() public {
        _placeShortLentToken1Order();

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        actor.cancelForCash();

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        actor.cancelUnderFlash(address(token0), TOKEN0_FLASH, true);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_cancelOrder_afterACompletedToken1FlashInTheSameCall_rehomesAShortLentOrderLikeAPlainCancel() public {
        _placeShortLentToken1Order();
        uint256 snap = vm.snapshotState();

        uint256 before = token1.balanceOf(address(actor));
        actor.cancel();
        assertEq(token1.balanceOf(address(actor)), before, "the short side pays the plain cancel no cash");
        (, uint128 sharesPlain,) = IUniPoolPair(address(pair)).getSupplyPosition(address(actor), false);
        assertGt(sharesPlain, 0, "the plain cancel re-homes the order onto a supply position");
        int128 frontPlain = IUniPoolPair(address(pair)).getFrontedYield(false);

        vm.revertToState(snap);
        actor.flashThenCancel(address(token1), FLASH);

        assertEq(token1.balanceOf(address(actor)), before, "a repaid flash leaves no backing to pay the cancel from");
        (, uint128 sharesAfterFlash,) = IUniPoolPair(address(pair)).getSupplyPosition(address(actor), false);
        assertEq(sharesAfterFlash, sharesPlain, "the cancel re-homes the same shares");
        assertEq(IUniPoolPair(address(pair)).getFrontedYield(false), frontPlain, "and books no front");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_cancelOrder_requiringCashAfterACompletedToken1FlashInTheSameCall_revertsLikeAPlainCancel() public {
        _placeShortLentToken1Order();

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        actor.cancelForCash();

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        actor.flashThenCancelForCash(address(token1), FLASH);
    }

    function test_skimSurplus_afterACompletedFlashInTheSameCall_takesWhatAPlainSkimTakes() public {
        token0.mint(address(pair), 1000);
        token1.mint(address(pair), 700);
        uint256 snap = vm.snapshotState();

        uint256 plain0 = actor.skim(true, SKIM_TO);
        uint256 plain1 = actor.skim(false, SKIM_TO);
        assertEq(plain0, 1000, "a plain skim takes the token0 donation");
        assertEq(plain1, 700, "a plain skim takes the token1 donation");

        vm.revertToState(snap);
        assertEq(actor.flashThenSkim(address(token0), FLASH, true, SKIM_TO), plain0, "after a token0 flash");
        assertEq(actor.flashThenSkim(address(token1), FLASH, false, SKIM_TO), plain1, "after a token1 flash");
        assertEq(token0.balanceOf(SKIM_TO), plain0, "token0 recipient");
        assertEq(token1.balanceOf(SKIM_TO), plain1, "token1 recipient");
    }

    function _placeGrownLentToken1Order() internal {
        _placeLentToken1OrderUnderDebt(365 days);
    }

    function _placeShortLentToken1Order() internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setBorrowLimitBps(SHORT_BORROW_LIMIT_BPS, pairs);
        _placeLentToken1OrderUnderDebt(365 days);
        uint256 capAfterExit = IUniPoolPair(address(pair)).getSideCap(false) - uint256(LENT_ORDER)
            * DefaultPairConfig.LEND_BORROW_BPS / BPS;
        _borrowToken1(uint128(capAfterExit - IUniPoolPair(address(pair)).getTotalBorrowed1() - ENVELOPE_LEFT));
    }

    function _placeLentToken1OrderUnderDebt(uint256 elapsed) internal {
        int24 tick = TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID) + 20;
        actor.placeLentToken1Order(tick, LENT_ORDER);
        _borrowToken1(9000e18);
        vm.warp(vm.getBlockTimestamp() + elapsed);
        pair.updateState();
    }

    function _borrowToken1(uint128 amountOut) internal {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m1 = IUniPoolPair(address(pair)).getInterestMultiplier1();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(false);
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice((r0 * 1e18) / r1, m1, yieldAcc, true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + 3;
        token0.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        pair.borrowTracked(
            BorrowParams({
                isToken0: false,
                owner: borrower,
                to: borrower,
                callbackData: "",
                loanParams: LoanParams({
                    amountOut: amountOut, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                })
            })
        );
        vm.stopPrank();
    }
}
