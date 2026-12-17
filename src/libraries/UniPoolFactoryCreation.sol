// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { BeaconProxy } from "@openzeppelin-contracts-5/proxy/beacon/BeaconProxy.sol";
import { SafeERC20 } from "@openzeppelin-contracts-5/token/ERC20/utils/SafeERC20.sol";

import "../UniPoolTypes.sol";
import { ICapacityModel } from "../interfaces/ICapacityModel.sol";
import { IUniPoolFactory } from "../interfaces/IUniPoolFactory.sol";
import { IUniPoolLPToken } from "../interfaces/IUniPoolLPToken.sol";
import { IUniPoolPair } from "../interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { IUniPoolSupplyToken } from "../interfaces/IUniPoolSupplyToken.sol";
import { MAX_A, MAX_FEE_GAMMA, MAX_GAMMA, MIN_A, MIN_GAMMA } from "./CryptoSwapConstants.sol";
import { TickMath } from "./TickMath.sol";
import { BPS, PIPS, WAD } from "./UniPoolConstants.sol";
import { UniPoolFactoryConstants as Constants } from "./UniPoolFactoryConstants.sol";
import { UniPoolFactorySetters as Setters } from "./UniPoolFactorySetters.sol";
import { UniPoolFactoryUtils as Utils } from "./UniPoolFactoryUtils.sol";
import { UniPoolPairConstants as PairConstants } from "./UniPoolPairConstants.sol";

/// @title The externally-linked pair creation for `UniPoolFactory`.
/// @notice Reached by `delegatecall`, so the factory stays the deployer (same CREATE2 addresses, `msg.sender`, events
/// and pair-side `onlyFactory` checks as inline code) while the creation code stays out of the factory's own EIP-170
/// budget. Access control stays on the factory wrapper — nothing here is authorized.
library UniPoolFactoryCreation {
    using SafeERC20 for IERC20;

    /// @notice Creates a pair, left fully paused (see {IUniPoolFactory.createPairWithConfig}).
    /// @param token0 The pair's token0, kept in the order given: the curve's numeraire.
    /// @param token1 The pair's token1.
    /// @param tier The tick tier the pair is created on.
    /// @param amount0 The `token0` genesis liquidity.
    /// @param amount1 The `token1` genesis liquidity.
    /// @param to The recipient of the genesis LP tokens.
    /// @param config The economic configuration, validated against the factory caps.
    /// @return pair_ The pair created.
    /// @return lpAmount_ The genesis LP amount minted to `to`.
    function createPairWithConfig(
        address token0,
        address token1,
        uint24 tier,
        uint128 amount0,
        uint128 amount1,
        address to,
        PairCreationConfig calldata config
    ) external returns (IUniPoolPair pair_, uint256 lpAmount_) {
        (pair_, lpAmount_) = _createPair(token0, token1, tier, amount0, amount1, to, config);
    }

    /// @notice The smallest tick buffer a creation admits for `config` on `tier` ({IUniPoolFactory.minTickBuffer}).
    /// @param tier The tick tier.
    /// @param config The economic configuration.
    /// @return minTickBuffer_ The smallest admitted tick buffer, in ticks of the tier's grid.
    function minTickBuffer(uint24 tier, PairCreationConfig calldata config)
        external
        view
        returns (uint256 minTickBuffer_)
    {
        minTickBuffer_ = _minTickBuffer(tier, config);
    }

    /// @notice Deploys, registers and seeds a pair, then pauses every one of its entry points.
    /// @param token0 The pair's token0, kept in the order given: the curve's numeraire.
    /// @param token1 The pair's token1.
    /// @param tier The tick tier the pair is created on.
    /// @param amount0 The `token0` genesis liquidity.
    /// @param amount1 The `token1` genesis liquidity.
    /// @param to The recipient of the genesis LP tokens.
    /// @param config The economic configuration, validated in {_deployPair}.
    /// @return pair_ The pair created.
    /// @return lpAmount_ The genesis LP amount minted to `to`.
    function _createPair(
        address token0,
        address token1,
        uint24 tier,
        uint128 amount0,
        uint128 amount1,
        address to,
        PairCreationConfig memory config
    ) private returns (IUniPoolPair pair_, uint256 lpAmount_) {
        require(token0 != token1, IUniPoolFactory.UniPoolFactoryIdenticalAddresses());
        require(to != address(0), IUniPoolFactory.UniPoolFactoryInvalidAddress());
        // no address sort: token0 is the curve's numeraire (`D`, its `[MIN_D, MAX_D]` domain and the price scale are
        // counted in token0 units), so the creator picks it, as in Curve. The registry is written under both
        // orderings, and the periphery reads the order from the pair, so no lookup depends on it
        require(token0 != address(0) && token1 != address(0), IUniPoolFactory.UniPoolFactoryInvalidAddress());

        pair_ = _deployPair(token0, token1, tier, config);

        IERC20(token0).safeTransferFrom(msg.sender, address(this), amount0);
        IERC20(token1).safeTransferFrom(msg.sender, address(this), amount1);
        IERC20(token0).forceApprove(address(pair_), amount0);
        IERC20(token1).forceApprove(address(pair_), amount1);
        lpAmount_ = pair_.mint(amount0, amount1, to, "");
        // paused only after the genesis mint, which `PAUSE_MINT` would refuse: the pair leaves its creation with
        // every entry point closed, and opens on an explicit {IUniPoolFactory.unpause}
        pair_.setPaused(PairConstants.PAUSE_ALL, true);
    }

    /// @notice Deploys a pair on a tick tier, registers it, wires its satellites and announces its parameters.
    /// @param token0 The pair's token0.
    /// @param token1 The pair's token1.
    /// @param tier The tick tier the pair is created on; the pair's `initialize` reverts on one no grid takes.
    /// @param config The economic configuration, validated here against the factory caps.
    /// @return pair_ The pair deployed.
    function _deployPair(address token0, address token1, uint24 tier, PairCreationConfig memory config)
        private
        returns (IUniPoolPair pair_)
    {
        IUniPoolFactory.Storage storage s = Utils._getMainStorage();

        // the creation salt is the token pair's generation index: 0 for its first pair, then one per creation, so
        // no CREATE2 input ever repeats and nothing is asked of the caller. The registry mappings are written
        // under both token orderings, so every getter reads directly whatever order it is given.
        uint256 salt = s.pairCount[token0][token1];
        s.pairCount[token0][token1] = salt + 1;
        s.pairCount[token1][token0] = salt + 1;

        _validateConfig(config, tier);

        InitPairParams memory params = InitPairParams({
            token0: IERC20(token0),
            token1: IERC20(token1),
            factory: IUniPoolFactory(address(this)),
            capacityModel: ICapacityModel(s.capacityModel),
            feeCollector: s.feeCollector,
            config: config,
            tier: tier
        });

        pair_ = IUniPoolPair(
            address(
                new BeaconProxy{ salt: keccak256(abi.encode(token0, token1, salt)) }(
                    s.pairBeacon, abi.encodeCall(IUniPoolPairCore.initialize, (params))
                )
            )
        );

        // no entry names "the" pair of a token couple: its generations coexist (one per tick tier or configuration,
        // or a replacement next to a terminally emptied market), each under its own salt in `pairBySalt` (never
        // re-pointed), in `allPairs`, the append-only record of every pair ever created, and in `isPair`, which is
        // set once here and never cleared: it is the by-ADDRESS membership test the periphery names a pair with.
        s.pairBySalt[token0][token1][salt] = address(pair_);
        s.pairBySalt[token1][token0][salt] = address(pair_);
        s.isPair[address(pair_)] = true;
        s.pairTier[address(pair_)] = tier;
        s.allPairs.push(address(pair_));

        emit IUniPoolFactory.PairCreated(token0, token1, address(pair_), tier, salt, s.allPairs.length);
        // the satellites and the parameter baseline are announced AFTER PairCreated, so indexers observe the
        // pool's creation before its wiring and configuration
        _wireSatellites(pair_, token0, token1, salt);
        pair_.announceParams();
    }

    /// @notice Deploys a new pair's satellites — its LP token ({IUniPoolLPToken}) on the LP-token beacon, then its
    /// two supply satellites ({IUniPoolSupplyToken}), one beacon proxy per side on the supply-token beacon — and
    /// wires them into the pair (its one-shot {IUniPoolPairCore.setLPToken} and {IUniPoolPairCore.setSupplyTokens}).
    /// @param pair The pair just created.
    /// @param token0 The pair's token0.
    /// @param token1 The pair's token1.
    /// @param salt The pair's creation salt, so the satellites' CREATE2 salts never repeat either.
    function _wireSatellites(IUniPoolPair pair, address token0, address token1, uint256 salt) private {
        IUniPoolFactory.Storage storage s = Utils._getMainStorage();
        // the pair's own salt: the init code (beacon, initializer) differs, so the CREATE2 input never repeats
        pair.setLPToken(
            address(
                new BeaconProxy{ salt: keccak256(abi.encode(token0, token1, salt)) }(
                    s.lpTokenBeacon, abi.encodeCall(IUniPoolLPToken.initialize, (pair))
                )
            )
        );
        address beacon = s.supplyTokenBeacon;
        address supplyToken0 = address(
            new BeaconProxy{ salt: keccak256(abi.encode(token0, token1, salt, true)) }(
                beacon, abi.encodeCall(IUniPoolSupplyToken.initialize, (pair, true))
            )
        );
        address supplyToken1 = address(
            new BeaconProxy{ salt: keccak256(abi.encode(token0, token1, salt, false)) }(
                beacon, abi.encodeCall(IUniPoolSupplyToken.initialize, (pair, false))
            )
        );
        pair.setSupplyTokens(supplyToken0, supplyToken1);
    }

    /// @notice Validates a creation config against the factory caps and the cross-parameter couplings.
    /// @param config The economic configuration to validate.
    /// @param tier The tick tier the pair is created on.
    function _validateConfig(PairCreationConfig memory config, uint24 tier) private view {
        PairFeeConfig memory fees = config.fees;
        PairInterestConfig memory interest = config.interest;
        PairBorrowRiskConfig memory borrowRisk = config.borrowRisk;
        PairCurveConfig memory curve = config.curve;
        PairOrderConfig memory orders = config.orders;

        require(
            fees.lpSwapFeePips >= Constants.MIN_LP_SWAP_FEE_PIPS, IUniPoolFactory.UniPoolFactoryLpSwapFeeBelowFloor()
        );
        require(
            uint256(fees.lpSwapFeePips) + fees.protocolSwapFeePips <= Constants.MAX_COMBINED_SWAP_FEES_PIPS,
            IUniPoolFactory.UniPoolExceedMaxFees()
        );
        require(fees.burnFeePips <= Constants.MAX_BURN_FEE_PIPS, IUniPoolFactory.UniPoolExceedMax());
        require(fees.protocolLoanFeePips <= Constants.MAX_PROTOCOL_LOAN_FEE_PIPS, IUniPoolFactory.UniPoolExceedMax());
        require(fees.swapFeeGamma <= MAX_FEE_GAMMA, IUniPoolFactory.UniPoolFactoryInvalidDynamicFee());
        require(
            fees.swapFeeGamma == 0 || fees.lpSwapOutFeePips >= fees.lpSwapFeePips,
            IUniPoolFactory.UniPoolFactoryInvalidDynamicFee()
        );
        Setters._requireFeeEnvelope(
            fees.lpSwapFeePips,
            fees.lpSwapOutFeePips,
            fees.swapFeeGamma,
            fees.protocolSwapFeePips,
            fees.utilizationFeeMaxPips,
            borrowRisk.liquidationPenaltyBps
        );
        require(fees.utilizationKinkBps >= BPS, IUniPoolFactory.UniPoolFactoryUtilizationKinkBelowCap());

        require(
            interest.protocolInterestFeePips <= Constants.MAX_PROTOCOL_INTEREST_FEE_PIPS,
            IUniPoolFactory.UniPoolExceedMax()
        );
        require(interest.optimalPointBps < BPS, IUniPoolFactory.UniPoolExceedMax());
        require(interest.optimalPointBps != 0, IUniPoolFactory.UniPoolZeroOptimalPoint());
        // widen before summing: three `uint32` legs can carry past `2^32` and would panic ahead of the bound below
        uint256 sumInterest =
            uint256(interest.interestRateBaseBps) + interest.interestRateOptimalBps + interest.interestRateAddBps;
        require(sumInterest <= Constants.MAX_INTEREST_RATE_BPS, IUniPoolFactory.UniPoolExceedMaxInterest());

        require(borrowRisk.borrowLimitBps < BPS, IUniPoolFactory.UniPoolExceedMax());
        require(
            borrowRisk.liquidationPenaltyBps <= Constants.MAX_LIQUIDATION_PENALTY_BPS,
            IUniPoolFactory.UniPoolMaxPenaltyExceeded()
        );
        require(borrowRisk.maxBorrowPerTickBps <= Constants.MAX_BORROW_PER_TICK_BPS, IUniPoolFactory.UniPoolExceedMax());
        require(
            borrowRisk.maxBorrowPerTickRangeBps <= Constants.MAX_BORROW_PER_TICK_RANGE_BPS,
            IUniPoolFactory.UniPoolExceedMax()
        );
        require(
            curve.swapPriceToleranceBps >= Constants.MIN_SWAP_PRICE_TOLERANCE_BPS,
            IUniPoolFactory.UniPoolFactoryInvalidSwapPriceTolerance()
        );
        // an int16 buffer above any stored tick stays below `int24.max` ({TickMath.TICK_CAP}): no upper bound needed;
        // the tick range size is bounded where the grid is built ({TickMath._buildGrid}, the pair's `initialize`)
        require(borrowRisk.tickBuffer >= 0, IUniPoolFactory.UniPoolFactoryInvalidTickBuffer());

        require(
            curve.ann >= MIN_A && curve.ann <= MAX_A && curve.gamma >= MIN_GAMMA && curve.gamma <= MAX_GAMMA,
            IUniPoolFactory.UniPoolFactoryAGammaOutOfBounds()
        );
        require(
            curve.allowedExtraProfit < WAD && curve.adjustmentStep < WAD && curve.maTime >= Constants.MIN_MA_TIME
                && curve.maTime <= Constants.MAX_MA_TIME,
            IUniPoolFactory.UniPoolFactoryInvalidRepegParams()
        );
        require(
            curve.priceDecay != 0 && curve.priceDecay <= Constants.MAX_PRICE_DECAY,
            IUniPoolFactory.UniPoolFactoryInvalidPriceDecay()
        );
        require(interest.lendFactorBps <= PairConstants.MAX_LEND_FACTOR_BPS, IUniPoolFactory.UniPoolExceedMax());
        require(borrowRisk.lendBorrowBps <= BPS, IUniPoolFactory.UniPoolExceedMax());
        // only the ECONOMIC duty is decidable here: this function sees no token, so it cannot know the
        // decimals the RAW duty is stated in. `initialize` re-runs BOTH floors on the derived per-side raw counts —
        // that is where a low-decimals token is rejected, not here
        require(
            orders.minTokenAmountValue >= Constants.MIN_TOKEN_AMOUNT_VALUE_FLOOR,
            IUniPoolFactory.UniPoolFactoryMinTokenAmountBelowFloor()
        );
        require(
            orders.maxFillTicks != 0 && orders.maxFillTicks <= PairConstants.HARD_MAX_FILL_TICKS,
            IUniPoolPairCore.UniPoolPairInvalidFillTicks()
        );
        require(
            fees.makerFeeLentPips <= PIPS && fees.makerFeeNonLentPips <= PIPS,
            IUniPoolPairCore.UniPoolPairMakerFeeShareExceedsMax()
        );
        // the buffer is checked non-negative above, so the widening is exact
        require(
            uint256(int256(borrowRisk.tickBuffer)) >= _minTickBuffer(tier, config),
            IUniPoolFactory.UniPoolFactoryTickBufferBelowFeeBand()
        );
    }

    /// @param tier The tick tier; one no grid takes reverts {TickMath.TickMathInvalidGrid}.
    /// @param config The economic configuration.
    /// @return minTickBuffer_ The smallest admitted tick buffer ({UniPoolFactorySetters._minTickBuffer}).
    function _minTickBuffer(uint24 tier, PairCreationConfig memory config)
        private
        view
        returns (uint256 minTickBuffer_)
    {
        uint64 lnBase = TickMath._calcLnBase(tier);
        // the grid's own refusal first, as the pair's `initialize` would raise it: a tier no grid takes has no ticks
        // to count a buffer in
        TickMath._buildGrid(lnBase, config.borrowRisk.tickRangeSize);
        PairFeeConfig memory fees = config.fees;
        minTickBuffer_ = Setters._minTickBuffer(
            lnBase,
            Setters._worstCaseFees(
                fees.lpSwapFeePips,
                fees.lpSwapOutFeePips,
                fees.swapFeeGamma,
                fees.protocolSwapFeePips,
                fees.utilizationFeeMaxPips
            ),
            config.curve.swapPriceToleranceBps,
            config.curve.priceDecay,
            Utils._getMainStorage().correctionDelay
        );
    }
}
