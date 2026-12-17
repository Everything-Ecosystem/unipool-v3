// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin-contracts-5/token/ERC20/utils/SafeERC20.sol";
import { SafeCast } from "@openzeppelin-contracts-5/utils/math/SafeCast.sol";
import { Script } from "forge-std/Script.sol";
import { console2 } from "forge-std/console2.sol";

import { PairCreationConfig, TickGrid } from "../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../src/interfaces/IUniPoolPair.sol";
import { TickMath } from "../src/libraries/TickMath.sol";

/**
 * @title CreatePair
 * @notice Creates a pair on an existing factory, on any tick tier a grid takes, with an explicit configuration, and
 * seeds its genesis liquidity. The factory leaves the pair fully paused: what the configuration does not carry is set
 * afterwards through the factory setters, then {OpenPair} opens it. Its tier is the pair's for life: the tick prices
 * and the tick domain never change. A tick buffer below the smallest the factory admits on the tier
 * ({IUniPoolFactory.minTickBuffer}, at the factory's correction delay) is raised to it, and the raise logged.
 */
contract CreatePair is Script {
    using SafeERC20 for IERC20;

    /**
     * @notice Creates and seeds a pair, which stays fully paused.
     * @dev The broadcaster must hold the factory's `PAIR_CREATOR_ROLE` and the seed amounts. Token order matters: the
     * factory keeps it, so `tokenA` is the pair's token0, the curve's numeraire
     * ({IUniPoolFactory.createPairWithConfig}). A couple may hold several pairs: each creation adds one, whatever the
     * tier. A tier no grid takes reverts {TickMath.TickMathInvalidGrid} before anything is sent.
     * @param factory The existing {UniPoolFactory} proxy.
     * @param tokenA The pair's token0, the curve's numeraire: pass the quote asset.
     * @param tokenB The pair's token1.
     * @param tier The tick tier, in hundredths of a basis point: 10_000 is 1%, 100 is 0.01%.
     * @param amountA The amount of `tokenA` to seed as genesis liquidity.
     * @param amountB The amount of `tokenB` to seed as genesis liquidity.
     * @param to The recipient of the genesis LP position.
     * @param config The pair's economic configuration: the factory holds no default.
     * @return pair_ The created pair.
     * @return lpAmount_ The amount of LP tokens minted to `to`.
     */
    function run(
        IUniPoolFactory factory,
        IERC20 tokenA,
        IERC20 tokenB,
        uint24 tier,
        uint128 amountA,
        uint128 amountB,
        address to,
        PairCreationConfig calldata config
    ) external returns (IUniPoolPair pair_, uint256 lpAmount_) {
        _logGrid(tier, config.borrowRisk.tickRangeSize);
        PairCreationConfig memory created = _atMinTickBuffer(factory, tier, config);

        vm.startBroadcast(msg.sender);

        // forceApprove: non-standard tokens (e.g. USDT) do not return a bool from `approve`
        tokenA.forceApprove(address(factory), amountA);
        tokenB.forceApprove(address(factory), amountB);
        (pair_, lpAmount_) =
            factory.createPairWithConfig(address(tokenA), address(tokenB), tier, amountA, amountB, to, created);

        vm.stopBroadcast();
    }

    /**
     * @notice Logs the grid a pair created on `tier` takes, sending nothing.
     * @dev Reverts {TickMath.TickMathInvalidGrid} on a tier, or a range size, no grid takes.
     * @param tier The tick tier, in hundredths of a basis point: 10_000 is 1%, 100 is 0.01%.
     * @param tickRangeSize The tick range size of the pair's configuration, in ticks.
     */
    function grid(uint24 tier, uint16 tickRangeSize) external pure {
        _logGrid(tier, tickRangeSize);
    }

    /// @notice `config` with its tick buffer raised to the smallest `factory` admits on `tier`, logged.
    /// @param factory The factory the pair is created on: its correction delay sizes the minimum.
    /// @param tier The tick tier, in hundredths of a basis point.
    /// @param config The pair's economic configuration.
    /// @return config_ The configuration the pair is created with.
    function _atMinTickBuffer(IUniPoolFactory factory, uint24 tier, PairCreationConfig calldata config)
        internal
        view
        returns (PairCreationConfig memory config_)
    {
        config_ = config;
        uint256 minTickBuffer = factory.minTickBuffer(tier, config_);
        console2.log("  min tick buffer:", minTickBuffer);
        if (uint256(int256(config_.borrowRisk.tickBuffer)) >= minTickBuffer) return config_;
        console2.log("  tick buffer raised to the minimum, from:", int256(config_.borrowRisk.tickBuffer));
        config_.borrowRisk.tickBuffer = SafeCast.toInt16(SafeCast.toInt256(minTickBuffer));
    }

    /// @notice Builds the grid of `tier` as a pair does at `initialize` and logs it.
    /// @dev Reverts {TickMath.TickMathInvalidGrid} on a tier, or a range size, no grid takes.
    /// @param tier The tick tier, in hundredths of a basis point.
    /// @param tickRangeSize The tick range size of the pair's configuration, in ticks.
    function _logGrid(uint24 tier, uint16 tickRangeSize) internal pure {
        TickGrid built = TickMath._buildGrid(TickMath._calcLnBase(tier), tickRangeSize);
        console2.log("tick tier (1e-6 per tick):", uint256(tier));
        console2.log("  lnBase (WAD):", uint256(TickMath._lnBase(built)));
        console2.log("  min tick:", TickMath._minTick(built));
        console2.log("  max tick:", TickMath._maxTick(built));
        console2.log("  min price (wei):", TickMath._minPrice(built));
        console2.log("  tick range size:", uint256(tickRangeSize));
    }
}
