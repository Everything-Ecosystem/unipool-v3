// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolSupplyToken } from "../../src/UniPoolSupplyToken.sol";
import { BorrowParams, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

abstract contract UniPoolSupplyTokenDecimalParityFixture is Test {
    using FixedPointMathLib for uint256;

    struct Outcome {
        uint256 shares;
        uint128 positionRaw;
        uint128 positionShares;
        uint256 payerDebit;
        uint256 pairCredit;
        bytes32 pairLogs;
        bytes32 satelliteLogs;
        uint256 underlyingTransfers;
        address transferFrom;
        address transferTo;
        uint256 transferValue;
    }

    uint256 internal constant RAY = 1e27;
    uint256 internal constant WAD = 1e18;

    address internal lp = address(0xA11CE);
    address internal alice = address(0xA71CE);
    address internal bob = address(0xB0BB);
    address internal carol = address(0xCA201);
    address internal borrower = address(0xB0B0);

    MockERC20Flex internal token0;
    MockERC20Flex internal token1;
    UniPoolFactory internal factory;
    IUniPoolPair internal pair;
    UniPoolSupplyToken internal supply0;
    UniPoolSupplyToken internal supply1;

    function setUp() public {
        (uint8 decimals0, uint8 decimals1) = _decimals();
        token0 = new MockERC20Flex("Mock A", "MCKA", decimals0);
        token1 = new MockERC20Flex("Mock B", "MCKB", decimals1);
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deployUniPoolPairFillHarness()), address(this));
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            address(this),
                            address(beacon),
                            address(0xFEE),
                            deploySupplyTokenBeacon(address(this)),
                            deployLPTokenBeacon(address(this)),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        uint128 genesis0 = uint128(_whole(true, 2_000_000));
        uint128 genesis1 = uint128(_whole(false, 1_000_000));
        token0.mint(address(this), genesis0);
        token1.mint(address(this), genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (pair,) = createOpenPair(factory, address(token0), address(token1), OnePercentGrid.TIER, genesis0, genesis1, lp);
        (IERC20 pairToken0, IERC20 pairToken1) = pair.getTokens();
        assertEq(address(pairToken0), address(token0), "token0 kept its place");
        assertEq(address(pairToken1), address(token1), "token1 kept its place");
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = pair;
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        (address s0, address s1) = pair.getSupplyTokens();
        (supply0, supply1) = (UniPoolSupplyToken(s0), UniPoolSupplyToken(s1));

        _fundAndApprove(alice);
        _borrow(true, uint128(_whole(true, 100_000)));
        _borrow(false, uint128(_whole(false, 50_000)));
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        vm.warp(vm.getBlockTimestamp() + 7 days);
    }

    function test_deposit_mintsThePreviewAndMatchesLendAssetsOnEitherSatellite() public {
        _assertDepositParity(true);
        _assertDepositParity(false);
    }

    function test_mint_chargesThePreviewAndMatchesLendSharesOnEitherSatellite() public {
        _assertMintParity(true);
        _assertMintParity(false);
    }

    function test_pricePerShare_isTheValueOfAOneTokenPositionOnEitherSatellite() public {
        _assertPricePerShare(true);
        _assertPricePerShare(false);
    }

    function test_previews_matchTheDoorsAtOneRawUnitOnEitherSatellite() public {
        _assertOneRawUnit(true);
        _assertOneRawUnit(false);
    }

    function _decimals() internal pure virtual returns (uint8 decimals0_, uint8 decimals1_);

    function _assertDepositParity(bool isToken0) internal {
        UniPoolSupplyToken supply = _supply(isToken0);
        uint256 assets = _whole(isToken0, 12_345) + 7;
        uint256 preview = supply.previewDeposit(assets);
        assertGt(supply.convertToAssets(preview), 0, "the deposit is worth shares");
        assertLt(preview, assets, "the side's index grew");
        uint256 snap = vm.snapshotState();

        vm.recordLogs();
        vm.prank(alice);
        (uint128 viaPair,) = pair.lendAssets(isToken0, uint128(assets), bob);
        Outcome memory direct = _outcome(isToken0, viaPair);
        vm.revertToState(snap);

        vm.recordLogs();
        vm.prank(alice);
        uint256 viaToken = supply.deposit(assets, bob);
        Outcome memory face = _outcome(isToken0, viaToken);

        assertEq(viaToken, preview, "the satellite minted its preview");
        _assertSameOutcome(direct, face);
        _assertExactPull(face, assets);
        _assertSatelliteHoldsNothing(isToken0);
        vm.revertToState(snap);
    }

    function _assertMintParity(bool isToken0) internal {
        UniPoolSupplyToken supply = _supply(isToken0);
        uint256 shares = _whole(isToken0, 3333) + 7;
        uint256 preview = supply.previewMint(shares);
        assertGt(preview, shares, "the side's index grew");
        uint256 snap = vm.snapshotState();

        vm.recordLogs();
        vm.prank(alice);
        (uint128 viaPair,) = pair.lendShares(isToken0, uint128(shares), bob);
        Outcome memory direct = _outcome(isToken0, viaPair);
        vm.revertToState(snap);

        vm.recordLogs();
        vm.prank(alice);
        uint256 viaToken = supply.mint(shares, bob);
        Outcome memory face = _outcome(isToken0, viaToken);

        assertEq(viaToken, preview, "the satellite charged its preview");
        assertEq(face.positionShares, shares, "exactly the shares");
        _assertSameOutcome(direct, face);
        _assertExactPull(face, preview);
        _assertSatelliteHoldsNothing(isToken0);
        vm.revertToState(snap);
    }

    function _assertPricePerShare(bool isToken0) internal {
        UniPoolSupplyToken supply = _supply(isToken0);
        (uint8 decimals0, uint8 decimals1) = _decimals();
        uint256 unit = 10 ** (isToken0 ? decimals0 : decimals1);
        assertEq(supply.decimals(), isToken0 ? decimals0 : decimals1, "the underlying's decimals");
        uint256 price = supply.pricePerShare();
        uint256 index = pair.previewYieldAccumulator(!isToken0);
        assertGt(price, unit, "the index grew");
        assertEq(price, unit.fullMulDiv(index, RAY), "one whole token's shares at the index, floored");
        assertEq(price, supply.convertToAssets(unit), "the converted whole token");
        assertEq(price, supply.previewRedeem(unit), "the redeem preview of a whole token");
        uint256 snap = vm.snapshotState();

        vm.prank(alice);
        supply.mint(unit, carol);
        (, uint128 positionShares, uint256 value) = pair.getSupplyPosition(carol, isToken0);
        assertEq(positionShares, unit, "a one-token position");
        assertEq(value, price, "the position's value is the price per share");
        uint256 before = _token(isToken0).balanceOf(carol);
        vm.prank(carol);
        uint256 paid = supply.redeem(unit, carol, carol);
        assertEq(paid, price, "redeeming it pays the price per share");
        assertEq(_token(isToken0).balanceOf(carol) - before, price, "to the wei");
        vm.revertToState(snap);
    }

    function _assertOneRawUnit(bool isToken0) internal {
        UniPoolSupplyToken supply = _supply(isToken0);
        MockERC20Flex token = _token(isToken0);
        uint256 index = pair.previewYieldAccumulator(!isToken0);
        assertGt(index, RAY, "the index grew");
        assertLt(index, 2 * RAY, "by less than double");
        assertEq(supply.previewDeposit(1), 0, "one raw unit is worth no share");
        assertEq(supply.previewMint(1), 2, "one share costs two raw units, ceiled");
        assertEq(supply.previewRedeem(1), 1, "one share redeems for one raw unit, floored");
        assertEq(supply.previewWithdraw(1), 1, "one raw unit burns one share, ceiled");
        uint256 snap = vm.snapshotState();

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        vm.prank(alice);
        supply.deposit(1, alice);

        uint256 before = token.balanceOf(alice);
        vm.prank(alice);
        assertEq(supply.mint(1, alice), 2, "the mint charged its preview");
        assertEq(before - token.balanceOf(alice), 2, "and pulled exactly that");
        vm.prank(alice);
        assertEq(supply.deposit(2, alice), 1, "two raw units mint one share");
        assertEq(supply.balanceOf(alice), 2, "two shares held");

        before = token.balanceOf(alice);
        vm.prank(alice);
        assertEq(supply.redeem(1, alice, alice), 1, "the redeem paid its preview");
        vm.prank(alice);
        assertEq(supply.withdraw(1, alice, alice), 1, "the withdraw burned its preview");
        assertEq(token.balanceOf(alice) - before, 2, "two raw units back for four in");
        assertEq(supply.balanceOf(alice), 0, "the position is spent");
        vm.revertToState(snap);
    }

    function _outcome(bool isToken0, uint256 shares) internal returns (Outcome memory o_) {
        MockERC20Flex token = _token(isToken0);
        address satellite = address(_supply(isToken0));
        o_.shares = shares;
        (o_.positionRaw, o_.positionShares,) = pair.getSupplyPosition(bob, isToken0);
        o_.payerDebit = _whole(isToken0, 10_000_000) - token.balanceOf(alice);
        o_.pairCredit = token.balanceOf(address(pair));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            bytes32 entry = keccak256(abi.encode(logs[i].topics, logs[i].data));
            if (logs[i].emitter == address(pair)) {
                o_.pairLogs = keccak256(abi.encode(o_.pairLogs, entry));
            } else if (logs[i].emitter == satellite) {
                o_.satelliteLogs = keccak256(abi.encode(o_.satelliteLogs, entry));
            } else if (logs[i].emitter == address(token) && logs[i].topics[0] == IERC20.Transfer.selector) {
                ++o_.underlyingTransfers;
                o_.transferFrom = address(uint160(uint256(logs[i].topics[1])));
                o_.transferTo = address(uint160(uint256(logs[i].topics[2])));
                o_.transferValue = abi.decode(logs[i].data, (uint256));
            }
        }
    }

    function _assertSameOutcome(Outcome memory direct, Outcome memory face) internal pure {
        assertEq(face.shares, direct.shares, "the shares");
        assertEq(face.positionRaw, direct.positionRaw, "the position's principal");
        assertEq(face.positionShares, direct.positionShares, "the position's shares");
        assertEq(face.payerDebit, direct.payerDebit, "the payer's debit");
        assertEq(face.pairCredit, direct.pairCredit, "the pair's credit");
        assertEq(face.pairLogs, direct.pairLogs, "the pair's events");
        assertEq(face.satelliteLogs, direct.satelliteLogs, "the satellite's Transfer and Deposit");
        assertEq(face.underlyingTransfers, direct.underlyingTransfers, "the underlying's transfers");
        assertEq(face.transferValue, direct.transferValue, "the underlying moved");
        assertTrue(direct.pairLogs != bytes32(0) && direct.satelliteLogs != bytes32(0), "something was recorded");
    }

    function _assertExactPull(Outcome memory face, uint256 amount) internal view {
        assertEq(face.underlyingTransfers, 1, "one pull of the underlying");
        assertEq(face.transferFrom, alice, "from the satellite's caller");
        assertEq(face.transferTo, address(pair), "straight to the pair");
        assertEq(face.transferValue, amount, "of exactly the charged amount");
        assertEq(face.payerDebit, amount, "the payer paid exactly that");
    }

    function _assertSatelliteHoldsNothing(bool isToken0) internal view {
        address satellite = address(_supply(isToken0));
        assertEq(_token(isToken0).balanceOf(satellite), 0, "the satellite keeps no underlying");
        assertEq(_token(isToken0).allowance(satellite, address(pair)), 0, "and grants the pair no allowance");
    }

    function _fundAndApprove(address who) internal {
        token0.mint(who, _whole(true, 10_000_000));
        token1.mint(who, _whole(false, 10_000_000));
        vm.startPrank(who);
        token0.approve(address(supply0), type(uint256).max);
        token1.approve(address(supply1), type(uint256).max);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _borrow(bool isToken0, uint128 amount) internal {
        pair.updateState();
        (uint256 priceBuy, uint256 priceSell) = pair.getPriceBand();
        uint256 price = isToken0 ? (WAD * WAD) / priceSell : priceBuy;
        uint256 multiplier = isToken0 ? pair.getInterestMultiplier0() : pair.getInterestMultiplier1();
        int24 tick = pair.calcTickAtPrice(price, multiplier, pair.previewYieldAccumulator(isToken0), true);
        MockERC20Flex collateral = _token(!isToken0);
        collateral.mint(borrower, _whole(!isToken0, 5_000_000));
        vm.startPrank(borrower);
        collateral.approve(address(pair), type(uint256).max);
        pair.borrow(
            BorrowParams({
                isToken0: isToken0,
                loanParams: LoanParams({
                    amountOut: amount,
                    liquidationTick: tick + pair.getTickBuffer() + 4,
                    maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _whole(bool isToken0, uint256 tokens) internal view returns (uint256 raw_) {
        raw_ = tokens * 10 ** (isToken0 ? token0.decimals() : token1.decimals());
    }

    function _supply(bool isToken0) internal view returns (UniPoolSupplyToken supply_) {
        supply_ = isToken0 ? supply0 : supply1;
    }

    function _token(bool isToken0) internal view returns (MockERC20Flex token_) {
        token_ = isToken0 ? token0 : token1;
    }
}

contract UniPoolSupplyTokenDecimalParity18x18Test is UniPoolSupplyTokenDecimalParityFixture {
    function _decimals() internal pure override returns (uint8 decimals0_, uint8 decimals1_) {
        (decimals0_, decimals1_) = (18, 18);
    }
}

contract UniPoolSupplyTokenDecimalParity6x18Test is UniPoolSupplyTokenDecimalParityFixture {
    function _decimals() internal pure override returns (uint8 decimals0_, uint8 decimals1_) {
        (decimals0_, decimals1_) = (6, 18);
    }
}

contract UniPoolSupplyTokenDecimalParity18x6Test is UniPoolSupplyTokenDecimalParityFixture {
    function _decimals() internal pure override returns (uint8 decimals0_, uint8 decimals1_) {
        (decimals0_, decimals1_) = (18, 6);
    }
}
