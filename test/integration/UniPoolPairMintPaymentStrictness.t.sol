// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { IUniPoolMintCallback } from "../../src/interfaces/IUniPoolMintCallback.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { lpOf } from "../utils/LPToken.sol";
import { UniPoolPairActorRoundingFixture } from "./UniPoolPairActorRoundingFixture.t.sol";

contract MintDeltaCallbackPayer is IUniPoolMintCallback {
    address public immutable PAIR;
    int256 public delta0;
    int256 public delta1;

    constructor(address pair) {
        PAIR = pair;
    }

    function setDeltas(int256 newDelta0, int256 newDelta1) external {
        (delta0, delta1) = (newDelta0, newDelta1);
    }

    function doMint(uint128 amount0, uint128 amount1) external returns (uint256 lp_) {
        lp_ = IUniPoolPair(PAIR).mint(amount0, amount1, address(this), "");
    }

    function uniPoolMintCallback(MintCallbackData calldata data) external {
        require(msg.sender == PAIR, "only the pair");
        IERC20(data.token0).transfer(PAIR, uint256(int256(data.amount0) + delta0));
        IERC20(data.token1).transfer(PAIR, uint256(int256(data.amount1) + delta1));
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool supported_) {
        supported_ = interfaceId == type(IUniPoolMintCallback).interfaceId || interfaceId == 0x01ffc9a7;
    }
}

contract UniPoolPairMintPaymentStrictnessTest is UniPoolPairActorRoundingFixture {
    MintDeltaCallbackPayer internal payer;
    uint128 internal amount0;
    uint128 internal amount1;

    function setUp() public override {
        super.setUp();
        _deploy(_config(0));
        payer = new MintDeltaCallbackPayer(address(pair));
        (uint256 reserve0, uint256 reserve1) = ipair.getReserves();
        (amount0, amount1) = (uint128(reserve0 / 10), uint128(reserve1 / 10));
        token0.mint(address(payer), uint256(amount0) + 1);
        token1.mint(address(payer), uint256(amount1) + 1);
    }

    function _expectPaymentRefused(int256 delta0, int256 delta1) internal {
        payer.setDeltas(delta0, delta1);
        uint256 supply = lpOf(address(pair)).totalSupply();
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientPayment.selector);
        payer.doMint(amount0, amount1);
        assertEq(lpOf(address(pair)).totalSupply(), supply, "a refused payment mints nothing");
    }

    function test_mint_callbackPayingExactlyMints() public {
        uint256 balance0 = token0.balanceOf(address(pair));
        uint256 balance1 = token1.balanceOf(address(pair));
        uint256 minted = payer.doMint(amount0, amount1);
        assertGt(minted, 0, "the exact payment mints");
        assertEq(token0.balanceOf(address(pair)), balance0 + amount0, "token0 arrived exactly");
        assertEq(token1.balanceOf(address(pair)), balance1 + amount1, "token1 arrived exactly");
    }

    function test_mint_callbackOverpayingToken0ByOneUnitRevertsInsufficientPayment() public {
        _expectPaymentRefused(1, 0);
    }

    function test_mint_callbackOverpayingToken1ByOneUnitRevertsInsufficientPayment() public {
        _expectPaymentRefused(0, 1);
    }

    function test_mint_callbackShortOnToken1AloneRevertsInsufficientPayment() public {
        _expectPaymentRefused(0, -1);
    }

    function test_mint_callbackShortOnToken0AloneRevertsInsufficientPayment() public {
        _expectPaymentRefused(-1, 0);
    }

    function test_mint_token0LegOnePastTheUint128ReserveRevertsInvalidAmount() public {
        (uint256 reserve0,) = ipair.getReserves();
        uint256 headroom = type(uint128).max - reserve0;
        vm.prank(entrant);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        ipair.mint(uint128(headroom + 1), amount1, entrant, "");
    }

    function test_mint_eachLegAtTheUint128ReserveHeadroomPassesTheReserveGate() public {
        (uint256 reserve0, uint256 reserve1) = ipair.getReserves();
        vm.prank(entrant);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairMintNotProportional.selector);
        ipair.mint(uint128(type(uint128).max - reserve0), amount1, entrant, "");
        vm.prank(entrant);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairMintNotProportional.selector);
        ipair.mint(amount0, uint128(type(uint128).max - reserve1), entrant, "");
    }
}
