// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IWETH9 } from "@uniswap/v4-periphery/src/interfaces/external/IWETH9.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { Test } from "forge-std/Test.sol";
import { console2 } from "forge-std/console2.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";
import { PermitHash } from "permit2/src/libraries/PermitHash.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { Commands } from "../../src/UniPoolRouter/Commands.sol";
import { UniPoolRouter } from "../../src/UniPoolRouter/UniPoolRouter.sol";
import {
    Action,
    BorrowParams,
    Delegation,
    LoanParams,
    OrderExit,
    OrderPlacement,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IMorpho } from "../../src/interfaces/IMorpho.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolModule } from "../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolRouter } from "../../src/interfaces/IUniPoolRouter.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { SpotHarness, deploySpotHarness } from "../integration/UniPoolRouter/SwapExactOut.t.sol";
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
import { deployUniPoolRouter } from "../utils/RouterProxy.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;

contract UniPoolBatchOrdersArbitrumForkTest is Test {
    uint256 internal constant ARBITRUM_CHAIN_ID = 42_161;
    uint256 internal constant FORK_BLOCK = 511_270_000;
    address internal constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address internal constant USDT0 = 0xFd086bC7CD5C481DCC9C85ebE478A1C0b69FCbb9;
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address internal constant MORPHO = 0x6c247b1F6182318877311737BaC0844bAa518F5e;
    address internal constant ENSO = 0xF75584eF6673aD213a685a1B58Cc0330B8eA22Cf;
    address internal constant NORDSTERN = 0x57f96440f1b1cAD53B40A8924BD540b1279A491c;
    address internal constant LP = address(0xA11CE);
    address internal constant FEE_COLLECTOR = address(0xFEE);

    uint128 internal constant SEED_WETH = 200e18;
    uint128 internal constant SEED_USDT0 = 800_000e6;

    uint8 internal constant CLOSE = uint8(IUniPoolPairCore.ActionKind.CLOSE_LIQUIDITY);

    bytes1 internal constant PERMIT = bytes1(uint8(Commands.PERMIT2_PERMIT));
    bytes1 internal constant PLACE_ORDERS = bytes1(uint8(Commands.UNIPOOL_PLACE_ORDERS));
    bytes1 internal constant PLACE_LIQUIDITY = bytes1(uint8(Commands.UNIPOOL_PLACE_LIQUIDITY));
    bytes1 internal constant EXECUTE_FOR = bytes1(uint8(Commands.UNIPOOL_EXECUTE_FOR));

    UniPoolFactory internal factory;
    IUniPoolPair internal pair;
    UniPoolRouter internal router;
    address internal maker;
    uint256 internal makerKey;
    address internal borrower = makeAddr("unipool-v3-arbitrum-batch-borrower");
    address internal taker = makeAddr("unipool-v3-arbitrum-batch-taker");

    function setUp() public {
        if (bytes(vm.envOr("URL_ARBITRUM_MAINNET", string(""))).length == 0) vm.skip(true);
        vm.createSelectFork("arbitrum", FORK_BLOCK);
        assertEq(block.chainid, ARBITRUM_CHAIN_ID, "URL_ARBITRUM_MAINNET is not an Arbitrum One RPC");

        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deploySpotHarness()), address(this));
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            address(this),
                            address(beacon),
                            FEE_COLLECTOR,
                            deploySupplyTokenBeacon(address(this)),
                            deployLPTokenBeacon(address(this)),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        deal(WETH, address(this), SEED_WETH);
        deal(USDT0, address(this), SEED_USDT0);
        IERC20(WETH).approve(address(factory), SEED_WETH);
        IERC20(USDT0).approve(address(factory), SEED_USDT0);
        (pair,) = createOpenPair(factory, WETH, USDT0, 10_000, SEED_WETH, SEED_USDT0, LP);

        router = UniPoolRouter(
            payable(address(
                    deployERC1967Proxy(
                        address(
                            deployUniPoolRouter(
                                IUniPoolFactory(address(factory)), IAllowanceTransfer(PERMIT2), IWETH9(WETH)
                            )
                        ),
                        abi.encodeCall(IUniPoolRouter.initialize, (address(this), ENSO, IMorpho(MORPHO), NORDSTERN))
                    )
                ))
        );

        (maker, makerKey) = makeAddrAndKey("unipool-v3-arbitrum-batch-maker");
        assertEq(maker.code.length, 0, "the maker is a fresh EOA on the fork");
        deal(WETH, maker, 1000e18);
        deal(USDT0, maker, 4_000_000e6);
        vm.startPrank(maker);
        IERC20(WETH).approve(address(pair), type(uint256).max);
        IERC20(USDT0).approve(address(pair), type(uint256).max);
        IERC20(WETH).approve(PERMIT2, type(uint256).max);
        IERC20(USDT0).approve(PERMIT2, type(uint256).max);
        vm.stopPrank();

        for (uint256 i; i < 4; ++i) {
            _borrow(true, 1e18, int16(int256(8 + 3 * i)));
            _borrow(false, 4000e6, int16(int256(8 + 3 * i)));
        }
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + 12);

        vm.label(WETH, "WETH");
        vm.label(USDT0, "USDT0");
        vm.label(PERMIT2, "Permit2");
        vm.label(address(pair), "UniPoolPair WETH/USDT0");
        vm.label(address(router), "UniPoolRouter");
    }

    function _borrow(bool isToken0, uint128 amount, int16 margin) internal {
        (uint256 priceBuy, uint256 priceSell) = pair.getPriceBand();
        uint256 price = isToken0 ? 1e36 / priceSell : priceBuy;
        uint256 m = isToken0 ? pair.getInterestMultiplier0() : pair.getInterestMultiplier1();
        int24 tick = pair.calcTickAtPrice(price, m, pair.previewYieldAccumulator(isToken0), true) + pair.getTickBuffer()
            + margin;
        address collateral = isToken0 ? USDT0 : WETH;
        deal(collateral, borrower, isToken0 ? 1_000_000e6 : 500e18);
        vm.startPrank(borrower);
        IERC20(collateral).approve(address(pair), type(uint256).max);
        pair.borrowTracked(
            BorrowParams({
                isToken0: isToken0,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _log(string memory label, uint256 gas) internal pure {
        console2.log(string.concat("bench ", label), gas);
    }

    function _spotTick() internal view returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(
            SpotHarness(address(pair)).spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID
        );
    }

    function _deposit(bool isToken0, int24 tick, uint128 amount) internal pure returns (OrderPlacement memory p_) {
        p_ = OrderPlacement({
            isLiquidity: true,
            inputIsToken0: false,
            isLent: false,
            tick: tick,
            inputAmount: 0,
            amount0Max: isToken0 ? amount : 0,
            amount1Max: isToken0 ? 0 : amount,
            minShares: 0
        });
    }

    function _range(uint256 perSide) internal view returns (OrderPlacement[] memory entries_) {
        int24 st = _spotTick();
        entries_ = new OrderPlacement[](2 * perSide);
        for (uint256 i; i < perSide; ++i) {
            int16 step = int16(int256(i));
            entries_[2 * i] = _deposit(true, st - 1 - step, 1e18);
            entries_[2 * i + 1] = _deposit(false, st + 2 + step, 4000e6);
        }
    }

    function _totals(OrderPlacement[] memory entries) internal pure returns (uint256 weth_, uint256 usdt0_) {
        for (uint256 i; i < entries.length; ++i) {
            weth_ += entries[i].amount0Max;
            usdt0_ += entries[i].amount1Max;
        }
    }

    function _placeSingle(OrderPlacement memory e) internal {
        vm.prank(maker);
        pair.placeLiquidity(e.tick, e.amount0Max, e.amount1Max, e.minShares, address(0));
    }

    function _closeExit(int24 tick) internal pure returns (OrderExit memory e_) {
        e_ = OrderExit({ kind: CLOSE, orderId: 0, amount: 1e18, requireCash: false, tick: tick });
    }

    function _balances(address who) internal view returns (bytes32 h_) {
        h_ = keccak256(abi.encode(IERC20(WETH).balanceOf(who), IERC20(USDT0).balanceOf(who)));
    }

    function _bookState(OrderPlacement[] memory entries) internal view returns (bytes32 h_) {
        h_ = keccak256(abi.encode(pair.getNextOrderId()));
        for (uint256 i; i < entries.length; ++i) {
            int24 tick = entries[i].tick;
            h_ = keccak256(abi.encode(h_, pair.getLiquidityPosition(maker, tick), pair.getFlipCell(tick)));
            h_ = keccak256(abi.encode(h_, pair.getExecBucketDead(tick, true), pair.getExecBucketDead(tick, false)));
        }
        h_ = keccak256(abi.encode(h_, _ledger(true), _ledger(false), _balances(address(pair)), _balances(maker)));
    }

    function _ledger(bool isToken0) internal view returns (bytes32 h_) {
        (uint128 orders, uint128 collateral, uint128 supply, uint128 lentOrders, uint128 lentCollat, uint256 claims) =
            pair.getSideLedger(isToken0);
        h_ = keccak256(abi.encode(orders, collateral, supply, lentOrders, lentCollat, claims));
    }

    function _assertPairNotShort() internal view {
        _assertSideNotShort(WETH, true, "the pair is short on WETH");
        _assertSideNotShort(USDT0, false, "the pair is short on USDT0");
    }

    function _assertSideNotShort(address token, bool isToken0, string memory label) internal view {
        (uint128 orderBalance, uint128 collateralBalance, uint128 supplyBalance,,, uint256 fillClaimsOwed) =
            pair.getSideLedger(isToken0);
        uint256 senior = uint256(orderBalance) + collateralBalance + supplyBalance + fillClaimsOwed
            + pair.getRealizedFeeReserve(isToken0);
        assertGe(IERC20(token).balanceOf(address(pair)), senior, label);
    }

    function _assertRouterClean(OrderPlacement[] memory entries) internal view {
        assertEq(IERC20(WETH).balanceOf(address(router)), 0, "the router keeps no WETH");
        assertEq(IERC20(USDT0).balanceOf(address(router)), 0, "the router keeps no USDT0");
        assertEq(IERC20(WETH).allowance(address(router), address(pair)), 0, "no WETH allowance outlives the batch");
        assertEq(IERC20(USDT0).allowance(address(router), address(pair)), 0, "no USDT0 allowance outlives the batch");
        for (uint256 i; i < entries.length; ++i) {
            assertEq(
                pair.getLiquidityPosition(address(router), entries[i].tick).shares, 0, "the router holds no position"
            );
        }
    }

    function _permitInput(address token, uint256 amount) internal view returns (bytes memory input_) {
        (,, uint48 nonce) = IAllowanceTransfer(PERMIT2).allowance(maker, token, address(router));
        IAllowanceTransfer.PermitSingle memory permit = IAllowanceTransfer.PermitSingle({
            details: IAllowanceTransfer.PermitDetails({
                token: token,
                amount: uint160(amount),
                expiration: uint48(vm.getBlockTimestamp() + 1 hours),
                nonce: nonce
            }),
            spender: address(router),
            sigDeadline: vm.getBlockTimestamp() + 1 hours
        });
        bytes32 digest = keccak256(
            abi.encodePacked("\x19\x01", IAllowanceTransfer(PERMIT2).DOMAIN_SEPARATOR(), PermitHash.hash(permit))
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(makerKey, digest);
        input_ = abi.encode(permit, abi.encodePacked(r, s, v));
    }

    function _placeLiquidityInput(OrderPlacement memory e) internal view returns (bytes memory input_) {
        input_ = abi.encode(
            address(pair),
            e.tick,
            uint256(e.amount0Max),
            uint256(e.amount1Max),
            e.minShares,
            ActionConstants.MSG_SENDER,
            IUniPoolModule.PaymentType.Permit2
        );
    }

    function _placeOrdersWithPermits(OrderPlacement[] memory entries) internal {
        (uint256 weth, uint256 usdt0) = _totals(entries);
        bytes[] memory inputs = new bytes[](3);
        inputs[0] = _permitInput(WETH, weth);
        inputs[1] = _permitInput(USDT0, usdt0);
        inputs[2] = abi.encode(address(pair), entries, ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.Permit2);
        vm.prank(maker);
        LoanBook.routerExecute(router, abi.encodePacked(PERMIT, PERMIT, PLACE_ORDERS), inputs);
    }

    function test_fork_placeOrders_twoSidedDepositRangeEqualsTheSameSingles() public {
        OrderPlacement[] memory entries = _range(8);
        uint256 snapshot = vm.snapshotState();
        vm.prank(maker);
        pair.placeOrdersTracked(entries, address(0));
        bytes32 batched = _bookState(entries);
        for (uint256 i; i < entries.length; ++i) {
            assertGt(
                pair.getLiquidityPosition(maker, entries[i].tick).shares, 0, "every deposit opened its own position"
            );
        }
        _assertPairNotShort();
        vm.revertToState(snapshot);

        for (uint256 i; i < entries.length; ++i) {
            _placeSingle(entries[i]);
        }
        assertEq(_bookState(entries), batched, "real tokens, real loans: the batch books what the singles book");
        _assertPairNotShort();
    }

    function test_fork_router_placeOrders_withSignedPermit2() public {
        OrderPlacement[] memory entries = _range(5);
        (uint256 weth, uint256 usdt0) = _totals(entries);
        uint256 weth0 = IERC20(WETH).balanceOf(maker);
        uint256 usdt00 = IERC20(USDT0).balanceOf(maker);
        _placeOrdersWithPermits(entries);
        for (uint256 i; i < entries.length; ++i) {
            int24 tick = entries[i].tick;
            assertGt(pair.getLiquidityPosition(maker, tick).shares, 0, "every deposit rests for the signer");
        }
        assertEq(weth0 - IERC20(WETH).balanceOf(maker), weth, "one Permit2 pull of the WETH total");
        assertEq(usdt00 - IERC20(USDT0).balanceOf(maker), usdt0, "one Permit2 pull of the USDT0 total");
        _assertRouterClean(entries);
        _assertPairNotShort();
    }

    function test_fork_exitOrders_throughARouterDelegation() public {
        OrderPlacement[] memory entries = _range(5);
        vm.prank(maker);
        pair.placeOrdersTracked(entries, address(0));
        deal(USDT0, taker, 200_000e6);
        vm.startPrank(taker);
        IERC20(USDT0).approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: 100_000e6, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + 1 hours);

        OrderExit[] memory exits = new OrderExit[](entries.length);
        for (uint256 i; i < entries.length; ++i) {
            exits[i] = _closeExit(entries[entries.length - 1 - i].tick);
        }
        Delegation memory d = Delegation({
            actions: new Action[](1),
            executor: address(router),
            nonce: 1,
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            reusable: false
        });
        d.actions[0] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.EXIT_ORDERS), data: abi.encode(exits, maker) });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(makerKey, pair.hashDelegation(maker, d));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(pair), d, abi.encodePacked(r, s, v), LoanBook.batchesFor(address(pair), d));
        uint256 weth0 = IERC20(WETH).balanceOf(maker);
        uint256 usdt00 = IERC20(USDT0).balanceOf(maker);
        vm.prank(maker);
        LoanBook.routerExecute(router, abi.encodePacked(EXECUTE_FOR), inputs);
        for (uint256 i; i < entries.length; ++i) {
            int24 tick = entries[i].tick;
            assertEq(pair.getLiquidityPosition(maker, tick).shares, 0, "the whole range left in one signed batch");
        }
        assertGt(IERC20(WETH).balanceOf(maker) + IERC20(USDT0).balanceOf(maker), weth0 + usdt00, "the maker was paid");
        _assertRouterClean(entries);
        _assertPairNotShort();
    }

    function test_fork_gas_rangeOfTwenty() public {
        OrderPlacement[] memory entries = _range(10);
        uint256 snapshot = vm.snapshotState();

        uint256 singles;
        for (uint256 i; i < entries.length; ++i) {
            vm.roll(vm.getBlockNumber() + 1);
            vm.warp(vm.getBlockTimestamp() + 1);
            _placeSingle(entries[i]);
            singles += vm.lastCallGas().gasTotalUsed;
        }
        vm.revertToState(snapshot);

        vm.prank(maker);
        pair.placeOrdersTracked(entries, address(0));
        uint256 batch = vm.lastCallGas().gasTotalUsed;
        vm.revertToState(snapshot);

        bytes memory commands = new bytes(entries.length + 2);
        bytes[] memory inputs = new bytes[](entries.length + 2);
        (uint256 weth, uint256 usdt0) = _totals(entries);
        commands[0] = PERMIT;
        commands[1] = PERMIT;
        inputs[0] = _permitInput(WETH, weth);
        inputs[1] = _permitInput(USDT0, usdt0);
        for (uint256 i; i < entries.length; ++i) {
            commands[i + 2] = PLACE_LIQUIDITY;
            inputs[i + 2] = _placeLiquidityInput(entries[i]);
        }
        vm.prank(maker);
        LoanBook.routerExecute(router, commands, inputs);
        uint256 routerLoop = vm.lastCallGas().gasTotalUsed;
        vm.revertToState(snapshot);

        _placeOrdersWithPermits(entries);
        uint256 routerBatch = vm.lastCallGas().gasTotalUsed;

        _log("fork WETH/USDT0 8 loans liquidity x20 placeLiquidity singles", singles);
        _log("fork WETH/USDT0 8 loans liquidity x20 placeOrders", batch);
        _log("fork WETH/USDT0 8 loans liquidity x20 router 2 permits + 0x16 loop", routerLoop);
        _log("fork WETH/USDT0 8 loans liquidity x20 router 2 permits + 0x18", routerBatch);
        assertLt(batch, singles, "the batch beats the singles");
        assertLt(routerBatch, routerLoop, "the batch command beats the command loop");
        _assertPairNotShort();
    }
}
