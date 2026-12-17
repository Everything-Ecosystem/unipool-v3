// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ERC1967Utils } from "@openzeppelin-contracts-5/proxy/ERC1967/ERC1967Utils.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { UUPSUpgradeable } from "@openzeppelin-contracts-upgradeable-5/proxy/utils/UUPSUpgradeable.sol";
import { Lock } from "@uniswap-universal-router-2/contracts/base/Lock.sol";
import { IWETH9 } from "@uniswap/v4-periphery/src/interfaces/external/IWETH9.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { UniPoolRouter } from "../../../src/UniPoolRouter/UniPoolRouter.sol";
import {
    Action,
    BorrowMultipleParams,
    Delegation,
    LoanParams,
    OrderPlacement,
    TickFill
} from "../../../src/UniPoolTypes.sol";
import { IUniPoolCapacityModelCurve } from "../../../src/interfaces/IUniPoolCapacityModelCurve.sol";
import { IUniPoolFactory } from "../../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolMintCallback } from "../../../src/interfaces/IUniPoolMintCallback.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { deployRouterProxyWithKyber, deployUniPoolRouter } from "../../utils/RouterProxy.sol";
import { MaliciousAggregator, MockAggregator, MockMorpho } from "./utils/Mocks.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract RouterWithoutFactoryTest is UniPoolRouterFixture {
    uint256 internal constant POOL_COMMANDS = 17;
    uint256 internal constant UNDEFINED_POOL_BAND_BYTES = 15;
    uint256 internal constant PULLED = 10e18;
    uint256 internal constant KYBER_OUT = 4e18;

    MockMorpho internal morpho;
    MockAggregator internal nordstern;
    MockAggregator internal kyber;
    UniPoolRouter internal bare;

    function setUp() public override {
        super.setUp();
        morpho = new MockMorpho();
        nordstern = new MockAggregator();
        kyber = new MockAggregator();
        bare = UniPoolRouter(
            payable(deployRouterProxyWithKyber(
                    address(
                        deployUniPoolRouter(
                            IUniPoolFactory(address(0)), IAllowanceTransfer(address(permit2)), IWETH9(address(weth))
                        )
                    ),
                    owner,
                    address(enso),
                    address(morpho),
                    address(nordstern),
                    address(kyber)
                ))
        );
        token0.mint(trader, 100e18);
        token1.mint(trader, 100e18);
        token1.mint(address(morpho), 1000e18);
        vm.deal(trader, 10 ether);
        vm.startPrank(trader);
        token0.approve(address(bare), type(uint256).max);
        token1.approve(address(bare), type(uint256).max);
        token0.approve(address(permit2), type(uint256).max);
        token1.approve(address(permit2), type(uint256).max);
        vm.stopPrank();
    }

    function test_getters_zeroFactory_theCommonWiringStands() public view {
        assertEq(address(bare.getFactory()), address(0), "no factory");
        assertEq(address(bare.getPermit2()), address(permit2), "permit2");
        assertEq(address(bare.getWeth9()), address(weth), "weth9");
        assertEq(bare.getEnso(), address(enso), "enso");
        assertEq(address(bare.getMorpho()), address(morpho), "morpho");
        assertEq(bare.getNordstern(), address(nordstern), "nordstern");
        assertEq(bare.getKyber(), address(kyber), "kyber");
        assertEq(bare.owner(), owner, "owner");
    }

    function test_execute_everyPoolCommand_revertsRouterFactoryNotWired_andMovesNothing() public {
        (uint256[] memory commands, bytes[] memory poolInputs) = _poolCommands();
        uint256[] memory before = _balances();
        for (uint256 i; i < commands.length; ++i) {
            bytes[] memory single = new bytes[](1);
            single[0] = poolInputs[i];
            vm.expectRevert(IUniPoolRouter.RouterFactoryNotWired.selector);
            vm.prank(trader);
            bare.execute(abi.encodePacked(bytes1(uint8(commands[i]))), single);

            bytes[] memory afterAPull = new bytes[](2);
            afterAPull[0] = abi.encode(address(token0), ActionConstants.ADDRESS_THIS, uint160(PULLED));
            afterAPull[1] = poolInputs[i];
            vm.expectRevert(IUniPoolRouter.RouterFactoryNotWired.selector);
            vm.prank(trader);
            bare.execute(
                abi.encodePacked(bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM)), bytes1(uint8(commands[i]))),
                afterAPull,
                vm.getBlockTimestamp()
            );

            vm.expectRevert(IUniPoolRouter.RouterFactoryNotWired.selector);
            vm.prank(address(bare));
            bare.dispatch(bytes1(uint8(commands[i])), poolInputs[i]);
        }
        assertEq(_balances(), before, "no token moved");
        assertEq(morpho.calls(), 0, "the morpho flash source was never reached");
        _assertBareHoldsNothing();
    }

    function test_execute_flaggedPoolCommand_isSkipped_andTheSweepReturnsTheWholePull() public {
        (uint256[] memory commands, bytes[] memory poolInputs) = _poolCommands();
        uint256[] memory before = _balances();
        bytes[] memory inputs = new bytes[](3);
        inputs[0] = abi.encode(address(token0), ActionConstants.ADDRESS_THIS, uint160(PULLED));
        inputs[2] = abi.encode(address(token0), ActionConstants.MSG_SENDER, PULLED, uint256(0));
        for (uint256 i; i < commands.length; ++i) {
            inputs[1] = poolInputs[i];
            vm.prank(trader);
            bare.execute(
                abi.encodePacked(
                    bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM)),
                    bytes1(uint8(commands[i])) | Commands.FLAG_ALLOW_REVERT,
                    bytes1(uint8(Commands.SWEEP))
                ),
                inputs
            );
        }
        assertEq(_balances(), before, "every pull came back to the trader");
        assertEq(morpho.calls(), 0, "the morpho flash source was never reached");
        _assertBareHoldsNothing();
    }

    function test_execute_undefinedPoolBandBytes_stillRevertInvalidCommandType_flaggedOrNot() public {
        bytes[] memory inputs = new bytes[](1);
        uint256 undefinedBytes;
        for (uint256 command; command < Commands.SECOND_IF_BOUNDARY; ++command) {
            if (command <= Commands.UNIPOOL_SWAP_EXACT_OUT_HINTED) continue;
            if (command >= Commands.FIRST_IF_BOUNDARY && command <= Commands.UNIPOOL_FILL_TICKS) continue;
            ++undefinedBytes;
            bytes1 plain = bytes1(uint8(command));
            vm.expectRevert(abi.encodeWithSelector(IUniPoolRouter.InvalidCommandType.selector, command));
            bare.execute(abi.encodePacked(plain), inputs);
            vm.expectRevert(abi.encodeWithSelector(IUniPoolRouter.InvalidCommandType.selector, command));
            bare.execute(abi.encodePacked(plain | Commands.FLAG_ALLOW_REVERT), inputs);
        }
        assertEq(undefinedBytes, UNDEFINED_POOL_BAND_BYTES, "fifteen pool-band bytes are undefined");
    }

    function test_pairCallbacks_fromALivePair_revertRouterFactoryNotWired() public {
        bytes memory payFromTrader = abi.encode(IUniPoolModule.PaymentType.TransferFrom, trader);
        bytes memory flashData = abi.encode(address(token1), uint256(1e18), bytes(""), new bytes[](0));
        uint256[] memory before = _balances();

        vm.startPrank(address(pair));
        vm.expectRevert(IUniPoolRouter.RouterFactoryNotWired.selector);
        bare.uniPoolMintCallback(
            IUniPoolMintCallback.MintCallbackData({
                token0: address(token0), token1: address(token1), amount0: 1e18, amount1: 1e18, data: payFromTrader
            })
        );
        vm.expectRevert(IUniPoolRouter.RouterFactoryNotWired.selector);
        bare.uniPoolSwapCallback(
            IERC20(address(token0)),
            1e18,
            abi.encode(
                IUniPoolModule.SwapCallbackData({
                    path: abi.encodePacked(address(token0), address(pair), address(token1)),
                    payer: trader,
                    payment: IUniPoolModule.PaymentType.TransferFrom
                })
            )
        );
        vm.expectRevert(IUniPoolRouter.RouterFactoryNotWired.selector);
        bare.uniPoolPairBorrowCallback(IERC20(address(token1)), 1e18, trader, 0, feeCollector, payFromTrader);
        vm.expectRevert(IUniPoolRouter.RouterFactoryNotWired.selector);
        bare.uniPoolPairRepayCallback(IERC20(address(token0)), 1e18, trader, payFromTrader);
        vm.expectRevert(IUniPoolRouter.RouterUnexpectedFlashCallback.selector);
        bare.onUniPoolFlashLoan(address(token1), 1e18, 0, flashData);
        vm.stopPrank();

        vm.expectRevert(IUniPoolRouter.RouterUnexpectedFlashCallback.selector);
        vm.prank(address(morpho));
        bare.onMorphoFlashLoan(1e18, flashData);

        assertEq(_balances(), before, "no token moved");
    }

    function test_ensoSwap_maliciousAggregator_everyPoolReentryIsRefused() public {
        MaliciousAggregator malicious = new MaliciousAggregator();
        bare.setEnso(address(malicious));
        _assertEveryPoolReentryIsRefused(malicious, Commands.ENSO_SWAP);
    }

    function test_kyberSwap_maliciousAggregator_everyPoolReentryIsRefused() public {
        MaliciousAggregator malicious = new MaliciousAggregator();
        bare.setKyber(address(malicious));
        _assertEveryPoolReentryIsRefused(malicious, Commands.KYBER_SWAP);
    }

    function test_kyberSwap_runsWithoutAFactory_whileEveryPoolCommandOfItsBatchIsRefused() public {
        (uint256[] memory commands, bytes[] memory poolInputs) = _poolCommands();
        bytes[] memory inputs = new bytes[](4);
        inputs[0] = abi.encode(address(token0), ActionConstants.ADDRESS_THIS, uint160(PULLED));
        inputs[1] = abi.encode(
            address(token0),
            address(token1),
            uint256(0),
            abi.encodeCall(
                MockAggregator.mockSwap, (address(token0), PULLED, address(token1), KYBER_OUT, address(bare))
            )
        );
        inputs[3] = abi.encode(address(token1), ActionConstants.MSG_SENDER, KYBER_OUT, uint256(0));
        for (uint256 i; i < commands.length; ++i) {
            token0.mint(trader, PULLED);
            token1.mint(address(kyber), KYBER_OUT);
            inputs[2] = poolInputs[i];
            uint256[] memory before = _balances();

            vm.expectRevert(IUniPoolRouter.RouterFactoryNotWired.selector);
            vm.prank(trader);
            bare.execute(
                abi.encodePacked(
                    bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM)),
                    bytes1(uint8(Commands.KYBER_SWAP)),
                    bytes1(uint8(commands[i])),
                    bytes1(uint8(Commands.SWEEP))
                ),
                inputs
            );
            assertEq(_balances(), before, "the refused batch moved nothing");

            uint256 traderToken0Before = token0.balanceOf(trader);
            uint256 traderToken1Before = token1.balanceOf(trader);
            vm.prank(trader);
            bare.execute(
                abi.encodePacked(
                    bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM)),
                    bytes1(uint8(Commands.KYBER_SWAP)),
                    bytes1(uint8(commands[i])) | Commands.FLAG_ALLOW_REVERT,
                    bytes1(uint8(Commands.SWEEP))
                ),
                inputs
            );
            assertEq(token0.balanceOf(trader), traderToken0Before - PULLED, "the input left the trader");
            assertEq(token1.balanceOf(trader), traderToken1Before + KYBER_OUT, "the kyber output reached the trader");
            _assertBareHoldsNothing();
        }
        assertEq(token0.balanceOf(address(kyber)), PULLED * commands.length, "kyber took every input");
        assertEq(morpho.calls(), 0, "the morpho flash source was never reached");
    }

    function test_permit2ThenAggregatorSwapThenSweep_runsWithoutAFactory() public {
        uint256[3] memory venues = [Commands.ENSO_SWAP, Commands.NORDSTERN_SWAP, Commands.KYBER_SWAP];
        address[3] memory aggregators = [address(enso), address(nordstern), address(kyber)];
        IAllowanceTransfer.PermitSingle memory permitSingle = IAllowanceTransfer.PermitSingle({
            details: IAllowanceTransfer.PermitDetails({
                token: address(token0),
                amount: uint160(PULLED),
                expiration: uint48(vm.getBlockTimestamp() + 1 days),
                nonce: 0
            }),
            spender: address(bare),
            sigDeadline: vm.getBlockTimestamp() + 1 hours
        });
        for (uint256 i; i < venues.length; ++i) {
            token1.mint(aggregators[i], 4e18);
            uint256 traderToken0Before = token0.balanceOf(trader);
            uint256 traderToken1Before = token1.balanceOf(trader);

            bytes[] memory inputs = new bytes[](4);
            inputs[0] = abi.encode(permitSingle, bytes(hex"c0ffee"));
            inputs[1] = abi.encode(address(token0), ActionConstants.ADDRESS_THIS, uint160(PULLED));
            inputs[2] = abi.encode(
                address(token0),
                address(token1),
                uint256(0),
                abi.encodeCall(MockAggregator.mockSwap, (address(token0), PULLED, address(token1), 4e18, address(bare)))
            );
            inputs[3] = abi.encode(address(token1), ActionConstants.MSG_SENDER, uint256(4e18), uint256(0));
            vm.prank(trader);
            bare.execute(
                abi.encodePacked(
                    bytes1(uint8(Commands.PERMIT2_PERMIT)),
                    bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM)),
                    bytes1(uint8(venues[i])),
                    bytes1(uint8(Commands.SWEEP))
                ),
                inputs
            );

            (address permitted,,,, address spender,,) = permit2.lastPermit(trader);
            assertEq(permitted, address(token0), "the permit reached permit2");
            assertEq(spender, address(bare), "the permit names the router");
            assertEq(token0.balanceOf(trader), traderToken0Before - PULLED, "the input left the trader");
            assertEq(token1.balanceOf(trader), traderToken1Before + 4e18, "the output reached the trader");
            assertEq(token0.balanceOf(aggregators[i]), PULLED, "the aggregator took the input");
            _assertBareHoldsNothing();
        }
    }

    function test_wrapTransferUnwrap_runWithoutAFactory() public {
        uint256 traderEthBefore = trader.balance;
        bytes[] memory inputs = new bytes[](3);
        inputs[0] = abi.encode(ActionConstants.ADDRESS_THIS, uint256(1 ether));
        inputs[1] = abi.encode(address(weth), ActionConstants.MSG_SENDER, uint256(0.25 ether));
        inputs[2] = abi.encode(ActionConstants.MSG_SENDER, uint256(0.75 ether));

        vm.prank(trader);
        bare.execute{ value: 1 ether }(
            abi.encodePacked(
                bytes1(uint8(Commands.WRAP_ETH)), bytes1(uint8(Commands.TRANSFER)), bytes1(uint8(Commands.UNWRAP_ETH))
            ),
            inputs
        );

        assertEq(weth.balanceOf(trader), 0.25 ether, "the transfer delivered weth");
        assertEq(trader.balance, traderEthBefore - 0.25 ether, "the unwrap returned the rest as ether");
        _assertBareHoldsNothing();
    }

    function test_upgrade_toAnImplementationWithTheFactory_keepsTheStorage_andRunsPoolCommands() public {
        UUPSUpgradeable(address(bare))
            .upgradeToAndCall(
                address(
                    deployUniPoolRouter(
                        IUniPoolFactory(address(factory)), IAllowanceTransfer(address(permit2)), IWETH9(address(weth))
                    )
                ),
                ""
            );

        assertEq(address(bare.getFactory()), address(factory), "the factory is wired");
        assertEq(bare.owner(), owner, "owner");
        assertEq(bare.getEnso(), address(enso), "enso");
        assertEq(address(bare.getMorpho()), address(morpho), "morpho");
        assertEq(bare.getNordstern(), address(nordstern), "nordstern");
        assertEq(bare.getKyber(), address(kyber), "kyber");
        assertEq(address(bare.getPermit2()), address(permit2), "permit2");
        assertEq(address(bare.getWeth9()), address(weth), "weth9");

        uint256 traderToken0Before = token0.balanceOf(trader);
        uint256 traderToken1Before = token1.balanceOf(trader);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(
            uint256(1e18),
            uint128(1),
            _path(address(token0), address(token1)),
            ActionConstants.MSG_SENDER,
            IUniPoolModule.PaymentType.TransferFrom
        );
        vm.prank(trader);
        bare.execute(abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN))), inputs);
        assertEq(token0.balanceOf(trader), traderToken0Before - 1e18, "the swap took its input");
        assertGt(token1.balanceOf(trader), traderToken1Before, "the swap delivered its output");

        inputs[0] = abi.encode(address(morpho), address(token1), uint256(100e18), bytes(""), new bytes[](0));
        bare.execute(abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_FLASH))), inputs);
        assertEq(morpho.calls(), 1, "the kept morpho serves a flash");

        _assertBareHoldsNothing();
        _assertPairNotShort(IUniPoolPair(address(pair)), IERC20(address(token0)), true, "token0");
        _assertPairNotShort(IUniPoolPair(address(pair)), IERC20(address(token1)), false, "token1");
    }

    function test_upgrade_withoutAFactory_takesAnotherWithoutOne_andRefusesAnotherPermit2OrWeth9() public {
        address next = address(
            deployUniPoolRouter(
                IUniPoolFactory(address(0)), IAllowanceTransfer(address(permit2)), IWETH9(address(weth))
            )
        );
        UUPSUpgradeable(address(bare)).upgradeToAndCall(next, "");
        assertEq(
            address(uint160(uint256(vm.load(address(bare), ERC1967Utils.IMPLEMENTATION_SLOT)))),
            next,
            "a router without a factory takes another without one"
        );
        assertEq(address(bare.getFactory()), address(0), "still no factory");
        assertEq(bare.getKyber(), address(kyber), "kyber is kept");

        address otherPermit2 = address(
            deployUniPoolRouter(
                IUniPoolFactory(address(factory)), IAllowanceTransfer(address(0x9E2)), IWETH9(address(weth))
            )
        );
        vm.expectRevert(
            abi.encodeWithSelector(
                IUniPoolRouter.RouterUpgradeRepointsPermit2.selector, address(permit2), address(0x9E2)
            )
        );
        UUPSUpgradeable(address(bare)).upgradeToAndCall(otherPermit2, "");

        address otherWeth = address(
            deployUniPoolRouter(
                IUniPoolFactory(address(factory)), IAllowanceTransfer(address(permit2)), IWETH9(address(0x3E7))
            )
        );
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolRouter.RouterUpgradeRepointsWeth9.selector, address(weth), address(0x3E7))
        );
        UUPSUpgradeable(address(bare)).upgradeToAndCall(otherWeth, "");

        assertEq(
            address(uint160(uint256(vm.load(address(bare), ERC1967Utils.IMPLEMENTATION_SLOT)))),
            next,
            "the proxy keeps its implementation"
        );
    }

    function _assertEveryPoolReentryIsRefused(MaliciousAggregator malicious, uint256 venue) internal {
        address attacker = makeAddr("attacker");
        malicious.arm(address(bare), address(token1), attacker);
        token0.mint(address(bare), 10e18);
        token1.mint(address(bare), 20e18);

        bytes[] memory inputs = new bytes[](1);
        inputs[0] =
            abi.encode(address(token0), address(token1), uint256(0), abi.encodeCall(MaliciousAggregator.attack, ()));
        vm.prank(trader);
        bare.execute(abi.encodePacked(bytes1(uint8(venue))), inputs);

        assertEq(malicious.executeError(), Lock.ContractLocked.selector, "reentrant execute");
        assertEq(
            malicious.flashCallbackError(), IUniPoolRouter.RouterUnexpectedFlashCallback.selector, "flash callback"
        );
        assertEq(
            malicious.morphoCallbackError(), IUniPoolRouter.RouterUnexpectedFlashCallback.selector, "morpho callback"
        );
        assertEq(malicious.mintCallbackError(), IUniPoolRouter.RouterFactoryNotWired.selector, "mint callback");
        assertEq(malicious.borrowCallbackError(), IUniPoolRouter.RouterFactoryNotWired.selector, "borrow callback");
        assertEq(malicious.repayCallbackError(), IUniPoolRouter.RouterFactoryNotWired.selector, "repay callback");
        assertEq(malicious.swapCallbackError(), IUniPoolRouter.RouterFactoryNotWired.selector, "swap callback");
        assertFalse(malicious.stoleOtherBalance(), "no unrelated balance was spent");
        assertEq(token0.balanceOf(attacker) + token1.balanceOf(attacker), 0, "the attacker received nothing");
        assertEq(token0.balanceOf(address(bare)), 10e18, "the router's token0 is untouched");
        assertEq(token1.balanceOf(address(bare)), 20e18, "the router's token1 is untouched");
    }

    function _poolCommands() internal view returns (uint256[] memory commands_, bytes[] memory inputs_) {
        commands_ = new uint256[](POOL_COMMANDS);
        inputs_ = new bytes[](POOL_COMMANDS);
        IUniPoolModule.PaymentType fromTrader = IUniPoolModule.PaymentType.TransferFrom;
        address to = ActionConstants.MSG_SENDER;
        bytes memory swapIn = abi.encode(PULLED, uint128(1), _path(address(token0), address(token1)), to, fromTrader);
        bytes memory swapOut =
            abi.encode(PULLED, uint128(1e18), _path(address(token0), address(token1)), to, fromTrader);

        (commands_[0], inputs_[0]) = (Commands.UNIPOOL_SWAP_EXACT_IN, swapIn);
        (commands_[1], inputs_[1]) = (Commands.UNIPOOL_SWAP_EXACT_OUT, swapOut);
        (commands_[2], inputs_[2]) =
        (
            Commands.UNIPOOL_ADD_LIQUIDITY,
            abi.encode(
                IUniPoolModule.AddLiquidityParams({
                    pair: address(pair),
                    tokenA: address(token0),
                    tokenB: address(token1),
                    amountADesired: PULLED,
                    amountBDesired: PULLED / 2,
                    amountAMin: 0,
                    amountBMin: 0,
                    vrAMaxDelta: type(uint256).max,
                    vrBMaxDelta: type(uint256).max,
                    to: to
                }),
                fromTrader
            )
        );
        (commands_[3], inputs_[3]) =
        (
            Commands.UNIPOOL_REMOVE_LIQUIDITY,
            abi.encode(
                IUniPoolModule.RemoveLiquidityParams({
                    pair: address(pair),
                    tokenA: address(token0),
                    tokenB: address(token1),
                    liquidity: 1e18,
                    amountAMin: 0,
                    amountBMin: 0,
                    to: to
                }),
                fromTrader
            )
        );
        (commands_[4], inputs_[4]) = (Commands.UNIPOOL_SWAP_EXACT_IN_HINTED, bytes.concat(swapIn, bytes32(uint256(1))));
        (commands_[5], inputs_[5]) =
        (Commands.UNIPOOL_SWAP_EXACT_OUT_HINTED, bytes.concat(swapOut, bytes32(uint256(1))));

        LoanParams[] memory loans = new LoanParams[](1);
        loans[0] = LoanParams({ amountOut: 1e18, liquidationTick: 100, maxCollateralIn: type(uint128).max });
        (commands_[6], inputs_[6]) =
        (
            Commands.UNIPOOL_BORROW_MULTIPLE,
            abi.encode(
                address(pair),
                BorrowMultipleParams({ isToken0: true, loanParams: loans, owner: trader, to: to, callbackData: "" }),
                fromTrader
            )
        );
        (commands_[7], inputs_[7]) =
        (
            Commands.UNIPOOL_EXECUTE_FOR,
            abi.encode(
                address(pair),
                Delegation({
                    actions: new Action[](0),
                    executor: address(bare),
                    nonce: 0,
                    deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                    reusable: false
                }),
                new bytes(65),
                new bytes[](0)
            )
        );
        (commands_[8], inputs_[8]) = (Commands.UNIPOOL_LIQUIDATE, abi.encode(address(pair)));

        bytes[] memory subInputs = new bytes[](1);
        subInputs[0] = abi.encode(
            uint256(100e18),
            uint128(1),
            _path(address(token1), address(token0)),
            ActionConstants.ADDRESS_THIS,
            IUniPoolModule.PaymentType.Transfer
        );
        (commands_[9], inputs_[9]) =
        (
            Commands.UNIPOOL_FLASH,
            abi.encode(
                address(morpho),
                address(token1),
                uint256(100e18),
                abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN))),
                subInputs
            )
        );
        (commands_[10], inputs_[10]) = (Commands.UNIPOOL_LEND, abi.encode(address(pair), true, PULLED, to, fromTrader));
        (commands_[11], inputs_[11]) =
        (Commands.UNIPOOL_PLACE_ORDER, abi.encode(address(pair), true, int24(100), PULLED, false, to, fromTrader));
        (commands_[12], inputs_[12]) =
        (
            Commands.UNIPOOL_PLACE_LIQUIDITY,
            abi.encode(address(pair), int24(100), PULLED, PULLED / 2, uint128(1), to, fromTrader)
        );
        (commands_[13], inputs_[13]) =
        (
            Commands.UNIPOOL_FILL_TICK,
            abi.encode(address(pair), false, int24(100), PULLED, uint128(1e18), to, fromTrader)
        );

        OrderPlacement[] memory orders = new OrderPlacement[](1);
        orders[0] = OrderPlacement({
            isLiquidity: false,
            inputIsToken0: true,
            isLent: false,
            tick: 100,
            inputAmount: uint128(PULLED),
            amount0Max: 0,
            amount1Max: 0,
            minShares: 0
        });
        (commands_[14], inputs_[14]) =
        (Commands.UNIPOOL_PLACE_ORDERS, abi.encode(address(pair), orders, to, fromTrader));

        IUniPoolCapacityModelCurve.CapacityHint[] memory hints = new IUniPoolCapacityModelCurve.CapacityHint[](1);
        hints[0] = IUniPoolCapacityModelCurve.CapacityHint({ isOrder: false, isToken0: true, tick: 100, legs: 1 });
        (commands_[15], inputs_[15]) = (Commands.UNIPOOL_CAPACITY_HINT, abi.encode(address(pair), hints));

        TickFill[] memory fills = new TickFill[](1);
        fills[0] = TickFill({ tick: 100, amountOut: 1e18 });
        (commands_[16], inputs_[16]) =
        (Commands.UNIPOOL_FILL_TICKS, abi.encode(address(pair), false, PULLED, fills, to, fromTrader));
    }

    function _balances() internal view returns (uint256[] memory balances_) {
        address[8] memory holders = [
            trader,
            address(pair),
            address(pairBC),
            address(bare),
            address(morpho),
            address(enso),
            address(nordstern),
            address(kyber)
        ];
        IERC20[4] memory tokens =
            [IERC20(address(token0)), IERC20(address(token1)), IERC20(address(tokenC)), IERC20(address(weth))];
        uint256 width = tokens.length + 1;
        balances_ = new uint256[](holders.length * width);
        for (uint256 h; h < holders.length; ++h) {
            for (uint256 t; t < tokens.length; ++t) {
                balances_[h * width + t] = tokens[t].balanceOf(holders[h]);
            }
            balances_[h * width + tokens.length] = holders[h].balance;
        }
    }

    function _assertBareHoldsNothing() internal view {
        assertEq(token0.balanceOf(address(bare)), 0, "the router holds no token0");
        assertEq(token1.balanceOf(address(bare)), 0, "the router holds no token1");
        assertEq(tokenC.balanceOf(address(bare)), 0, "the router holds no tokenC");
        assertEq(weth.balanceOf(address(bare)), 0, "the router holds no weth");
        assertEq(address(bare).balance, 0, "the router holds no ether");
    }
}
