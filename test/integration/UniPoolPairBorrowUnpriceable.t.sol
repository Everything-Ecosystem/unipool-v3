// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { BorrowMultipleParams, BorrowParams, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { MIN_X } from "../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

contract BorrowViewGenesisProbeToken is IERC20 {
    string public constant name = "Mock Borrow Probe";
    string public constant symbol = "MCKBP";
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    address public payer;
    bytes public reserves;
    bool public token0Answered;
    bytes public token0Answer;
    bool public token1Answered;
    bytes public token1Answer;

    function arm(address newPayer) external {
        payer = newPayer;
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
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        emit Transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        if (allowance[from][msg.sender] != type(uint256).max) allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
        if (from == payer) {
            (, reserves) = to.staticcall(abi.encodeCall(IUniPoolPairViews.getReserves, ()));
            (token0Answered, token0Answer) =
                to.staticcall(abi.encodeCall(IUniPoolPairViews.getAvailableBorrow, (int24(0), true)));
            (token1Answered, token1Answer) =
                to.staticcall(abi.encodeCall(IUniPoolPairViews.getAvailableBorrow, (int24(0), false)));
        }
        return true;
    }
}

contract UniPoolPairBorrowUnpriceableTest is Test {
    address internal owner = address(this);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPair internal pair;
    IUniPoolPair internal views;

    function setUp() public {
        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");
        UniPoolPair pairImpl = deployUniPoolPair(address(deployUniPoolPairViews()));
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(pairImpl), owner);
        UniPoolFactory factoryImpl = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(factoryImpl),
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
        (token0, token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (views,) = createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        pair = UniPoolPair(address(views));

        token0.mint(borrower, 5_000_000e18);
        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function test_borrow_token0LoanOnADustedPairRevertsTheSpotSolvesInputError() public {
        _assertSingleLoanRefusedOnTheDust(true);
    }

    function test_borrow_token1LoanOnADustedPairRevertsTheSpotSolvesInputError() public {
        _assertSingleLoanRefusedOnTheDust(false);
    }

    function test_borrowMultiple_token0LoansOnADustedPairRevertTheSpotSolvesInputError() public {
        _assertBatchRefusedOnTheDust(true);
    }

    function test_borrowMultiple_token1LoansOnADustedPairRevertTheSpotSolvesInputError() public {
        _assertBatchRefusedOnTheDust(false);
    }

    function test_getAvailableBorrow_onADustedPairRevertsTheSpotSolvesInputErrorOnBothSides() public {
        int24 tick0 = _admittedTick(true);
        int24 tick1 = _admittedTick(false);
        (uint256 onTick0,) = views.getAvailableBorrow(tick0, true);
        (uint256 onTick1,) = views.getAvailableBorrow(tick1, false);
        assertGt(onTick0, 0, "arrangement: the token0 tick quotes nothing before the exit");
        assertGt(onTick1, 0, "arrangement: the token1 tick quotes nothing before the exit");
        _exitToDust();

        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        views.getAvailableBorrow(tick0, true);
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        views.getAvailableBorrow(tick1, false);
    }

    function test_getAvailableBorrow_beforeTheFirstMintRevertsTheSpotSolvesInputErrorOnBothSides() public {
        BorrowViewGenesisProbeToken probe = new BorrowViewGenesisProbeToken();
        MockERC20 other = new MockERC20("Mock C", "MCKC");
        probe.mint(owner, 1_000_000e18);
        other.mint(owner, 1_000_000e18);
        probe.approve(address(factory), type(uint256).max);
        other.approve(address(factory), type(uint256).max);
        probe.arm(address(factory));

        createOpenPair(factory, address(probe), address(other), 10_000, 1_000_000e18, 1_000_000e18, lp);

        bytes memory refusal = abi.encodeWithSelector(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        assertEq(probe.reserves(), abi.encode(uint256(0), uint256(0)), "arrangement: the pair was already seeded");
        assertFalse(probe.token0Answered(), "the unseeded pair quoted a token0 borrow");
        assertEq(probe.token0Answer(), refusal, "the unseeded token0 quote reverts another error");
        assertFalse(probe.token1Answered(), "the unseeded pair quoted a token1 borrow");
        assertEq(probe.token1Answer(), refusal, "the unseeded token1 quote reverts another error");
    }

    function _assertSingleLoanRefusedOnTheDust(bool isToken0) internal {
        int24 tick = _admittedTick(isToken0);
        BorrowParams memory params = _params(isToken0, tick);
        uint256 snap = vm.snapshotState();
        vm.prank(borrower);
        pair.borrow(params);
        vm.revertToState(snap);
        _exitToDust();

        vm.prank(borrower);
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        pair.borrow(params);
    }

    function _assertBatchRefusedOnTheDust(bool isToken0) internal {
        int24 tick = _admittedTick(isToken0);
        LoanParams[] memory lps = new LoanParams[](2);
        lps[0] = _params(isToken0, tick).loanParams;
        lps[1] = _params(isToken0, tick + 1).loanParams;
        BorrowMultipleParams memory params = BorrowMultipleParams({
            isToken0: isToken0, loanParams: lps, owner: borrower, to: borrower, callbackData: ""
        });
        uint256 snap = vm.snapshotState();
        vm.prank(borrower);
        pair.borrow(params);
        vm.revertToState(snap);
        _exitToDust();

        vm.prank(borrower);
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        pair.borrow(params);
    }

    function _params(bool isToken0, int24 tick) internal view returns (BorrowParams memory params_) {
        (uint128 min0, uint128 min1) = views.getMinTokenAmounts();
        params_ = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({
                amountOut: isToken0 ? min0 : min1, liquidationTick: tick, maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
    }

    function _admittedTick(bool isToken0) internal returns (int24 tick_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = views.getReserves();
        tick_ = views.calcTickAtPrice(
            isToken0 ? (r1 * 1e18) / r0 : (r0 * 1e18) / r1,
            isToken0 ? views.getInterestMultiplier0() : views.getInterestMultiplier1(),
            views.previewYieldAccumulator(isToken0),
            true
        ) + views.getTickBuffer() + 2;
    }

    function _exitToDust() internal {
        uint256 lpAmount = lpOf(address(pair)).totalSupply() - views.getLockedLiquidity();
        vm.prank(lp);
        pair.burn(lpAmount, lp);
        (,, uint256 priceScale,, uint256 prec0, uint256 prec1) = views.getCurveParams();
        (uint256 r0, uint256 r1) = views.getReserves();
        assertLt(r0 * prec0, MIN_X, "arrangement: the token0 value is above the absolute scale");
        assertLt(r1 * prec1 * priceScale / 1e18, MIN_X, "arrangement: the token1 value is above the absolute scale");
    }
}
