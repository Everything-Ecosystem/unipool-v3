// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {
    ReentrancyGuardTransientUpgradeable
} from "@openzeppelin-contracts-upgradeable-5/utils/ReentrancyGuardTransientUpgradeable.sol";
import { EIP712Upgradeable } from "@openzeppelin-contracts-upgradeable-5/utils/cryptography/EIP712Upgradeable.sol";

import "./UniPoolTypes.sol";
import { ICapacityModel } from "./interfaces/ICapacityModel.sol";
import { IUniPoolPairCore } from "./interfaces/IUniPoolPairCore.sol";
import { UniPoolPairBorrow as Borrow } from "./libraries/UniPoolPairBorrow.sol";
import { UniPoolPairBorrowSingle as BorrowSingle } from "./libraries/UniPoolPairBorrowSingle.sol";
import { UniPoolPairBurn as BurnLib } from "./libraries/UniPoolPairBurn.sol";
import { UniPoolPairConstants as Constants } from "./libraries/UniPoolPairConstants.sol";
import { UniPoolPairFlash as FlashLib } from "./libraries/UniPoolPairFlash.sol";
import { UniPoolPairFlip as Flip } from "./libraries/UniPoolPairFlip.sol";
import { UniPoolPairIntents as Intents } from "./libraries/UniPoolPairIntents.sol";
import { UniPoolPairLend as Lend } from "./libraries/UniPoolPairLend.sol";
import { UniPoolPairLimitOrder as LimitOrder } from "./libraries/UniPoolPairLimitOrder.sol";
import { UniPoolPairLimitOrderExit as LimitOrderExit } from "./libraries/UniPoolPairLimitOrderExit.sol";
import { UniPoolPairLiquidate as Liquidate } from "./libraries/UniPoolPairLiquidate.sol";
import { UniPoolPairMarketSetters as MarketSetters } from "./libraries/UniPoolPairMarketSetters.sol";
import { UniPoolPairMint as MintLib } from "./libraries/UniPoolPairMint.sol";
import { UniPoolPairMoveLoan as MoveLoan } from "./libraries/UniPoolPairMoveLoan.sol";
import { UniPoolPairRamp as Ramp } from "./libraries/UniPoolPairRamp.sol";
import { UniPoolPairRepay as Repay } from "./libraries/UniPoolPairRepay.sol";
import { UniPoolPairRepeg as Repeg } from "./libraries/UniPoolPairRepeg.sol";
import { UniPoolPairSetters as Setters } from "./libraries/UniPoolPairSetters.sol";
import { UniPoolPairState as State } from "./libraries/UniPoolPairState.sol";
import { UniPoolPairSupply as Supply } from "./libraries/UniPoolPairSupply.sol";
import { UniPoolPairSurplus as Surplus } from "./libraries/UniPoolPairSurplus.sol";
import { UniPoolPairSwap as SwapLib } from "./libraries/UniPoolPairSwap.sol";
import { UniPoolPairTransferLoan as TransferLoan } from "./libraries/UniPoolPairTransferLoan.sol";
import { UniPoolPairUtils as Utils } from "./libraries/UniPoolPairUtils.sol";

/// @title UniPoolPair
/// @notice A UniPool trading pair with lending functionality; each pair is a beacon proxy pointing to this
/// implementation. Its LP token is a satellite ({UniPoolLPToken}) the pair mints and burns through.
contract UniPoolPair is EIP712Upgradeable, IUniPoolPairCore, ReentrancyGuardTransientUpgradeable {
    /// @notice The views satellite the fallback serves the pair's view selectors from (see {UniPoolPairViews}).
    /// @custom:oz-upgrades-unsafe-allow state-variable-immutable
    address private immutable VIEWS;

    modifier onlyFactory() {
        _onlyFactory();
        _;
    }

    /// @param views The deployed views satellite ({UniPoolPairViews}).
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(address views) {
        require(views != address(0), UniPoolPairZeroAddress());
        VIEWS = views;
        _disableInitializers();
    }

    /// @notice Serves the {IUniPoolPairViews} selectors from the read-only satellite, preserving the full
    /// {IUniPoolPair} ABI at the pair address.
    fallback() external {
        // read-only by construction: the satellite implements only view/pure functions, so this delegatecall
        // cannot write pair state; unknown selectors revert in the satellite exactly as they reverted here
        address views = VIEWS;
        // the buffer starts at the free memory pointer and never moves it — the one allowance a memory-safe
        // block needs. Copying to offset 0 instead clobbers that pointer and the zero slot, so solc emits no
        // `memoryguard` for the whole contract and the optimizer loses the memory it spills stack slots into
        assembly ("memory-safe") {
            let buffer := mload(0x40)
            calldatacopy(buffer, 0, calldatasize())
            let ok := delegatecall(gas(), views, buffer, calldatasize(), 0, 0)
            returndatacopy(buffer, 0, returndatasize())
            if iszero(ok) { revert(buffer, returndatasize()) }
            return(buffer, returndatasize())
        }
    }

    /// @inheritdoc IUniPoolPairCore
    function initialize(InitPairParams calldata) external initializer {
        // the pair's state first: the domain name is the LP name, derived from the two tokens it records
        _delegate(address(Setters), Setters.initialize.selector, 0, 0);
        string memory lpName;
        // the return data, still the library call's (no call ran after it), is `abi.encode(lpName)`: past its offset
        // word, the length and the padded bytes are copied to the free memory pointer, which then moves past them
        assembly ("memory-safe") {
            lpName := mload(0x40)
            let size := sub(returndatasize(), 0x20)
            returndatacopy(lpName, 0x20, size)
            mstore(0x40, add(lpName, size))
        }
        __EIP712_init(lpName, "1");
        __ReentrancyGuardTransient_init();
    }

    /// @inheritdoc IUniPoolPairCore
    function announceParams() external onlyFactory {
        Setters.announceParams();
    }

    /// @inheritdoc IUniPoolPairCore
    function setSupplyTokens(address supplyToken0, address supplyToken1) external onlyFactory {
        Setters.setSupplyTokens(supplyToken0, supplyToken1);
    }

    /// @inheritdoc IUniPoolPairCore
    function setLPToken(address lpToken) external onlyFactory {
        Setters.setLPToken(lpToken);
    }

    /* -------------------------------------------------------------------------- */
    /*                             External functions                             */
    /* -------------------------------------------------------------------------- */

    /// @inheritdoc IUniPoolPairCore
    function mint(uint128 amount0, uint128 amount1, address to, bytes calldata data)
        external
        nonReentrant
        returns (uint256 lpAmount_)
    {
        lpAmount_ = MintLib.mint(amount0, amount1, to, data);
        State.emitSync();
    }

    /// @inheritdoc IUniPoolPairCore
    function burn(uint256 lpAmount, address to) external nonReentrant returns (uint128 amount0_, uint128 amount1_) {
        (amount0_, amount1_) = BurnLib.burn(lpAmount, to);
    }

    /// @inheritdoc IUniPoolPairCore
    function swap(SwapParams calldata params) external nonReentrant {
        SwapLib.swap(params);
    }

    /// @inheritdoc IUniPoolPairCore
    function swap(SwapParams calldata params, uint16 maxFillTicks) external nonReentrant {
        SwapLib.swap(params, maxFillTicks);
    }

    /// @inheritdoc IUniPoolPairCore
    function swapWithHint(SwapParams calldata params, uint16 kStar) external nonReentrant returns (uint128 amountOut_) {
        amountOut_ = SwapLib.swapWithHint(params, kStar);
    }

    /// @inheritdoc IUniPoolPairCore
    function fillTick(FillTickParams calldata) external returns (uint128 amountOut_, uint128 amountInUsed_) {
        _forward(address(LimitOrder), LimitOrder.fillTick.selector, 0, 0);
    }

    /// @inheritdoc IUniPoolPairCore
    function fillTicks(bool, uint128, TickFill[] calldata, address)
        external
        returns (uint256 amountOut_, uint128 amountInUsed_)
    {
        _forward(address(LimitOrder), LimitOrder.fillTicks.selector, 0, 0);
    }

    /// @inheritdoc IUniPoolPairCore
    function borrow(BorrowParams calldata) external returns (LoanId loanId_, uint128 collateral_, bytes memory batch_) {
        _forward(address(BorrowSingle), BorrowSingle.borrow.selector, 0, 0);
    }

    /// @inheritdoc IUniPoolPairCore
    function borrow(BorrowMultipleParams calldata)
        external
        returns (LoanId[] memory loanIds_, uint128 collateral_, bytes memory batch_)
    {
        _forward(address(Borrow), Borrow.borrowMultiple.selector, 0, 0);
    }

    /// @inheritdoc IUniPoolPairCore
    function repay(RepayParams calldata, bytes calldata)
        external
        returns (bool success_, uint256 remainingAmount_, bytes memory batch_)
    {
        _forward(address(Repay), Repay.repay.selector, 0, 0);
    }

    /// @inheritdoc IUniPoolPairCore
    function lendCollateral(LoanId, bytes calldata) external returns (bytes memory batch_) {
        _forward(address(Lend), Lend.lendCollateral.selector, 0, 0);
    }

    /// @inheritdoc IUniPoolPairCore
    function unlendCollateral(LoanId, bytes calldata) external returns (bytes memory batch_) {
        _forward(address(Lend), Lend.unlendCollateral.selector, 0, 0);
    }

    /// @inheritdoc IUniPoolPairCore
    function lendAssets(bool isToken0, uint128 assets, address to)
        external
        nonReentrant
        returns (uint128 shares_, uint128 amount_)
    {
        (shares_, amount_) = Supply.lendAssets(isToken0, assets, to);
    }

    /// @inheritdoc IUniPoolPairCore
    function lendShares(bool isToken0, uint128 shares, address to)
        external
        nonReentrant
        returns (uint128 assets_, uint128 amount_)
    {
        (assets_, amount_) = Supply.lendShares(isToken0, shares, to);
    }

    /// @inheritdoc IUniPoolPairCore
    function unlendShares(bool isToken0, uint128 shares, address to)
        external
        nonReentrant
        returns (uint256 withdrawn_, uint128 amount_)
    {
        (withdrawn_, amount_) = Supply.unlendShares(isToken0, shares, to);
    }

    /// @inheritdoc IUniPoolPairCore
    function unlendAssets(bool isToken0, uint128 assets, address to)
        external
        nonReentrant
        returns (uint128 shares_, uint128 amount_)
    {
        (shares_, amount_) = Supply.unlendAssets(isToken0, assets, to);
    }

    /// @inheritdoc IUniPoolPairCore
    function transferSupply(bool isToken0, address from, address to, uint128 shares) external nonReentrant {
        Supply.transferSupply(isToken0, from, to, shares);
    }

    /// @inheritdoc IUniPoolPairCore
    function unlendSharesFrom(bool isToken0, address owner, uint128 shares, address to)
        external
        nonReentrant
        returns (uint256 withdrawn_, uint128 amount_)
    {
        (withdrawn_, amount_) = Supply.unlendSharesFrom(isToken0, owner, shares, to);
    }

    /// @inheritdoc IUniPoolPairCore
    function unlendAssetsFrom(bool isToken0, address owner, uint128 assets, address to)
        external
        nonReentrant
        returns (uint128 shares_, uint128 amount_)
    {
        (shares_, amount_) = Supply.unlendAssetsFrom(isToken0, owner, assets, to);
    }

    /// @inheritdoc IUniPoolPairCore
    function transferLoan(LoanId, address, bytes calldata)
        external
        returns (bytes memory batch_, bytes memory movedBatch_)
    {
        _forward(address(TransferLoan), TransferLoan.transferLoan.selector, 3, 4);
    }

    /// @inheritdoc IUniPoolPairCore
    function moveLoanTick(MoveLoanTickParams calldata, bytes calldata)
        external
        returns (uint128 collateral_, bytes memory batch_)
    {
        _forward(address(MoveLoan), MoveLoan.moveLoanTick.selector, 2, 3);
    }

    /// @inheritdoc IUniPoolPairCore
    function executeFor(
        address signer,
        Delegation calldata delegation,
        bytes calldata signature,
        bytes[] calldata batches
    ) external nonReentrant returns (bytes[] memory batches_) {
        batches_ = Intents.executeFor(signer, delegation, signature, batches, _domainSeparatorV4());
    }

    /// @inheritdoc IUniPoolPairCore
    function invalidateNonces(uint256 wordPos, uint256 mask) external {
        TransferLoan.invalidateNonces(wordPos, mask);
    }

    /// @inheritdoc IUniPoolPairCore
    function hashDelegation(address signer, Delegation calldata delegation) external view returns (bytes32 digest_) {
        digest_ = Intents.hashDelegation(signer, delegation, _domainSeparatorV4());
    }

    /// @inheritdoc IUniPoolPairCore
    function placeOrder(bool, int24, uint128, bool, address)
        external
        returns (uint256 orderId_, uint128 inputAmount_, bytes memory batch_)
    {
        _forward(address(LimitOrder), LimitOrder.placeOrder.selector, 0, 0);
    }

    /// @inheritdoc IUniPoolPairCore
    function cancelOrder(uint256, uint256, bool, address, bytes calldata)
        external
        returns (uint256 cancelled_, bytes memory batch_)
    {
        _forward(address(LimitOrderExit), LimitOrderExit.cancelOrder.selector, 0, 0);
    }

    /// @inheritdoc IUniPoolPairCore
    function collectOrder(uint256, address, bytes calldata)
        external
        returns (uint256 collectedOutput_, uint256 claimedOutput_, bytes memory batch_)
    {
        _forward(address(LimitOrderExit), LimitOrderExit.collectOrder.selector, 0, 0);
    }

    /// @inheritdoc IUniPoolPairCore
    function transferOrder(uint256, address, bytes calldata, bytes calldata)
        external
        returns (bytes memory batch_, bytes memory movedBatch_)
    {
        _forward(address(LimitOrderExit), LimitOrderExit.transferOrder.selector, 0, 0);
    }

    /// @inheritdoc IUniPoolPairCore
    function placeLiquidity(int24 tick, uint128 amount0Max, uint128 amount1Max, uint128 minShares, address owner)
        external
        nonReentrant
        returns (uint128 shares_, uint128 amount0_, uint128 amount1_)
    {
        (shares_, amount0_, amount1_) = Flip.placeLiquidity(tick, amount0Max, amount1Max, minShares, owner);
    }

    /// @inheritdoc IUniPoolPairCore
    function closeLiquidity(int24 tick, uint256 fractionWad, address to)
        external
        nonReentrant
        returns (uint256 amount0_, uint256 amount1_)
    {
        (amount0_, amount1_) = Flip.closeLiquidity(tick, fractionWad, to);
    }

    /// @inheritdoc IUniPoolPairCore
    function transferLiquidity(int24 tick, uint128 shares, address to, bytes calldata data) external nonReentrant {
        Flip.transferLiquidity(tick, shares, to, data);
    }

    /// @inheritdoc IUniPoolPairCore
    function placeOrders(OrderPlacement[] calldata, address)
        external
        returns (uint256 firstOrderId_, bytes[] memory batches_)
    {
        _forward(address(LimitOrder), LimitOrder.placeOrders.selector, 0, 0);
    }

    /// @inheritdoc IUniPoolPairCore
    function exitOrders(OrderExit[] calldata, address, bytes[] calldata) external returns (bytes[] memory batches_) {
        _forward(address(LimitOrderExit), LimitOrderExit.exitOrders.selector, 0, 0);
    }

    /// @inheritdoc IUniPoolPairCore
    function liquidate() external nonReentrant returns (LiquidationResult memory result_) {
        result_ = Liquidate.liquidateExternal(Constants.STANDALONE_LIQUIDATION_ITER);
    }

    /// @inheritdoc IUniPoolPairCore
    function liquidate(uint256 iter) external nonReentrant returns (LiquidationResult memory result_) {
        result_ = Liquidate.liquidateExternal(iter);
    }

    /// @inheritdoc IUniPoolPairCore
    function updateState() external nonReentrant {
        State.updateStateExternal();
    }

    /// @inheritdoc IUniPoolPairCore
    function stabilize() external nonReentrant {
        Liquidate.stabilize();
    }

    /// @inheritdoc IUniPoolPairCore
    function distributeProtocolFees() external nonReentrant {
        // routed through the EXTERNAL {UniPoolPairLiquidate.distributeProtocolFees} (delegatecall, not inlined) to keep
        // the cascade code out of the pair's runtime and out of the State/Liquidate import cycle
        Liquidate.distributeProtocolFees();
    }

    /// @inheritdoc IUniPoolPairCore
    function repegDonate(uint128 amount0, uint128 amount1) external nonReentrant returns (bool committed_) {
        Utils._requireNotPaused(Constants.PAUSE_REPEG_DONATE);
        Liquidate.stabilizeEntry();
        committed_ = Repeg.donate(amount0, amount1);
        State.emitSync();
    }

    /// @inheritdoc IUniPoolPairCore
    function forceRepeg() external onlyFactory nonReentrant returns (bool committed_) {
        Liquidate.stabilizeEntry();
        committed_ = Repeg.forceRepeg();
        State.emitSync();
    }

    /// @inheritdoc IUniPoolPairCore
    function maxFlashLoan(address token) external view returns (uint256 max_) {
        return FlashLib.maxFlashLoan(token);
    }

    /// @inheritdoc IUniPoolPairCore
    function flashFee(address token, uint256 amount) external view returns (uint256 fee_) {
        return FlashLib.flashFee(token, amount);
    }

    /// @inheritdoc IUniPoolPairCore
    function flashLoan(address token, uint256 amount, bytes calldata data) external {
        // NO `nonReentrant` here — DELIBERATE. The callback composes on THIS pair (leverage/deleverage/close); safety
        // is by construction, not a freeze — see {UniPoolPairFlash} (its self-lock forbids a nested flash).
        FlashLib.flashLoan(token, amount, data);
    }

    /// @inheritdoc IUniPoolPairCore
    function DOMAIN_SEPARATOR() external view returns (bytes32 separator_) {
        separator_ = _domainSeparatorV4();
    }

    /* -------------------------------------------------------------------------- */
    /*                               Admin functions                              */
    /* -------------------------------------------------------------------------- */

    /// @inheritdoc IUniPoolPairCore
    function setCapacityModel(ICapacityModel capacityModel) external onlyFactory {
        Setters.setCapacityModel(capacityModel);
    }

    /// @inheritdoc IUniPoolPairCore
    function setFeeCollector(address feeCollector) external onlyFactory {
        Setters.setFeeCollector(feeCollector);
    }

    /// @inheritdoc IUniPoolPairCore
    function setFees(uint24 lpSwapFeePips, uint24 protocolSwapFeePips, uint24 burnFeePips, uint24 protocolFeeThresholds)
        external
        onlyFactory
    {
        Setters.setFees(lpSwapFeePips, protocolSwapFeePips, burnFeePips, protocolFeeThresholds);
    }

    /// @inheritdoc IUniPoolPairCore
    function setDynamicFee(uint24 lpSwapOutFeePips, uint64 swapFeeGamma) external onlyFactory {
        Setters.setDynamicFee(lpSwapOutFeePips, swapFeeGamma);
    }

    /// @inheritdoc IUniPoolPairCore
    function setMakerFees(uint24 makerFeeLentPips, uint24 makerFeeNonLentPips) external onlyFactory {
        Setters.setMakerFees(makerFeeLentPips, makerFeeNonLentPips);
    }

    /// @inheritdoc IUniPoolPairCore
    function setUtilizationFee(uint24 utilizationFeeMaxPips, uint16 utilizationKinkBps) external onlyFactory {
        Setters.setUtilizationFee(utilizationFeeMaxPips, utilizationKinkBps);
    }

    /// @inheritdoc IUniPoolPairCore
    function setProtocolLoanFeePips(uint24 protocolLoanFeePips, bool isToken0) external onlyFactory {
        Setters.setProtocolLoanFeePips(protocolLoanFeePips, isToken0);
    }

    /// @inheritdoc IUniPoolPairCore
    function skimSurplus(bool isToken0, address to, uint256 maxAmount)
        external
        onlyFactory
        nonReentrant
        returns (uint256 skimmed_)
    {
        skimmed_ = Surplus.skimSurplus(isToken0, to, maxAmount);
    }

    /// @inheritdoc IUniPoolPairCore
    function setInterestRates(InterestParams calldata params, bool isToken0) external onlyFactory {
        Setters.setInterestRates(params, isToken0);
    }

    /// @inheritdoc IUniPoolPairCore
    function setLendFactor(bool isToken0, uint32 lendFactorBps) external onlyFactory {
        Setters.setLendFactor(isToken0, lendFactorBps);
    }

    /// @inheritdoc IUniPoolPairCore
    function setBorrowLimitBps(uint16 borrowLimitBps) external onlyFactory {
        Setters.setBorrowLimitBps(borrowLimitBps);
    }

    /// @inheritdoc IUniPoolPairCore
    function setLendBorrowBps(uint16 lendBorrowBps) external onlyFactory {
        Setters.setLendBorrowBps(lendBorrowBps);
    }

    /// @inheritdoc IUniPoolPairCore
    function setLiquidationPenaltyBps(uint16 liquidationPenaltyBps) external onlyFactory {
        Setters.setLiquidationPenaltyBps(liquidationPenaltyBps);
    }

    /// @inheritdoc IUniPoolPairCore
    function setMaxBorrowPerTickAndRange(uint32 maxBorrowPerTickBps, uint32 maxBorrowPerTickRangeBps)
        external
        onlyFactory
    {
        Setters.setMaxBorrowPerTickAndRange(maxBorrowPerTickBps, maxBorrowPerTickRangeBps);
    }

    /// @inheritdoc IUniPoolPairCore
    function setTickBuffer(int16 tickBuffer) external onlyFactory {
        Setters.setTickBuffer(tickBuffer);
    }

    /// @inheritdoc IUniPoolPairCore
    function setTickRangeSize(uint16 tickRangeSize) external onlyFactory {
        Setters.setTickRangeSize(tickRangeSize);
    }

    /// @inheritdoc IUniPoolPairCore
    function setSwapPriceToleranceBps(uint16 swapPriceToleranceBps) external onlyFactory {
        MarketSetters.setSwapPriceToleranceBps(swapPriceToleranceBps);
    }

    /// @inheritdoc IUniPoolPairCore
    function rampAGamma(uint64 futureAnn, uint64 futureGamma, uint64 futureTime) external onlyFactory {
        Ramp.rampAGamma(futureAnn, futureGamma, futureTime);
    }

    /// @inheritdoc IUniPoolPairCore
    function stopRampAGamma() external onlyFactory {
        Ramp.stopRampAGamma();
    }

    /// @inheritdoc IUniPoolPairCore
    function setRepegParams(uint64 allowedExtraProfit, uint64 adjustmentStep, uint64 maTime) external onlyFactory {
        MarketSetters.setRepegParams(allowedExtraProfit, adjustmentStep, maTime);
    }

    /// @inheritdoc IUniPoolPairCore
    function setPriceDecay(uint64 priceDecay) external onlyFactory {
        MarketSetters.setPriceDecay(priceDecay);
    }

    /// @inheritdoc IUniPoolPairCore
    function setMinTokenAmount(bool isToken0, uint128 minTokenAmount) external onlyFactory {
        MarketSetters.setMinTokenAmount(isToken0, minTokenAmount);
    }

    /// @inheritdoc IUniPoolPairCore
    function setLentOrderFactor(uint32 lentOrderFactorBps) external onlyFactory {
        MarketSetters.setLentOrderFactor(lentOrderFactorBps);
    }

    /// @inheritdoc IUniPoolPairCore
    function setFillTicks(uint16 minFillTicks, uint16 maxFillTicks) external onlyFactory {
        MarketSetters.setFillTicks(minFillTicks, maxFillTicks);
    }

    /// @inheritdoc IUniPoolPairCore
    function setPaused(uint64 flags, bool paused) external onlyFactory {
        MarketSetters.setPaused(flags, paused);
    }

    /// @notice Runs a loan door's library entry on this call's own arguments and returns what it returns, as is.
    /// @param target The door's library.
    /// @param selector The library entry's selector, whose arguments encode as the door's.
    /// @param head The door's head words when the entry takes a trailing `settled` flag the door passes false, else 0.
    /// @param offsets The bit mask of the head words that are offsets (they move by the word inserted after the head).
    function _forward(address target, bytes4 selector, uint256 head, uint256 offsets) private {
        _delegate(target, selector, head, offsets);
        // the buffer starts at the free memory pointer and never moves it, as in the fallback: the guard above was
        // already released, and the return data is still the library call's, as no call ran after it
        assembly ("memory-safe") {
            let buffer := mload(0x40)
            returndatacopy(buffer, 0, returndatasize())
            return(buffer, returndatasize())
        }
    }

    /// @notice The library call of {_forward} and {initialize}, behind the reentrancy guard every state-changing door
    /// holds.
    /// @param target The door's library.
    /// @param selector The library entry's selector.
    /// @param head The door's head words when a false `settled` word follows them, else 0.
    /// @param offsets The bit mask of the head words that are offsets.
    function _delegate(address target, bytes4 selector, uint256 head, uint256 offsets) private nonReentrant {
        // the call's own arguments with the library entry's selector in place of the door's, and a false `settled`
        // word after the head when the entry takes one: the tails move by that word, so the head offsets do; a
        // revert bubbles up
        assembly ("memory-safe") {
            let buffer := mload(0x40)
            let size := calldatasize()
            calldatacopy(buffer, 0, size)
            if head {
                let end := add(4, shl(5, head))
                calldatacopy(add(buffer, add(end, 0x20)), end, sub(size, end))
                mstore(add(buffer, end), 0)
                for { let i := 0 } lt(i, head) { i := add(i, 1) } {
                    if and(shr(i, offsets), 1) {
                        let word := add(buffer, add(4, shl(5, i)))
                        mstore(word, add(mload(word), 0x20))
                    }
                }
                size := add(size, 0x20)
            }
            mstore(buffer, or(shr(32, shl(32, mload(buffer))), selector))
            if iszero(delegatecall(gas(), target, buffer, size, 0, 0)) {
                returndatacopy(buffer, 0, returndatasize())
                revert(buffer, returndatasize())
            }
        }
    }

    function _onlyFactory() private view {
        require(msg.sender == address(Utils._getMainStorage().factory), UniPoolPairUnauthorized());
    }
}
