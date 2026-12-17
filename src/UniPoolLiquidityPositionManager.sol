// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin-contracts-5/token/ERC20/utils/SafeERC20.sol";
import { IERC721Metadata } from "@openzeppelin-contracts-5/token/ERC721/extensions/IERC721Metadata.sol";
import { Strings } from "@openzeppelin-contracts-5/utils/Strings.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import { Ownable2StepUpgradeable } from "@openzeppelin-contracts-upgradeable-5/access/Ownable2StepUpgradeable.sol";
import { UUPSUpgradeable } from "@openzeppelin-contracts-upgradeable-5/proxy/utils/UUPSUpgradeable.sol";
import { ERC721Upgradeable } from "@openzeppelin-contracts-upgradeable-5/token/ERC721/ERC721Upgradeable.sol";
import { MulticallUpgradeable } from "@openzeppelin-contracts-upgradeable-5/utils/MulticallUpgradeable.sol";
import {
    ReentrancyGuardTransientUpgradeable
} from "@openzeppelin-contracts-upgradeable-5/utils/ReentrancyGuardTransientUpgradeable.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { IUniPoolFactory } from "./interfaces/IUniPoolFactory.sol";
import { IUniPoolLiquidityPositionManager } from "./interfaces/IUniPoolLiquidityPositionManager.sol";
import { IUniPoolPair } from "./interfaces/IUniPoolPair.sol";
import { IUniPoolPairLiquidityTransferCallback } from "./interfaces/IUniPoolPairLiquidityTransferCallback.sol";
import { WAD } from "./libraries/UniPoolConstants.sol";
import { UniPoolLiquidityPositionManagerUtils as Utils } from "./libraries/UniPoolLiquidityPositionManagerUtils.sol";

/// @title UniPoolLiquidityPositionManager
/// @notice ERC-721 wrapper of liquidity positions: the manager owns the core positions, each token a part of them.
contract UniPoolLiquidityPositionManager is
    IUniPoolLiquidityPositionManager,
    ERC721Upgradeable,
    UUPSUpgradeable,
    Ownable2StepUpgradeable,
    ReentrancyGuardTransientUpgradeable,
    MulticallUpgradeable
{
    using FixedPointMathLib for uint256;
    using SafeCastLib for uint256;
    using SafeERC20 for IERC20;
    using Strings for uint256;

    string private constant NAME = "Everything Liquidity Positions";
    string private constant SYMBOL = "evPOS";

    modifier checkDeadline(uint256 deadline) {
        _checkDeadline(deadline);
        _;
    }

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @inheritdoc IUniPoolLiquidityPositionManager
    function initialize(address owner, IUniPoolFactory factory, IAllowanceTransfer permit2) external initializer {
        __ERC721_init(NAME, SYMBOL);
        __Ownable_init(owner);
        __Ownable2Step_init();
        __UUPSUpgradeable_init();
        __ReentrancyGuardTransient_init();
        __Multicall_init();

        require(address(factory) != address(0) && address(permit2) != address(0), PositionManagerZeroAddress());
        Storage storage s = Utils._getMainStorage();
        s.factory = factory;
        s.permit2 = permit2;
    }

    /// @inheritdoc UUPSUpgradeable
    function _authorizeUpgrade(address) internal override onlyOwner { }

    /// @inheritdoc IUniPoolLiquidityPositionManager
    function mint(address pair, LegDeposit[] calldata deposits, address recipient, uint256 deadline)
        external
        nonReentrant
        checkDeadline(deadline)
        returns (uint256 tokenId_, uint256 amount0_, uint256 amount1_)
    {
        require(recipient != address(0), PositionManagerZeroAddress());
        Storage storage s = Utils._getMainStorage();
        require(s.factory.isPair(pair), PositionManagerInvalidPair());
        tokenId_ = _create(s, pair);
        (amount0_, amount1_) = _deposit(s, tokenId_, pair, deposits);
        _mint(recipient, tokenId_);
    }

    /// @inheritdoc IUniPoolLiquidityPositionManager
    function increase(uint256 tokenId, LegDeposit[] calldata deposits, uint256 deadline)
        external
        nonReentrant
        checkDeadline(deadline)
        returns (uint256 amount0_, uint256 amount1_)
    {
        Storage storage s = Utils._getMainStorage();
        (amount0_, amount1_) = _deposit(s, tokenId, _authorizedPair(s, tokenId), deposits);
    }

    /// @inheritdoc IUniPoolLiquidityPositionManager
    function close(uint256 tokenId, LegClose[] calldata closes, address to, uint256 deadline)
        external
        nonReentrant
        checkDeadline(deadline)
        returns (uint256 amount0_, uint256 amount1_)
    {
        require(to != address(0), PositionManagerZeroAddress());
        require(to != address(this), PositionManagerSelfRecipient());
        require(closes.length != 0, PositionManagerInvalidAmount());
        Storage storage s = Utils._getMainStorage();
        address pair = _authorizedPair(s, tokenId);
        for (uint256 i; i < closes.length; ++i) {
            (uint256 paid0, uint256 paid1) = _closeLeg(s, tokenId, pair, closes[i], to);
            amount0_ += paid0;
            amount1_ += paid1;
        }
    }

    /// @inheritdoc IUniPoolLiquidityPositionManager
    function unwrap(uint256 tokenId, LegShares[] calldata moves, address to) external nonReentrant {
        require(to != address(0), PositionManagerZeroAddress());
        require(to != address(this), PositionManagerSelfRecipient());
        require(moves.length != 0, PositionManagerInvalidAmount());
        Storage storage s = Utils._getMainStorage();
        address pair = _authorizedPair(s, tokenId);
        for (uint256 i; i < moves.length; ++i) {
            _unwrapLeg(s, tokenId, pair, moves[i], to);
        }
    }

    /// @inheritdoc IUniPoolLiquidityPositionManager
    function burn(uint256 tokenId) external nonReentrant {
        Storage storage s = Utils._getMainStorage();
        address pair = _authorizedPair(s, tokenId);
        Position storage p = s.positions[tokenId];
        for (uint256 i; i < p.ticks.length; ++i) {
            int24 tick = p.ticks[i];
            Leg storage leg = p.legs[tick];
            require(leg.generation != _generation(pair, tick), PositionManagerNotEmpty(tick));
            emit LegPruned(tokenId, pair, tick, leg.shares, leg.generation);
            delete p.legs[tick];
        }
        delete p.ticks;
        delete p.pair;
        _burn(tokenId);
        emit PositionBurned(tokenId, pair);
    }

    /// @inheritdoc IUniPoolPairLiquidityTransferCallback
    function uniPoolPairLiquidityTransferCallback(address from, int24 tick, uint128 shares, bytes calldata data)
        external
        nonReentrant
    {
        Storage storage s = Utils._getMainStorage();
        address pair = msg.sender;
        require(s.factory.isPair(pair), PositionManagerInvalidPair());
        uint256 tokenId;
        if (data.length == 0) {
            tokenId = _create(s, pair);
            _mint(from, tokenId);
        } else {
            tokenId = abi.decode(data, (uint256));
            _checkAuthorized(_requireOwned(tokenId), from, tokenId);
            require(s.positions[tokenId].pair == pair, PositionManagerPairMismatch());
        }
        uint64 generation = _generation(pair, tick);
        uint128 legShares = _credit(s, tokenId, pair, tick, shares, generation);
        emit LiquidityWrapped(tokenId, pair, tick, from, shares, legShares, generation);
    }

    /// @inheritdoc IUniPoolLiquidityPositionManager
    function permit(address owner, IAllowanceTransfer.PermitSingle calldata permitSingle, bytes calldata signature)
        external
        returns (bytes memory err_)
    {
        try Utils._getMainStorage().permit2.permit(owner, permitSingle, signature) { }
        catch (bytes memory reason) {
            err_ = reason.length == 0 ? abi.encodeWithSelector(PositionManagerPermitFailed.selector) : reason;
        }
    }

    /// @inheritdoc IUniPoolLiquidityPositionManager
    function permitBatch(address owner, IAllowanceTransfer.PermitBatch calldata batch, bytes calldata signature)
        external
        returns (bytes memory err_)
    {
        try Utils._getMainStorage().permit2.permit(owner, batch, signature) { }
        catch (bytes memory reason) {
            err_ = reason.length == 0 ? abi.encodeWithSelector(PositionManagerPermitFailed.selector) : reason;
        }
    }

    /// @inheritdoc IUniPoolLiquidityPositionManager
    function getFactory() external view returns (IUniPoolFactory factory_) {
        factory_ = Utils._getMainStorage().factory;
    }

    /// @inheritdoc IUniPoolLiquidityPositionManager
    function getPermit2() external view returns (IAllowanceTransfer permit2_) {
        permit2_ = Utils._getMainStorage().permit2;
    }

    /// @inheritdoc IUniPoolLiquidityPositionManager
    function getPosition(uint256 tokenId) external view returns (address pair_, LegView[] memory legs_) {
        _requireOwned(tokenId);
        Position storage p = Utils._getMainStorage().positions[tokenId];
        pair_ = p.pair;
        legs_ = new LegView[](p.ticks.length);
        for (uint256 i; i < legs_.length; ++i) {
            int24 tick = p.ticks[i];
            Leg storage leg = p.legs[tick];
            legs_[i] = LegView({ tick: tick, shares: leg.shares, generation: leg.generation });
        }
    }

    /// @inheritdoc IUniPoolLiquidityPositionManager
    function getTickShares(address pair, int24 tick) external view returns (uint128 shares_, uint64 generation_) {
        TickShares storage total = Utils._getMainStorage().tickShares[pair][tick];
        (shares_, generation_) = (total.shares, total.generation);
    }

    /// @inheritdoc IUniPoolLiquidityPositionManager
    function positionAmounts(uint256 tokenId) external view returns (uint256 amount0_, uint256 amount1_) {
        _requireOwned(tokenId);
        Position storage p = Utils._getMainStorage().positions[tokenId];
        for (uint256 i; i < p.ticks.length; ++i) {
            (uint256 paid0, uint256 paid1) = _previewLeg(p, p.ticks[i], WAD);
            amount0_ += paid0;
            amount1_ += paid1;
        }
    }

    /// @inheritdoc IUniPoolLiquidityPositionManager
    function previewClose(uint256 tokenId, LegClose[] calldata closes)
        external
        view
        returns (uint256 amount0_, uint256 amount1_)
    {
        _requireOwned(tokenId);
        Position storage p = Utils._getMainStorage().positions[tokenId];
        for (uint256 i; i < closes.length; ++i) {
            (uint256 paid0, uint256 paid1) = _previewLeg(p, closes[i].tick, closes[i].fractionWad);
            amount0_ += paid0;
            amount1_ += paid1;
        }
    }

    /// @inheritdoc IERC721Metadata
    function tokenURI(uint256 tokenId)
        public
        view
        override(ERC721Upgradeable, IERC721Metadata)
        returns (string memory uri_)
    {
        _requireOwned(tokenId);
        uri_ = string.concat(
            'data:application/json;utf8,{"name":"Everything Liquidity Position ', tokenId.toString(), '"}'
        );
    }

    /// @inheritdoc IERC165
    function supportsInterface(bytes4 interfaceId)
        public
        view
        override(ERC721Upgradeable, IERC165)
        returns (bool supports_)
    {
        supports_ =
            interfaceId == type(IUniPoolPairLiquidityTransferCallback).interfaceId
                || super.supportsInterface(interfaceId);
    }

    /// @inheritdoc ERC721Upgradeable
    function _update(address to, uint256 tokenId, address auth) internal override returns (address from_) {
        from_ = super._update(to, tokenId, auth);
        // a door authorizes its caller once at entry: the token must not change hands before the door returns
        require(from_ == address(0) || to == address(0) || !_reentrancyGuardEntered(), PositionManagerTransferLocked());
    }

    /// @param deadline The latest timestamp the call may run at.
    function _checkDeadline(uint256 deadline) private view {
        require(block.timestamp <= deadline, PositionManagerDeadlinePassed());
    }

    /// @notice Creates a token bound to `pair`, not yet minted.
    /// @param s The manager's storage.
    /// @param pair The pair, already checked against the factory.
    /// @return tokenId_ The new token.
    function _create(Storage storage s, address pair) private returns (uint256 tokenId_) {
        tokenId_ = ++s.lastTokenId;
        s.positions[tokenId_].pair = pair;
        emit PositionCreated(tokenId_, pair);
    }

    /// @notice Pulls the deposits' maxima through Permit2, places each one, then refunds what the pair left.
    /// @param s The manager's storage.
    /// @param tokenId The token credited.
    /// @param pair The token's pair.
    /// @param deposits The deposits.
    /// @return amount0_ The token0 deposited.
    /// @return amount1_ The token1 deposited.
    function _deposit(Storage storage s, uint256 tokenId, address pair, LegDeposit[] calldata deposits)
        private
        returns (uint256 amount0_, uint256 amount1_)
    {
        require(deposits.length != 0, PositionManagerInvalidAmount());
        (IERC20 token0, IERC20 token1) = IUniPoolPair(pair).getTokens();
        uint256 max0;
        uint256 max1;
        for (uint256 i; i < deposits.length; ++i) {
            max0 += deposits[i].amount0Max;
            max1 += deposits[i].amount1Max;
        }
        _fund(s, token0, pair, max0);
        _fund(s, token1, pair, max1);
        for (uint256 i; i < deposits.length; ++i) {
            (uint256 used0, uint256 used1) = _depositLeg(s, tokenId, pair, deposits[i]);
            amount0_ += used0;
            amount1_ += used1;
        }
        _refund(token0, pair, max0, amount0_);
        _refund(token1, pair, max1, amount1_);
    }

    /// @notice Places one deposit in the manager's name and credits its shares to the token's leg.
    /// @param s The manager's storage.
    /// @param tokenId The token credited.
    /// @param pair The token's pair.
    /// @param deposit The deposit.
    /// @return used0_ The token0 the pair pulled.
    /// @return used1_ The token1 the pair pulled.
    function _depositLeg(Storage storage s, uint256 tokenId, address pair, LegDeposit calldata deposit)
        private
        returns (uint256 used0_, uint256 used1_)
    {
        (uint128 shares, uint128 used0, uint128 used1) = IUniPoolPair(pair)
            .placeLiquidity(deposit.tick, deposit.amount0Max, deposit.amount1Max, deposit.minShares, address(this));
        uint64 generation = _generation(pair, deposit.tick);
        uint128 legShares = _credit(s, tokenId, pair, deposit.tick, shares, generation);
        emit LiquidityAdded(tokenId, pair, deposit.tick, shares, legShares, generation);
        (used0_, used1_) = (used0, used1);
    }

    /// @notice Closes one leg's fraction, or prunes the leg when it is stale; a close that burns no core share pays 0.
    /// @param s The manager's storage.
    /// @param tokenId The token.
    /// @param pair The token's pair.
    /// @param legClose The leg and fraction.
    /// @param to The recipient of both tokens.
    /// @return paid0_ The token0 paid.
    /// @return paid1_ The token1 paid.
    function _closeLeg(Storage storage s, uint256 tokenId, address pair, LegClose calldata legClose, address to)
        private
        returns (uint256 paid0_, uint256 paid1_)
    {
        Position storage p = s.positions[tokenId];
        int24 tick = legClose.tick;
        (bool live, uint128 shares, uint256 coreFraction) = _planClose(p, tick, legClose.fractionWad);
        if (!live) {
            _prune(p, tokenId, tick);
            return (0, 0);
        }
        require(shares != 0, PositionManagerInvalidAmount());
        uint128 legShares = _debit(s, p, tick, shares);
        // the leg is debited before the pair pays `to`
        if (coreFraction != 0) (paid0_, paid1_) = IUniPoolPair(pair).closeLiquidity(tick, coreFraction, to);
        emit LiquidityClosed(tokenId, pair, tick, shares, legShares, paid0_, paid1_);
    }

    /// @notice Moves one leg's exact shares to `to`, or prunes the leg when it is stale.
    /// @param s The manager's storage.
    /// @param tokenId The token.
    /// @param pair The token's pair.
    /// @param move The leg and shares.
    /// @param to The position credited.
    function _unwrapLeg(Storage storage s, uint256 tokenId, address pair, LegShares calldata move, address to) private {
        Position storage p = s.positions[tokenId];
        int24 tick = move.tick;
        Leg storage leg = p.legs[tick];
        require(leg.index != 0, PositionManagerLegNotFound(tick));
        if (leg.generation != _generation(pair, tick)) {
            _prune(p, tokenId, tick);
            return;
        }
        require(move.shares != 0 && move.shares <= leg.shares, PositionManagerInvalidAmount());
        uint128 legShares = _debit(s, p, tick, move.shares);
        // the leg is debited before `to`'s callback runs
        IUniPoolPair(pair).transferLiquidity(tick, move.shares, to, "");
        emit LiquidityUnwrapped(tokenId, pair, tick, to, move.shares, legShares);
    }

    /// @notice Credits a leg with shares of the cell's live generation, overwriting a stale leg, and the tick's sum.
    /// @param s The manager's storage.
    /// @param tokenId The token credited.
    /// @param pair The token's pair.
    /// @param tick The leg's tick.
    /// @param shares The shares credited.
    /// @param generation The cell's live generation.
    /// @return legShares_ The leg's shares after the credit.
    function _credit(Storage storage s, uint256 tokenId, address pair, int24 tick, uint128 shares, uint64 generation)
        private
        returns (uint128 legShares_)
    {
        Position storage p = s.positions[tokenId];
        Leg storage leg = p.legs[tick];
        if (leg.index == 0) {
            p.ticks.push(tick);
            // SAFETY: one leg per int24 tick, so the slot is at most 2**24 < 2**32
            // forge-lint: disable-next-line(unsafe-typecast)
            leg.index = uint32(p.ticks.length);
        }
        legShares_ = leg.generation == generation ? leg.shares + shares : shares;
        (leg.shares, leg.generation) = (legShares_, generation);
        TickShares storage total = s.tickShares[pair][tick];
        total.shares = total.generation == generation ? total.shares + shares : shares;
        total.generation = generation;
    }

    /// @notice Debits a live leg and the tick's sum; an emptied leg is removed.
    /// @param s The manager's storage.
    /// @param p The token's position.
    /// @param tick The leg's tick.
    /// @param shares The shares debited, at most the leg's.
    /// @return legShares_ The leg's shares after the debit.
    function _debit(Storage storage s, Position storage p, int24 tick, uint128 shares)
        private
        returns (uint128 legShares_)
    {
        legShares_ = p.legs[tick].shares - shares;
        s.tickShares[p.pair][tick].shares -= shares;
        if (legShares_ == 0) _removeLeg(p, tick);
        else p.legs[tick].shares = legShares_;
    }

    /// @notice Drops a stale leg.
    /// @param p The token's position.
    /// @param tokenId The token.
    /// @param tick The leg's tick.
    function _prune(Position storage p, uint256 tokenId, int24 tick) private {
        Leg storage leg = p.legs[tick];
        emit LegPruned(tokenId, p.pair, tick, leg.shares, leg.generation);
        _removeLeg(p, tick);
    }

    /// @notice Removes a leg, moving the last tick into its slot.
    /// @param p The token's position.
    /// @param tick The leg's tick.
    function _removeLeg(Position storage p, int24 tick) private {
        uint256 index = p.legs[tick].index;
        uint256 count = p.ticks.length;
        if (index != count) {
            int24 last = p.ticks[count - 1];
            p.ticks[index - 1] = last;
            // SAFETY: index <= count, one leg per int24 tick, so at most 2**24 < 2**32
            // forge-lint: disable-next-line(unsafe-typecast)
            p.legs[last].index = uint32(index);
        }
        p.ticks.pop();
        delete p.legs[tick];
    }

    /// @notice Pulls `amount` of `token` from the caller through Permit2 and approves the pair for it.
    /// @param s The manager's storage.
    /// @param token The token.
    /// @param pair The pair.
    /// @param amount The amount (0 pulls nothing).
    function _fund(Storage storage s, IERC20 token, address pair, uint256 amount) private {
        if (amount == 0) return;
        s.permit2.transferFrom(msg.sender, address(this), amount.toUint160(), address(token));
        token.forceApprove(pair, amount);
    }

    /// @notice Clears the pair's approval and refunds the caller what the deposits left of the pull.
    /// @param token The token.
    /// @param pair The pair.
    /// @param pulled The amount pulled.
    /// @param used The amount the pair took.
    function _refund(IERC20 token, address pair, uint256 pulled, uint256 used) private {
        if (pulled == 0) return;
        token.forceApprove(pair, 0);
        if (pulled > used) token.safeTransfer(msg.sender, pulled - used);
    }

    /// @notice Requires the caller to be the token's holder or approved, and returns the token's pair.
    /// @param s The manager's storage.
    /// @param tokenId The token.
    /// @return pair_ The token's pair.
    function _authorizedPair(Storage storage s, uint256 tokenId) private view returns (address pair_) {
        _checkAuthorized(_requireOwned(tokenId), msg.sender, tokenId);
        pair_ = s.positions[tokenId].pair;
    }

    /// @notice What closing a fraction of a leg would pay on the current state, as {close} plans it.
    /// @param p The token's position.
    /// @param tick The leg's tick.
    /// @param fractionWad The fraction of the leg, WAD-scaled.
    /// @return paid0_ The token0.
    /// @return paid1_ The token1.
    function _previewLeg(Position storage p, int24 tick, uint256 fractionWad)
        private
        view
        returns (uint256 paid0_, uint256 paid1_)
    {
        (bool live,, uint256 coreFraction) = _planClose(p, tick, fractionWad);
        if (live && coreFraction != 0) {
            (paid0_, paid1_) = IUniPoolPair(p.pair).previewLiquidityClose(address(this), tick, coreFraction);
        }
    }

    /// @notice Plans a leg's close: the shares debited and the fraction of the manager's position the core closes.
    /// @param p The token's position.
    /// @param tick The leg's tick.
    /// @param fractionWad The fraction of the leg, WAD-scaled (nonzero, at most `WAD`).
    /// @return live_ Whether the leg belongs to the cell's live generation.
    /// @return shares_ The shares debited from the leg (0 = the fraction takes no share).
    /// @return coreFraction_ The fraction of the manager's position closed (0 = the core burns nothing and pays 0).
    function _planClose(Position storage p, int24 tick, uint256 fractionWad)
        private
        view
        returns (bool live_, uint128 shares_, uint256 coreFraction_)
    {
        require(fractionWad != 0 && fractionWad <= WAD, PositionManagerInvalidAmount());
        Leg storage leg = p.legs[tick];
        require(leg.index != 0, PositionManagerLegNotFound(tick));
        address pair = p.pair;
        if (leg.generation != _generation(pair, tick)) return (false, 0, 0);
        live_ = true;
        // round down: the leg never closes more than its fraction
        shares_ = fractionWad == WAD ? leg.shares : uint256(leg.shares).fullMulDiv(fractionWad, WAD).toUint128();
        if (shares_ == 0) return (true, 0, 0);
        uint256 held = IUniPoolPair(pair).getLiquidityPosition(address(this), tick).shares;
        // round down: the core burns floor(held * fraction / WAD) <= shares_, what it leaves belongs to no token
        coreFraction_ = FixedPointMathLib.min(WAD, ((uint256(shares_) + 1) * WAD - 1) / held);
    }

    /// @param pair The pair.
    /// @param tick The cell's tick.
    /// @return generation_ The cell's live generation.
    function _generation(address pair, int24 tick) private view returns (uint64 generation_) {
        generation_ = IUniPoolPair(pair).getFlipCell(tick).generation;
    }
}
