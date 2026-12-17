// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ERC20 } from "@openzeppelin-contracts-5/token/ERC20/ERC20.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { InitPairParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../src/interfaces/ICapacityModel.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolLPToken } from "../../src/interfaces/IUniPoolLPToken.sol";
import { IUniPoolMintCallback } from "../../src/interfaces/IUniPoolMintCallback.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { deployBeaconProxy } from "../utils/DeployArtifact.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

struct PairReading {
    uint256 reserve0;
    uint256 reserve1;
    uint256 lpSupply;
    uint256 lpPrice0;
    uint256 lpPrice1;
    uint256 basis0;
    uint256 basis1;
    uint256 priceScale;
    uint256 invariantD;
    uint256 virtualPrice;
    uint256 priceBuy;
    uint128 reserveShares0;
    uint128 reserveShares1;
    uint128 reserveDust0;
    uint128 reserveDust1;
    uint256 totalSupplyShares0;
    uint256 totalSupplyShares1;
}

struct SupplyReading {
    uint128 positionRaw;
    uint128 positionShares;
    uint256 positionValue;
    uint256 satelliteBalance;
    uint256 satelliteSupply;
    uint128 supplyBalance;
    uint256 totalSupplyShares;
}

function readPair(UniPoolPairFillHarness harness) view returns (PairReading memory r_) {
    IUniPoolPair pair = IUniPoolPair(address(harness));
    (r_.reserve0, r_.reserve1) = pair.getReserves();
    r_.lpSupply = IERC20(pair.getLPToken()).totalSupply();
    if (r_.lpSupply != 0) {
        r_.lpPrice0 = FixedPointMathLib.fullMulDiv(r_.reserve0, 1e18, r_.lpSupply);
        r_.lpPrice1 = FixedPointMathLib.fullMulDiv(r_.reserve1, 1e18, r_.lpSupply);
    }
    (r_.basis0, r_.basis1) = pair.getMintBasis();
    (,, r_.priceScale, r_.invariantD,,) = pair.getCurveParams();
    (,,,, r_.virtualPrice) = pair.getOracleState();
    (r_.priceBuy,) = pair.getPriceBand();
    Ledger memory l0 = harness.ledger0();
    Ledger memory l1 = harness.ledger1();
    (r_.reserveShares0, r_.reserveShares1) = (l0.reserveShares, l1.reserveShares);
    (r_.reserveDust0, r_.reserveDust1) = (l0.reserveDust, l1.reserveDust);
    (r_.totalSupplyShares0, r_.totalSupplyShares1) = (l0.totalSupplyShares, l1.totalSupplyShares);
}

function readSupply(UniPoolPairFillHarness harness, address supplier, bool isToken0)
    view
    returns (SupplyReading memory r_)
{
    IUniPoolPair pair = IUniPoolPair(address(harness));
    (r_.positionRaw, r_.positionShares, r_.positionValue) = pair.getSupplyPosition(supplier, isToken0);
    (address supply0, address supply1) = pair.getSupplyTokens();
    IERC20 satellite = IERC20(isToken0 ? supply0 : supply1);
    r_.satelliteBalance = satellite.balanceOf(supplier);
    r_.satelliteSupply = satellite.totalSupply();
    (,, r_.supplyBalance,,,) = pair.getSideLedger(isToken0);
    r_.totalSupplyShares = isToken0 ? harness.ledger0().totalSupplyShares : harness.ledger1().totalSupplyShares;
}

interface ITokenHook {
    function tokensToSend(address from, address to, uint256 amount) external;

    function tokensReceived(address from, address to, uint256 amount) external;
}

contract HookToken is ERC20 {
    mapping(address account => bool) public hooked;

    constructor() ERC20("Hook Token", "HOOK") { }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setHooked(address account, bool on) external {
        hooked[account] = on;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (hooked[from]) ITokenHook(from).tokensToSend(from, to, value);
        super._update(from, to, value);
        if (hooked[to]) ITokenHook(to).tokensReceived(from, to, value);
    }
}

contract MintCallbackReader is IUniPoolMintCallback {
    UniPoolPairFillHarness internal immutable PAIR;
    PairReading internal _beforePayment;
    PairReading internal _afterPayment;

    constructor(UniPoolPairFillHarness pair) {
        PAIR = pair;
    }

    function mint(uint128 amount0, uint128 amount1) external returns (uint256 lpAmount_) {
        lpAmount_ = PAIR.mint(amount0, amount1, address(this), "");
    }

    function uniPoolMintCallback(MintCallbackData calldata data) external {
        _beforePayment = readPair(PAIR);
        IERC20(data.token0).transfer(msg.sender, data.amount0);
        IERC20(data.token1).transfer(msg.sender, data.amount1);
        _afterPayment = readPair(PAIR);
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IUniPoolMintCallback).interfaceId || interfaceId == 0x01ffc9a7;
    }

    function readings() external view returns (PairReading memory beforePayment_, PairReading memory afterPayment_) {
        (beforePayment_, afterPayment_) = (_beforePayment, _afterPayment);
    }
}

contract HookedMinter is ITokenHook {
    UniPoolPairFillHarness internal immutable PAIR;
    PairReading internal _seen;
    uint256 public hookCalls;

    constructor(UniPoolPairFillHarness pair) {
        PAIR = pair;
        (IERC20 token0, IERC20 token1) = IUniPoolPair(address(pair)).getTokens();
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
    }

    function mint(uint128 amount0, uint128 amount1) external returns (uint256 lpAmount_) {
        lpAmount_ = PAIR.mint(amount0, amount1, address(this), "");
    }

    function tokensToSend(address, address, uint256) external {
        ++hookCalls;
        _seen = readPair(PAIR);
    }

    function tokensReceived(address, address, uint256) external { }

    function seen() external view returns (PairReading memory seen_) {
        seen_ = _seen;
    }
}

contract HookedPayoutReceiver is ITokenHook {
    UniPoolPairFillHarness internal immutable PAIR;
    PairReading internal _seen;
    uint256 public hookCalls;

    constructor(UniPoolPairFillHarness pair) {
        PAIR = pair;
    }

    function tokensToSend(address, address, uint256) external { }

    function tokensReceived(address, address, uint256) external {
        ++hookCalls;
        _seen = readPair(PAIR);
    }

    function seen() external view returns (PairReading memory seen_) {
        seen_ = _seen;
    }
}

contract HookedLender is ITokenHook {
    UniPoolPairFillHarness internal immutable PAIR;
    bool internal immutable IS_TOKEN0;
    SupplyReading internal _seen;
    uint256 public hookCalls;

    constructor(UniPoolPairFillHarness pair, IERC20 token, bool isToken0) {
        PAIR = pair;
        IS_TOKEN0 = isToken0;
        token.approve(address(pair), type(uint256).max);
    }

    function lendAssets(uint128 assets) external returns (uint128 shares_, uint128 amount_) {
        (shares_, amount_) = PAIR.lendAssets(IS_TOKEN0, assets, address(0));
    }

    function lendShares(uint128 shares) external returns (uint128 assets_, uint128 amount_) {
        (assets_, amount_) = PAIR.lendShares(IS_TOKEN0, shares, address(0));
    }

    function tokensToSend(address, address, uint256) external {
        ++hookCalls;
        _seen = readSupply(PAIR, address(this), IS_TOKEN0);
    }

    function tokensReceived(address, address, uint256) external { }

    function seen() external view returns (SupplyReading memory seen_) {
        seen_ = _seen;
    }
}

contract UniPoolPairExternalCallStateTest is UniPoolPairFillFixture {
    using FixedPointMathLib for uint256;

    HookToken internal hook;
    MockERC20 internal plain;
    UniPoolPairFillHarness internal hookPair;
    bool internal hookIsToken0;

    function setUp() public override {
        super.setUp();
        hook = new HookToken();
        plain = new MockERC20("Mock P", "MCKP");
        hook.mint(owner, 1_000_000e18);
        plain.mint(owner, 1_000_000e18);
        hook.approve(address(factory), type(uint256).max);
        plain.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(hook), address(plain), 10_000, 1_000_000e18, 1_000_000e18, lp);
        hookPair = UniPoolPairFillHarness(address(p));
        // the factory keeps the order it is given (token0 is the curve's numeraire, there is no address sort):
        // the hook token is token0, whatever the two addresses
        (IERC20 pairToken0,) = IUniPoolPair(address(p)).getTokens();
        hookIsToken0 = address(pairToken0) == address(hook);
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = p;
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
    }

    function test_mint_callbackReadsThePreMintPairOnAProportionalMint() public {
        _swapToken0Out(50_000e18);
        (uint128 amount0, uint128 amount1) = _proportionalDeposit(pair, 500_000e18);
        MintCallbackReader reader = new MintCallbackReader(pair);
        token0.mint(address(reader), amount0);
        token1.mint(address(reader), amount1);
        PairReading memory pre = readPair(pair);

        uint256 minted = reader.mint(amount0, amount1);

        (PairReading memory beforePayment, PairReading memory afterPayment) = reader.readings();
        _assertSameReading(beforePayment, pre);
        _assertSameReading(afterPayment, pre);
        PairReading memory post = readPair(pair);
        assertEq(post.lpSupply, pre.lpSupply + minted, "the LP supply grew by the minted amount");
        assertGt(post.reserve0, pre.reserve0, "the deposit was booked on token0");
        assertGt(post.reserve1, pre.reserve1, "the deposit was booked on token1");
        _assertNotShort(pair);
    }

    function test_mint_callbackReadsAnUnseededPairOnGenesis() public {
        UniPoolPairFillHarness fresh = _unseededPair();
        MintCallbackReader reader = new MintCallbackReader(fresh);
        token0.mint(address(reader), 2000e18);
        token1.mint(address(reader), 1000e18);
        PairReading memory pre = readPair(fresh);
        assertEq(pre.lpSupply, 0, "no LP before genesis");
        assertEq(pre.reserve0 + pre.reserve1, 0, "no reserves before genesis");

        uint256 minted = reader.mint(2000e18, 1000e18);

        (PairReading memory beforePayment, PairReading memory afterPayment) = reader.readings();
        _assertSameReading(beforePayment, pre);
        _assertSameReading(afterPayment, pre);
        PairReading memory post = readPair(fresh);
        assertEq(post.lpSupply, minted + IUniPoolPair(address(fresh)).getLockedLiquidity(), "genesis LP plus the lock");
        assertEq(post.reserve0, 2000e18, "genesis reserve0");
        assertEq(post.reserve1, 1000e18, "genesis reserve1");
        assertGt(post.priceScale, 0, "the peg is seeded after the payment");
        assertEq(post.virtualPrice, 1e18, "the virtual price starts at 1.0");
        _assertNotShort(fresh);
    }

    function testFuzz_mint_callbackReadsThePreMintPair(uint256 amount0) public {
        amount0 = bound(amount0, 1e9, 8_000_000e18);
        (uint128 deposit0, uint128 deposit1) = _proportionalDeposit(pair, uint128(amount0));
        MintCallbackReader reader = new MintCallbackReader(pair);
        token0.mint(address(reader), deposit0);
        token1.mint(address(reader), deposit1);
        PairReading memory pre = readPair(pair);

        uint256 minted = reader.mint(deposit0, deposit1);

        (PairReading memory beforePayment, PairReading memory afterPayment) = reader.readings();
        _assertSameReading(beforePayment, pre);
        _assertSameReading(afterPayment, pre);
        assertEq(readPair(pair).lpSupply, pre.lpSupply + minted, "the LP supply grew by the minted amount");
        _assertNotShort(pair);
    }

    function test_mint_transferFromHookReadsThePreMintPair() public {
        (uint128 amount0, uint128 amount1) = _proportionalDeposit(hookPair, 250_000e18);
        HookedMinter minter = new HookedMinter(hookPair);
        _fund(hookPair, address(minter), amount0, amount1);
        hook.setHooked(address(minter), true);
        PairReading memory pre = readPair(hookPair);

        uint256 minted = minter.mint(amount0, amount1);

        assertEq(minter.hookCalls(), 1, "the pull fired the payer hook once");
        _assertSameReading(minter.seen(), pre);
        PairReading memory post = readPair(hookPair);
        assertEq(post.lpSupply, pre.lpSupply + minted, "the LP supply grew by the minted amount");
        assertEq(IERC20(IUniPoolPair(address(hookPair)).getLPToken()).balanceOf(address(minter)), minted, "LP minted");
        _assertNotShort(hookPair);
    }

    function test_mint_emitsPaymentThenMintThenLpThenFeesThenHeartbeats() public {
        _swapToken0Out(50_000e18);
        (uint128 amount0, uint128 amount1) = _proportionalDeposit(pair, 100_000e18);
        token0.mint(maker, amount0);
        token1.mint(maker, amount1);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.mint(amount0, amount1, maker, "");
        vm.stopPrank();

        Vm.Log[] memory logs = vm.getRecordedLogs();
        address lpToken = IUniPoolPair(address(pair)).getLPToken();
        uint256 payment = _firstIndex(logs, address(token1), IERC20.Transfer.selector);
        uint256 mintEvent = _lastIndex(logs, address(pair), IUniPoolPairCore.Mint.selector);
        uint256 lpTransfer = _lastIndex(logs, lpToken, IERC20.Transfer.selector);
        uint256 fees = _lastIndex(logs, address(pair), IUniPoolPairCore.ProtocolFeesDistributed.selector);
        uint256 heartbeat = _lastIndex(logs, address(pair), IUniPoolPairCore.ReserveSync.selector);
        assertEq(address(uint160(uint256(logs[payment].topics[1]))), maker, "the first token Transfer is the payment");
        assertLt(payment, mintEvent, "the payment precedes Mint");
        assertLt(mintEvent, lpTransfer, "Mint precedes the LP Transfer");
        assertLt(lpTransfer, fees, "the LP Transfer precedes the fee payout");
        assertLt(fees, heartbeat, "the heartbeats close the op");
        _assertNotShort(pair);
    }

    function test_burn_payoutHookReadsThePostBurnLpSupply() public {
        _swapHookPair(10_000e18);
        HookedPayoutReceiver receiver = new HookedPayoutReceiver(hookPair);
        hook.setHooked(address(receiver), true);
        IERC20 lpToken = IERC20(IUniPoolPair(address(hookPair)).getLPToken());
        uint256 burned = lpToken.balanceOf(lp) / 4;
        uint256 supplyBefore = lpToken.totalSupply();

        vm.prank(lp);
        (uint128 out0, uint128 out1) = hookPair.burn(burned, address(receiver));

        assertEq(receiver.hookCalls(), 1, "the payout fired the recipient hook once");
        PairReading memory seen = receiver.seen();
        PairReading memory post = readPair(hookPair);
        assertEq(seen.lpSupply, supplyBefore - burned, "the LP was burned before the payout");
        _assertSameReading(seen, post);
        assertEq(IERC20(address(hook)).balanceOf(address(receiver)), hookIsToken0 ? out0 : out1, "hook side paid");
        assertEq(plain.balanceOf(address(receiver)), hookIsToken0 ? out1 : out0, "plain side paid");
        _assertNotShort(hookPair);
    }

    function test_burn_emitsBurnThenLpThenPayoutThenFeesThenHeartbeats() public {
        _swapToken0Out(50_000e18);
        uint256 burned = IERC20(IUniPoolPair(address(pair)).getLPToken()).balanceOf(lp) / 10;
        vm.recordLogs();
        vm.prank(lp);
        pair.burn(burned, taker);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 burnEvent = _lastIndex(logs, address(pair), IUniPoolPairCore.Burn.selector);
        uint256 lpTransfer = _lastIndex(logs, IUniPoolPair(address(pair)).getLPToken(), IERC20.Transfer.selector);
        uint256 payout = _firstIndex(logs, address(token0), IERC20.Transfer.selector);
        uint256 fees = _lastIndex(logs, address(pair), IUniPoolPairCore.ProtocolFeesDistributed.selector);
        uint256 heartbeat = _lastIndex(logs, address(pair), IUniPoolPairCore.ReserveSync.selector);
        assertEq(address(uint160(uint256(logs[payout].topics[2]))), taker, "the first token Transfer is the payout");
        assertLt(burnEvent, lpTransfer, "Burn precedes the LP Transfer");
        assertLt(lpTransfer, payout, "the LP burn precedes the payout");
        assertLt(payout, fees, "the payout precedes the fee payout");
        assertLt(fees, heartbeat, "the heartbeats close the op");
        _assertNotShort(pair);
    }

    function test_lendAssets_pullHookReadsNothingCredited() public {
        HookedLender lender = new HookedLender(hookPair, IERC20(address(hook)), hookIsToken0);
        hook.mint(address(lender), 10_000e18);
        hook.setHooked(address(lender), true);
        SupplyReading memory pre = readSupply(hookPair, address(lender), hookIsToken0);

        (uint128 shares, uint128 amount) = lender.lendAssets(10_000e18);

        assertEq(lender.hookCalls(), 1, "the pull fired the lender hook once");
        _assertSameSupply(lender.seen(), pre);
        SupplyReading memory post = readSupply(hookPair, address(lender), hookIsToken0);
        assertEq(post.positionShares, shares, "the position is credited after the pull");
        assertEq(post.positionRaw, amount, "the principal is booked after the pull");
        assertEq(post.satelliteBalance, shares, "the satellite balance follows the position");
        assertEq(post.supplyBalance, pre.supplyBalance + amount, "the budget occupancy follows the booking");
        assertEq(post.totalSupplyShares, pre.totalSupplyShares + shares, "the side shares follow the booking");
        _assertNotShort(hookPair);
    }

    function test_lendShares_pullHookReadsNothingCredited() public {
        HookedLender lender = new HookedLender(hookPair, IERC20(address(hook)), hookIsToken0);
        hook.mint(address(lender), 10_000e18);
        hook.setHooked(address(lender), true);
        SupplyReading memory pre = readSupply(hookPair, address(lender), hookIsToken0);

        (uint128 assets, uint128 amount) = lender.lendShares(5000e18);

        assertEq(lender.hookCalls(), 1, "the pull fired the lender hook once");
        _assertSameSupply(lender.seen(), pre);
        SupplyReading memory post = readSupply(hookPair, address(lender), hookIsToken0);
        assertEq(post.positionShares, 5000e18, "the position is credited after the pull");
        assertEq(post.positionRaw, amount, "the principal is booked after the pull");
        assertEq(IERC20(address(hook)).balanceOf(address(lender)), 10_000e18 - assets, "the price was pulled");
        _assertNotShort(hookPair);
    }

    function _proportionalDeposit(UniPoolPairFillHarness target, uint128 amount0)
        internal
        view
        returns (uint128 amount0_, uint128 amount1_)
    {
        (uint256 basis0, uint256 basis1) = IUniPoolPair(address(target)).previewMintBasis();
        amount0_ = amount0;
        amount1_ = uint128(uint256(amount0).fullMulDiv(basis1, basis0));
    }

    function _fund(UniPoolPairFillHarness target, address to, uint128 amount0, uint128 amount1) internal {
        (IERC20 t0, IERC20 t1) = IUniPoolPair(address(target)).getTokens();
        _mintTo(t0, to, amount0);
        _mintTo(t1, to, amount1);
    }

    function _mintTo(IERC20 token, address to, uint256 amount) internal {
        if (address(token) == address(hook)) hook.mint(to, amount);
        else MockERC20(address(token)).mint(to, amount);
    }

    function _swapHookPair(uint128 amountIn) internal {
        plain.mint(taker, amountIn);
        vm.startPrank(taker);
        plain.approve(address(hookPair), type(uint256).max);
        hookPair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: hookIsToken0, to: taker, callBackData: "" })
        );
        vm.stopPrank();
    }

    function _unseededPair() internal returns (UniPoolPairFillHarness pair_) {
        InitPairParams memory params = InitPairParams({
            token0: IERC20(address(token0)),
            token1: IERC20(address(token1)),
            factory: IUniPoolFactory(address(this)),
            capacityModel: ICapacityModel(factory.getCapacityModel()),
            feeCollector: feeCollector,
            config: defaultPairCreationConfig(),
            tier: 10_000
        });
        pair_ = UniPoolPairFillHarness(
            address(deployBeaconProxy(factory.getPairBeacon(), abi.encodeCall(IUniPoolPairCore.initialize, (params))))
        );
        address lpToken = address(
            deployBeaconProxy(
                factory.getLPTokenBeacon(), abi.encodeCall(IUniPoolLPToken.initialize, (IUniPoolPair(address(pair_))))
            )
        );
        pair_.setLPToken(lpToken);
    }

    function _firstIndex(Vm.Log[] memory logs, address emitter, bytes32 topic0) internal pure returns (uint256 i_) {
        for (; i_ < logs.length; ++i_) {
            if (logs[i_].emitter == emitter && logs[i_].topics[0] == topic0) return i_;
        }
        revert("log not found");
    }

    function _lastIndex(Vm.Log[] memory logs, address emitter, bytes32 topic0) internal pure returns (uint256 i_) {
        for (uint256 i = logs.length; i > 0; --i) {
            if (logs[i - 1].emitter == emitter && logs[i - 1].topics[0] == topic0) return i - 1;
        }
        revert("log not found");
    }

    function _assertSameReading(PairReading memory seen, PairReading memory expected) internal pure {
        assertEq(seen.reserve0, expected.reserve0, "reserve0");
        assertEq(seen.reserve1, expected.reserve1, "reserve1");
        assertEq(seen.lpSupply, expected.lpSupply, "LP supply");
        assertEq(seen.lpPrice0, expected.lpPrice0, "LP price in token0");
        assertEq(seen.lpPrice1, expected.lpPrice1, "LP price in token1");
        assertEq(seen.basis0, expected.basis0, "mint basis0");
        assertEq(seen.basis1, expected.basis1, "mint basis1");
        assertEq(seen.priceScale, expected.priceScale, "price scale");
        assertEq(seen.invariantD, expected.invariantD, "invariant");
        assertEq(seen.virtualPrice, expected.virtualPrice, "virtual price");
        assertEq(seen.priceBuy, expected.priceBuy, "band anchor");
        assertEq(seen.reserveShares0, expected.reserveShares0, "reserveShares0");
        assertEq(seen.reserveShares1, expected.reserveShares1, "reserveShares1");
        assertEq(seen.reserveDust0, expected.reserveDust0, "reserveDust0");
        assertEq(seen.reserveDust1, expected.reserveDust1, "reserveDust1");
        assertEq(seen.totalSupplyShares0, expected.totalSupplyShares0, "totalSupplyShares0");
        assertEq(seen.totalSupplyShares1, expected.totalSupplyShares1, "totalSupplyShares1");
    }

    function _assertSameSupply(SupplyReading memory seen, SupplyReading memory expected) internal pure {
        assertEq(seen.positionRaw, expected.positionRaw, "position principal");
        assertEq(seen.positionShares, expected.positionShares, "position shares");
        assertEq(seen.positionValue, expected.positionValue, "position value");
        assertEq(seen.satelliteBalance, expected.satelliteBalance, "satellite balance");
        assertEq(seen.satelliteSupply, expected.satelliteSupply, "satellite supply");
        assertEq(seen.supplyBalance, expected.supplyBalance, "budget occupancy");
        assertEq(seen.totalSupplyShares, expected.totalSupplyShares, "side supply shares");
    }

    function _assertNotShort(UniPoolPairFillHarness target) internal view {
        IUniPoolPair p = IUniPoolPair(address(target));
        (IERC20 t0, IERC20 t1) = p.getTokens();
        (uint256 reserve0, uint256 reserve1) = p.getReserves();
        assertGe(t0.balanceOf(address(target)), reserve0, "token0 not short");
        assertGe(t1.balanceOf(address(target)), reserve1, "token1 not short");
    }
}
