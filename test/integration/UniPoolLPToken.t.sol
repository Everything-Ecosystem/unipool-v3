// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20Errors } from "@openzeppelin-contracts-5/interfaces/draft-IERC6093.sol";
import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { MessageHashUtils } from "@openzeppelin-contracts-5/utils/cryptography/MessageHashUtils.sol";
import { Initializable } from "@openzeppelin-contracts-upgradeable-5/proxy/utils/Initializable.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolLPToken } from "../../src/UniPoolLPToken.sol";
import { IUniPoolLPToken } from "../../src/interfaces/IUniPoolLPToken.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { deployUniPoolLPToken } from "../utils/DeployArtifact.sol";
import { lpHeldBy } from "../utils/LPToken.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolLPTokenTest is UniPoolPairFillFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant HOLDER_PK = 0x1E4D;
    bytes32 internal constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    address internal holder;
    address internal other = address(0x07E4);

    UniPoolLPToken internal lpToken;

    function setUp() public override {
        super.setUp();
        holder = vm.addr(HOLDER_PK);
        lpToken = UniPoolLPToken(IUniPoolPair(address(pair)).getLPToken());
        uint256 half = lpToken.balanceOf(lp) / 2;
        vm.prank(lp);
        lpToken.transfer(holder, half);
    }

    function test_factory_wiresOneLPTokenPerPair() public view {
        assertTrue(address(lpToken) != address(0), "wired");
        assertEq(address(lpToken.getPair()), address(pair), "the token belongs to the pair");
        (address s0, address s1) = IUniPoolPair(address(pair)).getSupplyTokens();
        assertTrue(address(lpToken) != s0 && address(lpToken) != s1, "distinct from the supply satellites");
        address beacon = factory.getLPTokenBeacon();
        assertTrue(beacon != address(0), "the factory holds the LP-token beacon");
        assertTrue(UpgradeableBeacon(beacon).implementation().code.length > 0, "the beacon points at code");
    }

    function test_metadata_isTheLPTokensNotThePairs() public view {
        assertEq(
            lpToken.name(),
            string.concat("Everything LP (", token0.symbol(), "/", token1.symbol(), ")"),
            "the name carries the pair"
        );
        assertEq(lpToken.symbol(), "evLP", "the symbol is the same on every pair");
        assertEq(lpToken.decimals(), 18, "18 decimals");
        (bool ok,) = address(pair).staticcall(abi.encodeWithSelector(IERC20.balanceOf.selector, lp));
        assertFalse(ok, "the pair no longer serves the ERC-20 surface");
    }

    function test_pair_keepsItsEIP712DomainOnTheLPName() public view {
        (, string memory name, string memory version,, address verifyingContract,,) = pair.eip712Domain();
        assertEq(name, lpToken.name(), "the pair's domain name is the LP name");
        assertEq(version, "1", "version 1");
        assertEq(verifyingContract, address(pair), "the pair verifies its own intents");
        assertNotEq(pair.DOMAIN_SEPARATOR(), lpToken.DOMAIN_SEPARATOR(), "two domains, two separators");
    }

    function test_genesis_lockedLiquidityOnTheLPToken() public view {
        uint256 lock = IUniPoolPair(address(pair)).getLockedLiquidity();
        assertGt(lock, 0, "the genesis stored a lock");
        assertEq(lpToken.balanceOf(address(0xdead)), lock, "the lock");
        assertEq(
            lpToken.totalSupply(),
            lpToken.balanceOf(lp) + lpToken.balanceOf(holder) + lock,
            "the supply is the holders plus the lock"
        );
        assertEq(lpToken.totalSupply(), IUniPoolPair(address(pair)).getLPSupply(), "the token reads the pair's supply");
        _assertBalancesSumToTheSupply();
        _assertPoolNotShort();
    }

    function test_mint_mintsExactlyTheReturnedAmountToTheRecipient() public {
        (uint256 basis0, uint256 basis1) = IUniPoolPair(address(pair)).previewMintBasis();
        uint128 amount0 = 10_000e18;
        uint128 amount1 = uint128(uint256(amount0).fullMulDiv(basis1, basis0));
        uint256 supplyBefore = lpToken.totalSupply();
        uint256 balanceBefore = lpToken.balanceOf(other);

        token0.mint(address(this), amount0);
        token1.mint(address(this), amount1);
        token0.approve(address(pair), amount0);
        token1.approve(address(pair), amount1);
        uint256 minted = pair.mint(amount0, amount1, other, "");

        assertGt(minted, 0, "minted");
        assertEq(lpToken.totalSupply() - supplyBefore, minted, "the supply grew by the returned amount");
        assertEq(lpToken.balanceOf(other) - balanceBefore, minted, "credited to the recipient");
        _assertPoolNotShort();
    }

    function test_mint_emitsTheTransferOnTheLPToken() public {
        (uint256 basis0, uint256 basis1) = IUniPoolPair(address(pair)).previewMintBasis();
        uint128 amount0 = 10_000e18;
        uint128 amount1 = uint128(uint256(amount0).fullMulDiv(basis1, basis0));
        token0.mint(address(this), amount0);
        token1.mint(address(this), amount1);
        token0.approve(address(pair), amount0);
        token1.approve(address(pair), amount1);

        vm.expectEmit(true, true, false, false, address(lpToken));
        emit IERC20.Transfer(address(0), other, 0);
        pair.mint(amount0, amount1, other, "");
    }

    function test_burn_burnsTheCallersLpThroughThePairAndLeavesLpSentToThePairLocked() public {
        uint256 burned = lpToken.balanceOf(holder) / 10;
        vm.prank(holder);
        lpToken.transfer(address(pair), burned);
        uint256 supplyBefore = lpToken.totalSupply();
        uint256 token0Before = token0.balanceOf(holder);
        uint256 token1Before = token1.balanceOf(holder);

        vm.expectEmit(address(lpToken));
        emit IERC20.Transfer(holder, address(0), burned);
        vm.prank(holder);
        (uint128 out0, uint128 out1) = pair.burn(burned, holder);

        assertEq(supplyBefore - lpToken.totalSupply(), burned, "the supply shrank by the caller's burn");
        assertEq(lpToken.balanceOf(address(pair)), burned, "the LP sent to the pair is locked, not redeemed");
        assertEq(token0.balanceOf(holder) - token0Before, out0, "token0 paid out");
        assertEq(token1.balanceOf(holder) - token1Before, out1, "token1 paid out");
        _assertPoolNotShort();
    }

    function testFuzz_mint_movesTheSupplyAndTheRecipientByTheMintedLp(uint256 amountSeed) public {
        (uint256 basis0, uint256 basis1) = IUniPoolPair(address(pair)).previewMintBasis();
        uint128 amount0 = uint128(bound(amountSeed, 1e9, 50_000_000e18));
        uint128 amount1 = uint128(uint256(amount0).fullMulDiv(basis1, basis0));
        token0.mint(address(this), amount0);
        token1.mint(address(this), amount1);
        token0.approve(address(pair), amount0);
        token1.approve(address(pair), amount1);
        uint256 supplyBefore = lpToken.totalSupply();
        uint256 balanceBefore = lpToken.balanceOf(other);

        uint256 minted = pair.mint(amount0, amount1, other, "");

        assertEq(lpToken.totalSupply() - supplyBefore, minted, "the supply grew by the minted LP");
        assertEq(lpToken.balanceOf(other) - balanceBefore, minted, "the recipient got the minted LP");
        _assertBalancesSumToTheSupply();
        _assertPoolNotShort();
    }

    function testFuzz_burn_movesTheSupplyAndTheHolderByTheBurnedLp(uint256 lpSeed) public {
        uint256 burned = bound(lpSeed, 1e9, lpToken.balanceOf(holder));
        uint256 supplyBefore = lpToken.totalSupply();
        uint256 balanceBefore = lpToken.balanceOf(holder);

        vm.prank(holder);
        pair.burn(burned, holder);

        assertEq(supplyBefore - lpToken.totalSupply(), burned, "the supply shrank by the burned LP");
        assertEq(balanceBefore - lpToken.balanceOf(holder), burned, "the holder lost the burned LP");
        _assertBalancesSumToTheSupply();
        _assertPoolNotShort();
    }

    function test_burn_lastLpExit_leavesExactlyTheLock() public {
        uint256 held = lpToken.balanceOf(holder);
        vm.prank(holder);
        pair.burn(held, holder);
        uint256 rest = lpToken.balanceOf(lp);
        vm.prank(lp);
        pair.burn(rest, lp);

        uint256 lock = IUniPoolPair(address(pair)).getLockedLiquidity();
        assertEq(lpToken.totalSupply(), lock, "only the lock is left");
        assertEq(lpToken.balanceOf(address(0xdead)), lock, "the dead address holds it");
        _assertBalancesSumToTheSupply();
        _assertPoolNotShort();
    }

    function test_burn_aboveTheCallersBalance_revertsAndKeepsTheSupplyAndTheBalances() public {
        uint256 balance = lpToken.balanceOf(holder);
        uint256 supplyBefore = lpToken.totalSupply();

        vm.prank(holder);
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, holder, balance, balance + 1)
        );
        pair.burn(balance + 1, holder);

        assertEq(lpToken.totalSupply(), supplyBefore, "the supply is untouched");
        assertEq(lpToken.balanceOf(holder), balance, "the balance is untouched");
        _assertBalancesSumToTheSupply();
        _assertPoolNotShort();
    }

    function test_mint_byANonPair_reverts() public {
        vm.expectRevert(IUniPoolLPToken.UniPoolLPTokenUnauthorized.selector);
        lpToken.mint(other, 1);
        vm.prank(address(factory));
        vm.expectRevert(IUniPoolLPToken.UniPoolLPTokenUnauthorized.selector);
        lpToken.mint(other, 1);
    }

    function test_burn_byANonPair_reverts() public {
        vm.prank(holder);
        vm.expectRevert(IUniPoolLPToken.UniPoolLPTokenUnauthorized.selector);
        lpToken.burn(holder, 1);
    }

    function test_transfer_movesTheBalance() public {
        uint256 amount = lpToken.balanceOf(holder) / 3;
        uint256 supplyBefore = lpToken.totalSupply();

        vm.expectEmit(address(lpToken));
        emit IERC20.Transfer(holder, other, amount);
        vm.prank(holder);
        assertTrue(lpToken.transfer(other, amount), "transfer returns true");

        assertEq(lpToken.balanceOf(other), amount, "received");
        assertEq(lpToken.totalSupply(), supplyBefore, "a transfer mints nothing");
    }

    function testFuzz_transfer_movesExactlyTheValueAndKeepsTheSupply(uint256 valueSeed, bool toAHolder) public {
        address to = toAHolder ? lp : other;
        uint256 value = bound(valueSeed, 0, lpToken.balanceOf(holder));
        uint256 supplyBefore = lpToken.totalSupply();
        uint256 fromBefore = lpToken.balanceOf(holder);
        uint256 toBefore = lpToken.balanceOf(to);

        vm.prank(holder);
        lpToken.transfer(to, value);

        assertEq(fromBefore - lpToken.balanceOf(holder), value, "debited by the value");
        assertEq(lpToken.balanceOf(to) - toBefore, value, "credited by the value");
        assertEq(lpToken.totalSupply(), supplyBefore, "a transfer moves no supply");
        _assertBalancesSumToTheSupply();
        _assertPoolNotShort();
    }

    function test_transfer_toItself_keepsTheBalance() public {
        uint256 balance = lpToken.balanceOf(holder);

        vm.prank(holder);
        lpToken.transfer(holder, balance / 2);

        assertEq(lpToken.balanceOf(holder), balance, "a self-transfer moves nothing");
        _assertBalancesSumToTheSupply();
        _assertPoolNotShort();
    }

    function test_transfer_callsNothingOnThePair() public {
        _assertPoolNotShort();
        uint256 amount = lpToken.balanceOf(holder) / 3;

        vm.expectCall(address(pair), "", 0);
        vm.prank(holder);
        lpToken.transfer(other, amount);

        assertEq(lpToken.balanceOf(other), amount, "received");
    }

    function test_transferFrom_callsNothingOnThePair() public {
        _assertPoolNotShort();
        uint256 amount = lpToken.balanceOf(holder) / 3;
        vm.prank(holder);
        lpToken.approve(other, amount);

        vm.expectCall(address(pair), "", 0);
        vm.prank(other);
        lpToken.transferFrom(holder, other, amount);

        assertEq(lpToken.balanceOf(other), amount, "pulled");
        assertEq(lpToken.allowance(holder, other), 0, "the allowance is spent");
    }

    function test_transfer_moreThanTheBalance_reverts() public {
        uint256 balance = lpToken.balanceOf(holder);
        vm.prank(holder);
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, holder, balance, balance + 1)
        );
        lpToken.transfer(other, balance + 1);
    }

    function test_transferFrom_withPermit() public {
        uint256 amount = lpToken.balanceOf(holder) / 4;
        uint256 deadline = vm.getBlockTimestamp() + 1 days;
        bytes32 digest = MessageHashUtils.toTypedDataHash(
            lpToken.DOMAIN_SEPARATOR(),
            keccak256(abi.encode(PERMIT_TYPEHASH, holder, other, amount, lpToken.nonces(holder), deadline))
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(HOLDER_PK, digest);

        vm.prank(other);
        lpToken.permit(holder, other, amount, deadline, v, r, s);
        vm.prank(other);
        lpToken.transferFrom(holder, other, amount);

        assertEq(lpToken.balanceOf(other), amount, "permit then pull");
        assertEq(lpToken.nonces(holder), 1, "nonce consumed");
    }

    function test_transferFrom_withoutAllowance_reverts() public {
        vm.prank(other);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, other, 0, 1));
        lpToken.transferFrom(holder, other, 1);
    }

    function test_initialize_cannotRunTwice() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        lpToken.initialize(IUniPoolPair(address(pair)));
    }

    function test_setLPToken_isOneShotAndFactoryOnly() public {
        vm.prank(address(factory));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLPTokenSet.selector);
        pair.setLPToken(address(1));

        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.setLPToken(address(1));

        assertEq(IUniPoolPair(address(pair)).getLPToken(), address(lpToken), "still wired");
    }

    function test_beaconUpgrade_switchesTheImplementationAndKeepsTheBalances() public {
        address beacon = factory.getLPTokenBeacon();
        address newImpl = address(deployUniPoolLPToken());
        uint256 holderBefore = lpToken.balanceOf(holder);
        uint256 supplyBefore = lpToken.totalSupply();

        UpgradeableBeacon(beacon).upgradeTo(newImpl);

        assertEq(UpgradeableBeacon(beacon).implementation(), newImpl, "switched");
        assertEq(lpToken.balanceOf(holder), holderBefore, "balances survive");
        assertEq(lpToken.totalSupply(), supplyBefore, "the supply survives");
        assertEq(address(lpToken.getPair()), address(pair), "the wiring survives");
        assertEq(lpToken.symbol(), "evLP", "the metadata survives");

        uint256 burned = holderBefore / 10;
        vm.prank(holder);
        pair.burn(burned, holder);
        assertEq(supplyBefore - lpToken.totalSupply(), burned, "the pair still burns through it");
    }

    function _assertBalancesSumToTheSupply() internal view {
        address[] memory holders = new address[](5);
        holders[0] = lp;
        holders[1] = holder;
        holders[2] = other;
        holders[3] = address(0xdead);
        holders[4] = address(pair);
        assertEq(lpHeldBy(address(pair), holders), lpToken.totalSupply(), "the balances sum to the pair's LP supply");
    }

    function _assertPoolNotShort() internal view {
        (uint256 reserve0, uint256 reserve1) = IUniPoolPair(address(pair)).getReserves();
        assertGe(token0.balanceOf(address(pair)), reserve0, "token0 not short");
        assertGe(token1.balanceOf(address(pair)), reserve1, "token1 not short");
    }
}
