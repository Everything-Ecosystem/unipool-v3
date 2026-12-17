// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { Action, BorrowParams, Delegation, LoanId, LoanParams, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

using LoanBook for UniPoolPair;

abstract contract UniPoolPairRepayDoorFixture is Test {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant SIGNER_PK = 0x5161E;
    uint128 internal constant LOAN = 1000e18;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal signer;
    address internal keeper = address(0x5EED);
    address internal stranger = address(0xBAD);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPair internal pair;

    function setUp() public virtual {
        signer = vm.addr(SIGNER_PK);
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        UpgradeableBeacon beacon =
            deployUpgradeableBeacon(address(deployUniPoolPair(address(deployUniPoolPairViews()))), owner);
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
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
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(
            factory, address(token0), address(token1), OnePercentGrid.TIER, 2_000_000e18, 1_000_000e18, lp
        );
        pair = UniPoolPair(address(p));
        _fund(signer);
        _fund(keeper);
        _fund(stranger);
        _fund(address(this));
    }

    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function _fund(address who) internal {
        token0.mint(who, 10_000_000e18);
        token1.mint(who, 10_000_000e18);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _openLoan(address who, bool debtIsToken0, int24 tickOffset) internal returns (LoanId loanId_) {
        pair.updateState();
        BorrowParams memory params = BorrowParams({
            isToken0: debtIsToken0,
            loanParams: LoanParams({
                amountOut: LOAN,
                liquidationTick: _liquidationTick(debtIsToken0) + tickOffset,
                maxCollateralIn: type(uint128).max
            }),
            owner: who,
            to: who,
            callbackData: ""
        });
        vm.prank(who);
        (loanId_,) = pair.borrowTracked(params);
    }

    function _liquidationTick(bool debtIsToken0) internal view returns (int24 tick_) {
        (uint256 reserve0, uint256 reserve1) = _views().getReserves();
        uint256 price = debtIsToken0 ? reserve1 * WAD / reserve0 : reserve0 * WAD / reserve1;
        uint256 multiplier = debtIsToken0 ? _views().getInterestMultiplier0() : _views().getInterestMultiplier1();
        tick_ = _views().calcTickAtPrice(price, multiplier, _views().previewYieldAccumulator(debtIsToken0), true)
            + _views().getTickBuffer();
    }

    function _repayParams(LoanId loanId, uint128 amount, uint256 deadline)
        internal
        pure
        returns (RepayParams memory params_)
    {
        params_ = RepayParams({
            loanId: loanId,
            amount: amount,
            to: address(0),
            deadline: uint40(deadline),
            requireCash: false,
            callbackData: ""
        });
    }

    function _signedRepay(RepayParams memory params, uint256 nonce)
        internal
        view
        returns (Delegation memory delegation_, bytes memory signature_)
    {
        Action[] memory actions = new Action[](1);
        actions[0] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.REPAY), data: abi.encode(params) });
        delegation_ = Delegation({
            actions: actions,
            executor: keeper,
            nonce: nonce,
            deadline: uint40(vm.getBlockTimestamp() + 1 days),
            reusable: false
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(SIGNER_PK, _views().hashDelegation(signer, delegation_));
        signature_ = abi.encodePacked(r, s, v);
    }
}
