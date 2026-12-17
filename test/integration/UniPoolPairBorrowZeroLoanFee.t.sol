// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { BorrowMultipleParams, BorrowParams, LoanParams, PairToken } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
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
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;

contract ZeroTransferRevertingERC20 is IERC20 {
    error ZeroAmount();

    string public name = "ZeroRevert";
    string public symbol = "ZRV";
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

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
        if (allowed != type(uint256).max) {
            allowance[from][msg.sender] = allowed - amount;
        }
        _transfer(from, to, amount);
        return true;
    }

    function _transfer(address from, address to, uint256 amount) internal {
        if (amount == 0) revert ZeroAmount();
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
    }
}

contract UniPoolPairBorrowZeroLoanFeeTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0B0);

    uint128 internal constant AMOUNT_OUT = 15_000e18;

    ZeroTransferRevertingERC20 internal token0;
    ZeroTransferRevertingERC20 internal token1;
    UniPoolFactory internal factory;
    IUniPoolPair internal pair;

    function setUp() public {
        ZeroTransferRevertingERC20 a = new ZeroTransferRevertingERC20();
        ZeroTransferRevertingERC20 b = new ZeroTransferRevertingERC20();
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        UniPoolPair impl = deployUniPoolPair(address(deployUniPoolPairViews()));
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
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (pair,) = createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);

        token1.mint(borrower, 1_000_000e18);
        vm.prank(borrower);
        token1.approve(address(pair), type(uint256).max);
    }

    function test_borrow_succeedsWithAZeroLoanFeeOnAZeroTransferRevertingCollateral() public {
        _setLoanFeePips(0);
        uint256 collateralBefore = token1.balanceOf(borrower);

        BorrowParams memory params = _borrowParams();
        vm.prank(borrower);
        pair.borrowTracked(params);

        assertEq(token0.balanceOf(borrower), AMOUNT_OUT, "borrowed amount delivered");
        assertLt(token1.balanceOf(borrower), collateralBefore, "collateral pulled");
    }

    function test_borrow_succeedsWithANonZeroLoanFeeOnAZeroTransferRevertingCollateral() public {
        _setLoanFeePips(1000);

        BorrowParams memory params = _borrowParams();
        vm.prank(borrower);
        pair.borrowTracked(params);

        assertEq(token0.balanceOf(borrower), AMOUNT_OUT, "borrowed amount delivered");
    }

    function test_borrowMultiple_succeedsWithAZeroLoanFeeOnAZeroTransferRevertingCollateral() public {
        _setLoanFeePips(0);
        BorrowParams memory single = _borrowParams();
        LoanParams[] memory loans = new LoanParams[](2);
        loans[0] = LoanParams({
            amountOut: AMOUNT_OUT / 2,
            liquidationTick: single.loanParams.liquidationTick,
            maxCollateralIn: type(uint128).max
        });
        loans[1] = LoanParams({
            amountOut: AMOUNT_OUT / 2,
            liquidationTick: single.loanParams.liquidationTick + 1,
            maxCollateralIn: type(uint128).max
        });
        BorrowMultipleParams memory params = BorrowMultipleParams({
            isToken0: true, loanParams: loans, owner: borrower, to: borrower, callbackData: ""
        });

        vm.prank(borrower);
        pair.borrowTracked(params);

        assertEq(token0.balanceOf(borrower), AMOUNT_OUT, "borrowed amount delivered across both loans");
    }

    function _setLoanFeePips(uint24 pips) internal {
        PairToken[] memory tokens = new PairToken[](2);
        tokens[0] = PairToken({ pair: pair, isToken0: true });
        tokens[1] = PairToken({ pair: pair, isToken0: false });
        factory.setProtocolLoanFeePips(pips, tokens);
    }

    function _borrowParams() internal returns (BorrowParams memory) {
        pair.updateState();
        (uint256 r0, uint256 r1) = pair.getReserves();
        int24 liquidationTick = pair.calcTickAtPrice(
            (r1 * 1e18) / r0, pair.getInterestMultiplier0(), pair.previewYieldAccumulator(true), true
        ) + pair.getTickBuffer() + 6;
        return BorrowParams({
            isToken0: true,
            loanParams: LoanParams({
                amountOut: AMOUNT_OUT, liquidationTick: liquidationTick, maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
    }
}
