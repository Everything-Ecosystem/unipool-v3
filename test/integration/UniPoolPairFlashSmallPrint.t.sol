// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20Errors } from "@openzeppelin-contracts-5/interfaces/draft-IERC6093.sol";
import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { ERC20 } from "@openzeppelin-contracts-5/token/ERC20/ERC20.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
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
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { ZeroTransferRevertingERC20 } from "./UniPoolPairBorrowZeroLoanFee.t.sol";

contract FlashSmallPrintToken is ERC20 {
    constructor(string memory name) ERC20(name, name) { }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract FlashSmallPrintBorrower is IUniPoolFlashBorrower {
    enum Mode {
        RepayFull,
        NoRepay,
        RepayShort,
        AmbientInflowNoApprove
    }

    Mode internal mode;
    address internal other;
    uint256 public callbacks;
    address public seenToken;
    uint256 public seenAmount;
    uint256 public seenFee;
    uint256 public maxDuring;
    uint256 public otherMaxDuring;

    function setMode(Mode m) external {
        mode = m;
    }

    function flash(IUniPoolPair pair, address token, address otherToken, uint256 amount) external {
        other = otherToken;
        pair.flashLoan(token, amount, "");
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        ++callbacks;
        (seenToken, seenAmount, seenFee) = (token, amount, fee);
        maxDuring = IUniPoolPair(msg.sender).maxFlashLoan(token);
        otherMaxDuring = IUniPoolPair(msg.sender).maxFlashLoan(other);
        if (mode == Mode.RepayFull) {
            IERC20(token).approve(msg.sender, amount + fee);
        } else if (mode == Mode.RepayShort) {
            IERC20(token).approve(msg.sender, amount + fee - 1);
        } else if (mode == Mode.AmbientInflowNoApprove) {
            IERC20(token).transfer(msg.sender, amount + fee);
        }
    }
}

contract FlashWithoutCallback {
    function flash(IUniPoolPair pair, address token, uint256 amount) external {
        pair.flashLoan(token, amount, "");
    }
}

contract UniPoolPairFlashSmallPrintTest is Test {
    uint256 internal constant AMOUNT = 300_000e18;

    address internal owner = address(this);
    address internal lp = address(0xA11CE);

    UniPoolFactory internal factory;
    FlashSmallPrintToken internal token0;
    FlashSmallPrintToken internal token1;
    IUniPoolPair internal pair;
    FlashSmallPrintBorrower internal borrower;

    function setUp() public {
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
        FlashSmallPrintToken a = new FlashSmallPrintToken("A");
        FlashSmallPrintToken b = new FlashSmallPrintToken("B");
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (pair,) = createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        borrower = new FlashSmallPrintBorrower();
    }

    function test_flashLoan_zeroAmount_emitsFlashLoanAndCallsBackOnce() public {
        uint256 pair0 = token0.balanceOf(address(pair));
        uint256 pair1 = token1.balanceOf(address(pair));

        vm.expectEmit(true, true, false, true, address(pair));
        emit IUniPoolPairCore.FlashLoan(address(borrower), address(token0), 0, 0);
        borrower.flash(pair, address(token0), address(token1), 0);
        assertEq(borrower.callbacks(), 1, "the token0 callback fired");
        assertEq(borrower.seenToken(), address(token0), "with the flashed token");
        assertEq(borrower.seenAmount(), 0, "a zero amount");
        assertEq(borrower.seenFee(), 0, "and a zero fee");

        vm.expectEmit(true, true, false, true, address(pair));
        emit IUniPoolPairCore.FlashLoan(address(borrower), address(token1), 0, 0);
        borrower.flash(pair, address(token1), address(token0), 0);
        assertEq(borrower.callbacks(), 2, "the token1 callback fired");
        assertEq(borrower.seenToken(), address(token1), "with the flashed token");

        assertEq(token0.balanceOf(address(pair)), pair0, "token0 custody untouched");
        assertEq(token1.balanceOf(address(pair)), pair1, "token1 custody untouched");
    }

    function test_flashLoan_zeroAmountOnATokenRejectingZeroTransfers_revertsWithTheTokensError() public {
        ZeroTransferRevertingERC20 a = new ZeroTransferRevertingERC20();
        ZeroTransferRevertingERC20 b = new ZeroTransferRevertingERC20();
        (ZeroTransferRevertingERC20 z0, ZeroTransferRevertingERC20 z1) = address(a) < address(b) ? (a, b) : (b, a);
        z0.mint(owner, 2_000_000e18);
        z1.mint(owner, 1_000_000e18);
        z0.approve(address(factory), type(uint256).max);
        z1.approve(address(factory), type(uint256).max);
        (IUniPoolPair zPair,) =
            createOpenPair(factory, address(z0), address(z1), 10_000, 2_000_000e18, 1_000_000e18, lp);

        vm.expectRevert(ZeroTransferRevertingERC20.ZeroAmount.selector);
        borrower.flash(zPair, address(z0), address(z1), 0);
        vm.expectRevert(ZeroTransferRevertingERC20.ZeroAmount.selector);
        borrower.flash(zPair, address(z1), address(z0), 0);

        borrower.flash(zPair, address(z0), address(z1), 1);
        assertEq(borrower.callbacks(), 1, "a one-wei flash on the same token runs");
        assertEq(z0.balanceOf(address(zPair)), 2_000_000e18, "and is repaid");
    }

    function test_maxFlashLoan_duringTheCallback_readsTheBalanceLessTheAmountAndLeavesTheOtherToken() public {
        uint256 max0 = pair.maxFlashLoan(address(token0));
        uint256 max1 = pair.maxFlashLoan(address(token1));

        borrower.flash(pair, address(token0), address(token1), AMOUNT);
        assertEq(borrower.maxDuring(), max0 - AMOUNT, "token0 quotes its reduced live balance");
        assertEq(borrower.otherMaxDuring(), max1, "token1 quotes unchanged");

        borrower.flash(pair, address(token1), address(token0), AMOUNT);
        assertEq(borrower.maxDuring(), max1 - AMOUNT, "token1 quotes its reduced live balance");
        assertEq(borrower.otherMaxDuring(), max0, "token0 quotes unchanged");
        assertEq(pair.maxFlashLoan(address(token0)), max0, "both quotes restored after the flashes");
        assertEq(pair.maxFlashLoan(address(token1)), max1, "both quotes restored after the flashes");
    }

    function test_flashLoan_fromACallerWithoutCode_revertsWithEmptyData() public {
        address eoa = address(0xE0A);
        uint256 pair0 = token0.balanceOf(address(pair));
        vm.expectRevert(bytes(""));
        vm.prank(eoa);
        pair.flashLoan(address(token0), AMOUNT, "");
        assertEq(token0.balanceOf(eoa), 0, "nothing left the pair");
        assertEq(token0.balanceOf(address(pair)), pair0, "custody untouched");
    }

    function test_flashLoan_fromAContractWithoutTheCallback_revertsWithEmptyData() public {
        FlashWithoutCallback caller = new FlashWithoutCallback();
        uint256 pair0 = token0.balanceOf(address(pair));
        vm.expectRevert(bytes(""));
        caller.flash(pair, address(token0), AMOUNT);
        assertEq(token0.balanceOf(address(caller)), 0, "nothing left the pair");
        assertEq(token0.balanceOf(address(pair)), pair0, "custody untouched");
    }

    function test_flashLoan_withoutARepaymentAllowance_revertsOnThePullsAllowance() public {
        borrower.setMode(FlashSmallPrintBorrower.Mode.NoRepay);
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, address(pair), 0, AMOUNT)
        );
        borrower.flash(pair, address(token0), address(token1), AMOUNT);
    }

    function test_flashLoan_withAnAllowanceOneWeiShort_revertsOnThePullsAllowance() public {
        borrower.setMode(FlashSmallPrintBorrower.Mode.RepayShort);
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, address(pair), AMOUNT - 1, AMOUNT)
        );
        borrower.flash(pair, address(token0), address(token1), AMOUNT);
    }

    function test_flashLoan_repaidByAmbientInflowWithoutAllowance_revertsOnThePullsAllowance() public {
        borrower.setMode(FlashSmallPrintBorrower.Mode.AmbientInflowNoApprove);
        uint256 pair0 = token0.balanceOf(address(pair));
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, address(pair), 0, AMOUNT)
        );
        borrower.flash(pair, address(token0), address(token1), AMOUNT);
        assertEq(token0.balanceOf(address(pair)), pair0, "the inflow rolled back with the flash");
    }

    function test_flashLoan_pastMaxFlashLoan_revertsOnTheOutboundBalance() public {
        uint256 max0 = pair.maxFlashLoan(address(token0));
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, address(pair), max0, max0 + 1)
        );
        borrower.flash(pair, address(token0), address(token1), max0 + 1);

        borrower.flash(pair, address(token0), address(token1), max0);
        assertEq(borrower.maxDuring(), 0, "the whole balance was out");
        assertEq(token0.balanceOf(address(pair)), max0, "and came back");
    }
}
