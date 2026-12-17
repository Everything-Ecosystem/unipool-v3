// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, LoanId, LoanParams, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairRepayCallback } from "../../src/interfaces/IUniPoolPairRepayCallback.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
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
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

/// @notice Repays its loan while a flash loan of the COLLATERAL token is outstanding.
contract RepayerDuringCollateralFlash is IUniPoolFlashBorrower, IUniPoolPairRepayCallback {
    IUniPoolPair immutable PAIR;
    LoanId public loanId;
    uint128 public repayAmount;
    bool public repaySucceeded;

    constructor(IUniPoolPair pair) {
        PAIR = pair;
    }

    function setRepayParams(LoanId id, uint128 amount) external {
        loanId = id;
        repayAmount = amount;
    }

    function executeFlash(IUniPoolPair pair, address token, uint256 amount) external {
        pair.flashLoan(token, amount, "");
    }

    function repayDirect() external {
        (repaySucceeded,) = PAIR.repay(
            RepayParams({
                loanId: loanId,
                amount: repayAmount,
                to: address(0),
                deadline: type(uint40).max,
                requireCash: false,
                callbackData: ""
            })
        );
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        (repaySucceeded,) = PAIR.repay(
            RepayParams({
                loanId: loanId,
                amount: repayAmount,
                to: address(0),
                deadline: type(uint40).max,
                requireCash: false,
                callbackData: ""
            })
        );
        IERC20(token).approve(msg.sender, amount + fee);
    }

    function uniPoolPairRepayCallback(IERC20 token, uint256 owed, address, bytes calldata) external {
        token.transfer(msg.sender, owed);
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IUniPoolPairRepayCallback).interfaceId || id == type(IERC165).interfaceId;
    }
}

/// @title A flash loan must not block a concurrent grown-value escrow exit.
/// @notice Every grown-value exit reads {UniPoolPairClaim._escrowExitPayoutBase}, which reads `balanceOf` AFTER the
/// caller debits the exiting principal. A flash of the collateral token lowers that balance, and before the
/// flash-outstanding backing was added the base collapsed to zero, the whole collateral had to be fronted, and the
/// repay reverted {UniPoolPairInsufficientLiquidity} — with the tokens still physically in the pair.
contract UniPoolPairFlashExitBackingParityTest is Test {
    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolPairFillHarness internal pair;
    RepayerDuringCollateralFlash internal borrower;

    function setUp() public {
        address owner = address(this);
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairFillHarness impl = deployUniPoolPairFillHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(impl), owner);
        UniPoolFactory fi = deployUniPoolFactory();
        UniPoolFactory factory = UniPoolFactory(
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
        pairs[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
        _zeroFees(address(factory), pairs);
        borrower = new RepayerDuringCollateralFlash(IUniPoolPair(address(pair)));
    }

    function _openToken0Loan(uint128 amountOut) internal returns (LoanId loanId) {
        int24 liqTick = TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID) + 1;
        token1.mint(address(borrower), 1_000_000e18);
        vm.startPrank(address(borrower));
        token1.approve(address(pair), type(uint256).max);
        (loanId,) = pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                owner: address(borrower),
                to: address(borrower),
                callbackData: "",
                loanParams: LoanParams({
                    amountOut: amountOut, liquidationTick: liqTick, maxCollateralIn: 1_000_000e18
                })
            })
        );
        vm.stopPrank();
    }

    function test_repayDuringCollateralFlash_succeeds() public {
        uint128 borrowAmount = 5000e18;
        LoanId loanId = _openToken0Loan(borrowAmount);
        borrower.setRepayParams(loanId, borrowAmount);
        token0.mint(address(borrower), borrowAmount);

        uint256 collateralBefore = token1.balanceOf(address(borrower));
        borrower.executeFlash(IUniPoolPair(address(pair)), address(token1), 500_000e18);

        assertTrue(borrower.repaySucceeded(), "the repay must succeed during a flash of the collateral token");
        assertGt(
            token1.balanceOf(address(borrower)), collateralBefore, "the collateral must be returned to the borrower"
        );
    }

    function test_repayWithoutFlash_succeeds() public {
        uint128 borrowAmount = 5000e18;
        LoanId loanId = _openToken0Loan(borrowAmount);
        borrower.setRepayParams(loanId, borrowAmount);
        token0.mint(address(borrower), borrowAmount);

        uint256 collateralBefore = token1.balanceOf(address(borrower));
        borrower.repayDirect();

        assertTrue(borrower.repaySucceeded(), "control: the same repay succeeds outside a flash");
        assertGt(
            token1.balanceOf(address(borrower)), collateralBefore, "the collateral must be returned to the borrower"
        );
    }

    /// @dev Lab-only zero swap fee. Production floors the static LP fee at `MIN_LP_SWAP_FEE_PIPS` (factory-side), so
    /// write the zero through the pair-side setter exactly as the factory would: this fixture isolates accounting
    /// from fee income.
    function _zeroFees(address factory_, IUniPoolPair[] memory ps) internal {
        for (uint256 i = 0; i < ps.length; i++) {
            vm.prank(factory_);
            ps[i].setFees(0, 0, 0, 0);
        }
    }
}
