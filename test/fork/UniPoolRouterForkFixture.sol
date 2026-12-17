// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IWETH9 } from "@uniswap/v4-periphery/src/interfaces/external/IWETH9.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { Test } from "forge-std/Test.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";
import { PermitHash } from "permit2/src/libraries/PermitHash.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { Commands } from "../../src/UniPoolRouter/Commands.sol";
import { UniPoolRouter } from "../../src/UniPoolRouter/UniPoolRouter.sol";
import { BorrowMultipleParams, LoanParams } from "../../src/UniPoolTypes.sol";
import { IMorpho } from "../../src/interfaces/IMorpho.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolModule } from "../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolRouter } from "../../src/interfaces/IUniPoolRouter.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deployUniPoolRouter } from "../utils/RouterProxy.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { ForkRoutes } from "./fixtures/ForkRoutes.sol";

abstract contract UniPoolRouterForkFixture is Test {
    uint256 internal constant BASE_CHAIN_ID = 8453;
    address internal constant WETH = 0x4200000000000000000000000000000000000006;
    address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address internal constant ENSO = 0xF75584eF6673aD213a685a1B58Cc0330B8eA22Cf;
    address internal constant NORDSTERN = 0xC87De04e2EC1F4282dFF2933A2D58199f688fC3d;
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address internal constant FEE_COLLECTOR = address(0xFEE);
    address internal constant LP = address(0xA11CE);

    int16 internal constant LIQUIDATION_MARGIN_TICKS = 30;

    bytes internal constant FLASH = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_FLASH)));
    bytes internal constant BORROW = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_BORROW_MULTIPLE)));
    bytes internal constant EXECUTE_FOR = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_EXECUTE_FOR)));
    bytes internal constant SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));
    bytes internal constant PERMIT = abi.encodePacked(bytes1(uint8(Commands.PERMIT2_PERMIT)));
    bytes internal constant PULL = abi.encodePacked(bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM)));
    bytes internal constant ENSO_SWAP = abi.encodePacked(bytes1(uint8(Commands.ENSO_SWAP)));
    bytes internal constant NORDSTERN_SWAP = abi.encodePacked(bytes1(uint8(Commands.NORDSTERN_SWAP)));

    UniPoolFactory internal factory;
    IUniPoolPair internal pair;
    UniPoolRouter internal router;
    address internal trader;
    uint256 internal traderKey;

    function setUp() public virtual {
        if (bytes(vm.envOr("URL_BASE_MAINNET", string(""))).length == 0) vm.skip(true);
        vm.createSelectFork("base", ForkRoutes.FORK_BLOCK);
        assertEq(block.chainid, BASE_CHAIN_ID, "URL_BASE_MAINNET is not a Base RPC");

        UpgradeableBeacon beacon =
            deployUpgradeableBeacon(address(deployUniPoolPair(address(deployUniPoolPairViews()))), address(this));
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

        deal(WETH, address(this), ForkRoutes.PAIR_WETH_SEED);
        deal(USDC, address(this), ForkRoutes.PAIR_USDC_SEED);
        IERC20(WETH).approve(address(factory), ForkRoutes.PAIR_WETH_SEED);
        IERC20(USDC).approve(address(factory), ForkRoutes.PAIR_USDC_SEED);
        (pair,) = createOpenPair(factory, WETH, USDC, 10_000, ForkRoutes.PAIR_WETH_SEED, ForkRoutes.PAIR_USDC_SEED, LP);

        address implementation =
            address(deployUniPoolRouter(IUniPoolFactory(address(factory)), IAllowanceTransfer(PERMIT2), IWETH9(WETH)));
        bytes memory initialization =
            abi.encodeCall(IUniPoolRouter.initialize, (address(this), ENSO, IMorpho(MORPHO), NORDSTERN));
        vm.prank(makeAddr("unipool-v3-fork-router-deployer"));
        router = UniPoolRouter(payable(address(deployERC1967Proxy(implementation, initialization))));
        assertEq(address(router), ForkRoutes.ROUTER, "the routes were quoted for another Router address");
        assertEq(address(router.getMorpho()), MORPHO, "Morpho is wired at initialize");
        assertEq(router.getNordstern(), NORDSTERN, "Nordstern is wired at initialize");

        (trader, traderKey) = makeAddrAndKey("unipool-v3-fork-trader");
        assertEq(trader, ForkRoutes.TRADER, "the routes were quoted for another trader");
        vm.startPrank(trader);
        IERC20(WETH).approve(PERMIT2, type(uint256).max);
        IERC20(USDC).approve(PERMIT2, type(uint256).max);
        vm.stopPrank();

        vm.label(WETH, "WETH");
        vm.label(USDC, "USDC");
        vm.label(MORPHO, "MorphoBlue");
        vm.label(ENSO, "EnsoRouter");
        vm.label(NORDSTERN, "NordsternGuard");
        vm.label(PERMIT2, "Permit2");
        vm.label(address(router), "UniPoolRouter");
        vm.label(address(pair), "UniPoolPair WETH/USDC");
    }

    function _permitInput(address token, uint256 amount) internal view returns (bytes memory input_) {
        (,, uint48 nonce) = IAllowanceTransfer(PERMIT2).allowance(trader, token, address(router));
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
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(traderKey, digest);
        input_ = abi.encode(permit, abi.encodePacked(r, s, v));
    }

    function _pullInput(address token, uint256 amount) internal pure returns (bytes memory input_) {
        input_ = abi.encode(token, ActionConstants.ADDRESS_THIS, uint160(amount));
    }

    function _aggregatorInput(address tokenIn, address tokenOut, bytes memory route)
        internal
        pure
        returns (bytes memory input_)
    {
        input_ = abi.encode(tokenIn, tokenOut, uint256(0), route);
    }

    function _flashInput(address source, uint256 amount, bytes memory commands, bytes[] memory inputs)
        internal
        pure
        returns (bytes memory input_)
    {
        input_ = abi.encode(source, USDC, amount, commands, inputs);
    }

    function _sweepInput(address token) internal pure returns (bytes memory input_) {
        input_ = abi.encode(token, ActionConstants.MSG_SENDER, uint256(0), uint256(0));
    }

    function _borrowInput(uint128 amount, int24 liquidationTick) internal view returns (bytes memory input_) {
        LoanParams[] memory loanParams = new LoanParams[](1);
        loanParams[0] =
            LoanParams({ amountOut: amount, liquidationTick: liquidationTick, maxCollateralIn: type(uint128).max });
        BorrowMultipleParams memory params = BorrowMultipleParams({
            isToken0: false,
            loanParams: loanParams,
            owner: ActionConstants.MSG_SENDER,
            to: ActionConstants.ADDRESS_THIS,
            callbackData: ""
        });
        input_ = abi.encode(address(pair), params, IUniPoolModule.PaymentType.Transfer);
    }

    function _liquidationTick() internal view returns (int24 tick_) {
        (uint256 priceBuy,) = pair.getPriceBand();
        tick_ = pair.calcTickAtPrice(
            priceBuy, pair.previewInterestMultiplier1(vm.getBlockTimestamp()), pair.previewYieldAccumulator(false), true
        ) + pair.getTickBuffer() + LIQUIDATION_MARGIN_TICKS;
    }

    function _assertPairNotShort() internal view {
        _assertSideNotShort(WETH, true, "the pair is short on WETH");
        _assertSideNotShort(USDC, false, "the pair is short on USDC");
    }

    function _assertSideNotShort(address token, bool isToken0, string memory label) internal view {
        (uint128 orderBalance, uint128 collateralBalance, uint128 supplyBalance,,, uint256 fillClaimsOwed) =
            pair.getSideLedger(isToken0);
        uint256 senior = uint256(orderBalance) + collateralBalance + supplyBalance + fillClaimsOwed
            + pair.getRealizedFeeReserve(isToken0);
        assertGe(IERC20(token).balanceOf(address(pair)), senior, label);
    }

    function _assertRouterEmpty() internal view {
        assertEq(IERC20(WETH).balanceOf(address(router)), 0, "the router keeps no WETH");
        assertEq(IERC20(USDC).balanceOf(address(router)), 0, "the router keeps no USDC");
        assertEq(address(router).balance, 0, "the router keeps no ETH");
        address[4] memory spenders = [ENSO, NORDSTERN, MORPHO, address(pair)];
        for (uint256 i; i < spenders.length; ++i) {
            assertEq(IERC20(WETH).allowance(address(router), spenders[i]), 0, "the router leaves no WETH allowance");
            assertEq(IERC20(USDC).allowance(address(router), spenders[i]), 0, "the router leaves no USDC allowance");
        }
    }
}
