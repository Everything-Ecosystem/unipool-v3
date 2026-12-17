// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { WETH9 } from "@aave-v3/contracts/dependencies/weth/WETH9.sol";
import { ERC1967Utils } from "@openzeppelin-contracts-5/proxy/ERC1967/ERC1967Utils.sol";
import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC20Permit } from "@openzeppelin-contracts-5/token/ERC20/extensions/IERC20Permit.sol";
import { Initializable } from "@openzeppelin-contracts-upgradeable-5/proxy/utils/Initializable.sol";
import { UUPSUpgradeable } from "@openzeppelin-contracts-upgradeable-5/proxy/utils/UUPSUpgradeable.sol";
import { IWETH9 } from "@uniswap/v4-periphery/src/interfaces/external/IWETH9.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

import { UniPoolLPToken } from "../../src/UniPoolLPToken.sol";
import { UniPoolQuoter } from "../../src/UniPoolQuoter.sol";
import { Commands } from "../../src/UniPoolRouter/Commands.sol";
import { UniPoolRouter } from "../../src/UniPoolRouter/UniPoolRouter.sol";
import { UniPoolSupplyToken } from "../../src/UniPoolSupplyToken.sol";
import { IMorpho } from "../../src/interfaces/IMorpho.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolLPToken } from "../../src/interfaces/IUniPoolLPToken.sol";
import { IUniPoolLiquidityPositionManager } from "../../src/interfaces/IUniPoolLiquidityPositionManager.sol";
import { IUniPoolModule } from "../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { deployUniPoolLPToken, deployUniPoolSupplyToken } from "../utils/DeployArtifact.sol";
import { lpOf } from "../utils/LPToken.sol";
import { deployUniPoolLiquidityPositionManager } from "../utils/LiquidityPositionManagerProxy.sol";
import { deployQuoter, deployUniPoolQuoter } from "../utils/QuoterProxy.sol";
import { deployRouter, deployUniPoolRouter } from "../utils/RouterProxy.sol";
import { UniPoolLiquidityPositionManagerFixture } from "./UniPoolLiquidityPositionManagerFixture.t.sol";
import { MockAggregator, MockMorpho } from "./UniPoolRouter/utils/Mocks.sol";

contract UniPoolPeripheryLiveStateImplementationSwapTest is UniPoolLiquidityPositionManagerFixture {
    uint256 internal constant SUPPLIED = 50_000e18;
    uint128 internal constant ROUTED = 1000e18;

    address internal lender = makeAddr("lender");
    address internal spender = makeAddr("spender");
    address internal dave = makeAddr("dave");
    address internal trader = makeAddr("trader");

    WETH9 internal weth;
    UniPoolRouter internal router;
    UniPoolQuoter internal quoter;
    UniPoolSupplyToken internal supply0;
    UniPoolSupplyToken internal supply1;
    IERC20 internal lpToken;

    uint256 internal tokenA;
    uint256 internal tokenB;
    int24 internal bidTick;
    int24 internal askTick;

    struct ExitOutcome {
        uint256 closed0;
        uint256 closed1;
        uint256 unwrapped;
        uint256 redeemed0;
        uint256 withdrawnShares1;
        uint256 movedShares;
        uint256 lpBurned0;
        uint256 lpBurned1;
        uint256 routedOut;
        uint256 nextTokenId;
    }

    function setUp() public override {
        super.setUp();
        weth = new WETH9();
        router = deployRouter(
            address(this),
            address(factory),
            address(permit2),
            address(weth),
            address(new MockAggregator()),
            address(new MockMorpho()),
            address(new MockAggregator())
        );
        router.setKyber(address(new MockAggregator()));
        quoter = deployQuoter(address(this), address(factory));
        (address s0, address s1) = _views().getSupplyTokens();
        (supply0, supply1) = (UniPoolSupplyToken(s0), UniPoolSupplyToken(s1));
        lpToken = lpOf(address(pair));
        _openEveryPeripheryPosition();
    }

    function _openEveryPeripheryPosition() internal {
        int24 st = _spotTick();
        (bidTick, askTick) = (st - 2, st + 3);
        IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits =
            new IUniPoolLiquidityPositionManager.LegDeposit[](2);
        deposits[0] = _leg(bidTick, BID, 0);
        deposits[1] = _leg(askTick, 0, ASK);
        tokenA = _mintNft(alice, deposits);
        tokenB = _mintNft(bob, _one(bidTick, ASK, 0));
        _fill(true, bidTick, 3000e18);
        vm.prank(alice);
        manager.approve(carol, tokenA);
        vm.prank(bob);
        manager.setApprovalForAll(carol, true);

        token0.mint(lender, SUPPLIED);
        token1.mint(lender, SUPPLIED);
        vm.startPrank(lender);
        token0.approve(address(supply0), SUPPLIED);
        token1.approve(address(supply1), SUPPLIED);
        supply0.deposit(SUPPLIED, lender);
        supply1.deposit(SUPPLIED, lender);
        supply0.approve(spender, SUPPLIED / 4);
        IERC20(address(supply1)).transfer(dave, SUPPLIED / 5);
        vm.stopPrank();

        vm.startPrank(lp);
        lpToken.approve(spender, 1000e18);
        lpToken.transfer(dave, 2000e18);
        vm.stopPrank();

        _openToken1Loan(borrower, 30_000e18, 20);
        vm.warp(vm.getBlockTimestamp() + 3 days);
        pair.updateState();

        token0.mint(trader, 10 * uint256(ROUTED));
        vm.prank(trader);
        token0.approve(address(router), type(uint256).max);
    }

    function _implementation(address proxy) internal view returns (address implementation_) {
        implementation_ = address(uint160(uint256(vm.load(proxy, ERC1967Utils.IMPLEMENTATION_SLOT))));
    }

    function _swapRouter() internal returns (address next_) {
        next_ = address(deployUniPoolRouter(IUniPoolFactory(address(factory)), permit2, IWETH9(address(weth))));
        UUPSUpgradeable(address(router)).upgradeToAndCall(next_, "");
    }

    function _swapQuoter() internal returns (address next_) {
        next_ = address(deployUniPoolQuoter());
        UUPSUpgradeable(address(quoter)).upgradeToAndCall(next_, "");
    }

    function _swapManager() internal returns (address next_) {
        next_ = address(deployUniPoolLiquidityPositionManager());
        UUPSUpgradeable(address(manager)).upgradeToAndCall(next_, "");
    }

    function _swapLpTokenBeacon() internal returns (address next_) {
        next_ = address(deployUniPoolLPToken());
        UpgradeableBeacon(factory.getLPTokenBeacon()).upgradeTo(next_);
    }

    function _swapSupplyTokenBeacon() internal returns (address next_) {
        next_ = address(deployUniPoolSupplyToken());
        UpgradeableBeacon(factory.getSupplyTokenBeacon()).upgradeTo(next_);
    }

    function _swapEveryPeripheryImplementation() internal {
        _swapRouter();
        _swapQuoter();
        _swapManager();
        _swapLpTokenBeacon();
        _swapSupplyTokenBeacon();
    }

    function peripheryDigest() public view returns (bytes32 digest_) {
        digest_ = keccak256(
            abi.encode(
                _managerDigest(),
                _supplyDigest(supply0),
                _supplyDigest(supply1),
                _lpDigest(),
                _routerDigest(),
                _quoterDigest(),
                _pairDigest()
            )
        );
    }

    function _managerDigest() internal view returns (bytes32 digest_) {
        bytes32 wiring = keccak256(
            abi.encode(
                manager.owner(),
                manager.pendingOwner(),
                manager.getFactory(),
                manager.getPermit2(),
                manager.name(),
                manager.symbol(),
                manager.tokenURI(tokenA)
            )
        );
        bytes32 holders = keccak256(
            abi.encode(
                manager.balanceOf(alice),
                manager.balanceOf(bob),
                manager.ownerOf(tokenA),
                manager.ownerOf(tokenB),
                manager.getApproved(tokenA),
                manager.getApproved(tokenB),
                manager.isApprovedForAll(bob, carol),
                manager.isApprovedForAll(alice, carol)
            )
        );
        digest_ = keccak256(abi.encode(wiring, holders, _legsDigest(tokenA), _legsDigest(tokenB), _ticksDigest()));
    }

    function _legsDigest(uint256 tokenId) internal view returns (bytes32 digest_) {
        (address boundPair, IUniPoolLiquidityPositionManager.LegView[] memory legs) = manager.getPosition(tokenId);
        (uint256 amount0, uint256 amount1) = manager.positionAmounts(tokenId);
        digest_ = keccak256(abi.encode(boundPair, legs, amount0, amount1));
    }

    function _ticksDigest() internal view returns (bytes32 digest_) {
        (uint128 bidShares, uint64 bidGeneration) = manager.getTickShares(address(pair), bidTick);
        (uint128 askShares, uint64 askGeneration) = manager.getTickShares(address(pair), askTick);
        digest_ = keccak256(abi.encode(bidShares, bidGeneration, askShares, askGeneration));
    }

    function _supplyDigest(UniPoolSupplyToken supply) internal view returns (bytes32 digest_) {
        bytes32 face = keccak256(
            abi.encode(
                supply.name(),
                supply.symbol(),
                supply.decimals(),
                supply.asset(),
                supply.getPair(),
                supply.getIsToken0(),
                supply.DOMAIN_SEPARATOR(),
                supply.nonces(lender)
            )
        );
        bytes32 books = keccak256(
            abi.encode(
                supply.totalSupply(),
                supply.totalAssets(),
                supply.pricePerShare(),
                supply.balanceOf(lender),
                supply.balanceOf(dave),
                supply.allowance(lender, spender)
            )
        );
        bytes32 quotes = keccak256(
            abi.encode(
                supply.maxDeposit(lender), supply.maxMint(lender), supply.maxWithdraw(lender), supply.maxRedeem(lender)
            )
        );
        digest_ = keccak256(abi.encode(face, books, quotes));
    }

    function _lpDigest() internal view returns (bytes32 digest_) {
        digest_ = keccak256(
            abi.encode(
                IUniPoolLPToken(address(lpToken)).getPair(),
                UniPoolLPToken(address(lpToken)).name(),
                UniPoolLPToken(address(lpToken)).symbol(),
                IERC20Permit(address(lpToken)).DOMAIN_SEPARATOR(),
                lpToken.totalSupply(),
                lpToken.balanceOf(lp),
                lpToken.balanceOf(dave),
                lpToken.allowance(lp, spender)
            )
        );
    }

    function _routerDigest() internal view returns (bytes32 digest_) {
        digest_ = keccak256(
            abi.encode(
                router.owner(),
                router.pendingOwner(),
                router.getFactory(),
                router.getPermit2(),
                router.getWeth9(),
                router.getEnso(),
                router.getMorpho(),
                router.getNordstern(),
                router.getKyber()
            )
        );
    }

    function _quoterDigest() internal view returns (bytes32 digest_) {
        (uint128 out0,,,) = quoter.quoteAmountOut(address(pair), address(token0), ROUTED);
        (uint128 out1,,,) = quoter.quoteAmountOut(address(pair), address(token1), ROUTED);
        (uint128 in0,) = quoter.quoteAmountIn(address(pair), address(token0), ROUTED / 4);
        digest_ = keccak256(abi.encode(quoter.owner(), quoter.getFactory(), out0, out1, in0));
    }

    function _pairDigest() internal view returns (bytes32 digest_) {
        digest_ = keccak256(
            abi.encode(
                pair.ledger0(),
                pair.ledger1(),
                token0.balanceOf(address(pair)),
                token1.balanceOf(address(pair)),
                _views().getLPSupply()
            )
        );
    }

    function _exitEverything() internal returns (ExitOutcome memory o_) {
        _exitThroughTheManager(o_);
        _exitThroughTheSupplyTokens(o_);
        _exitThroughTheLpToken(o_);
        _swapThroughTheRouter(o_);
        o_.nextTokenId = _mintNft(carol, _one(bidTick - 1, BID, 0));
    }

    function _exitThroughTheManager(ExitOutcome memory o) internal {
        IUniPoolLiquidityPositionManager.LegClose[] memory both = new IUniPoolLiquidityPositionManager.LegClose[](2);
        both[0] = IUniPoolLiquidityPositionManager.LegClose({ tick: bidTick, fractionWad: WAD });
        both[1] = IUniPoolLiquidityPositionManager.LegClose({ tick: askTick, fractionWad: WAD });
        (uint256 owed0, uint256 owed1) = manager.previewClose(tokenA, both);
        vm.prank(carol);
        (o.closed0, o.closed1) = manager.close(tokenA, both, alice, vm.getBlockTimestamp());
        assertEq(o.closed0, owed0, "the approved close paid other token0 than its preview");
        assertEq(o.closed1, owed1, "the approved close paid other token1 than its preview");
        vm.prank(alice);
        manager.burn(tokenA);

        uint128 legB = _legOf(tokenB, bidTick).shares;
        vm.prank(carol);
        manager.unwrap(tokenB, _moves(bidTick, legB), carol);
        o.unwrapped = _liveShares(carol, bidTick);
        assertEq(o.unwrapped, legB, "the operator unwrap moved other than the leg");
        vm.prank(bob);
        manager.burn(tokenB);
    }

    function _exitThroughTheSupplyTokens(ExitOutcome memory o) internal {
        vm.prank(spender);
        IERC20(address(supply0)).transferFrom(lender, dave, SUPPLIED / 4);
        o.movedShares = supply0.balanceOf(dave);
        uint256 maxRedeem = supply0.maxRedeem(lender);
        vm.prank(lender);
        o.redeemed0 = supply0.redeem(maxRedeem, lender, lender);
        uint256 maxWithdraw = supply1.maxWithdraw(dave);
        vm.prank(dave);
        o.withdrawnShares1 = supply1.withdraw(maxWithdraw, dave, dave);
    }

    function _exitThroughTheLpToken(ExitOutcome memory o) internal {
        vm.prank(spender);
        lpToken.transferFrom(lp, spender, 1000e18);
        uint256 before0 = token0.balanceOf(spender);
        uint256 before1 = token1.balanceOf(spender);
        vm.prank(spender);
        pair.burn(1000e18, spender);
        (o.lpBurned0, o.lpBurned1) = (token0.balanceOf(spender) - before0, token1.balanceOf(spender) - before1);
    }

    function _swapThroughTheRouter(ExitOutcome memory o) internal {
        (uint128 quoted,,,) = quoter.simulateAmountOut(address(pair), address(token0), ROUTED);
        address[] memory path = new address[](3);
        (path[0], path[1], path[2]) = (address(token0), address(pair), address(token1));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(ROUTED, uint128(1), path, trader, IUniPoolModule.PaymentType.TransferFrom);
        uint256 traderBefore = token1.balanceOf(trader);
        vm.prank(trader);
        router.execute(abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN))), inputs);
        o.routedOut = token1.balanceOf(trader) - traderBefore;
        assertEq(o.routedOut, quoted, "the routed swap delivered other than the quote");
    }

    function test_swapPeripheryImplementations_oneByOneUnderLivePositions_everyViewReadsTheSame() public {
        bytes32 state = peripheryDigest();
        address previousRouter = _implementation(address(router));
        address previousQuoter = _implementation(address(quoter));
        address previousManager = _implementation(address(manager));
        address previousLp = UpgradeableBeacon(factory.getLPTokenBeacon()).implementation();
        address previousSupply = UpgradeableBeacon(factory.getSupplyTokenBeacon()).implementation();

        address next = _swapRouter();
        assertTrue(next != previousRouter && _implementation(address(router)) == next, "the router did not move");
        assertEq(peripheryDigest(), state, "a new router implementation reads the periphery differently");
        next = _swapQuoter();
        assertTrue(next != previousQuoter && _implementation(address(quoter)) == next, "the quoter did not move");
        assertEq(peripheryDigest(), state, "a new quoter implementation reads the periphery differently");
        next = _swapManager();
        assertTrue(next != previousManager && _implementation(address(manager)) == next, "the manager did not move");
        assertEq(peripheryDigest(), state, "a new manager implementation reads the periphery differently");
        next = _swapLpTokenBeacon();
        assertTrue(
            next != previousLp && UpgradeableBeacon(factory.getLPTokenBeacon()).implementation() == next,
            "the LP token beacon did not move"
        );
        assertEq(peripheryDigest(), state, "a new LP token implementation reads the periphery differently");
        next = _swapSupplyTokenBeacon();
        assertTrue(
            next != previousSupply && UpgradeableBeacon(factory.getSupplyTokenBeacon()).implementation() == next,
            "the supply token beacon did not move"
        );
        assertEq(peripheryDigest(), state, "a new supply token implementation reads the periphery differently");
    }

    function test_swapPeripheryImplementations_underLivePositions_everyExitPaysWhatItPaidBefore() public {
        uint256 snap = vm.snapshotState();
        ExitOutcome memory before = _exitEverything();
        vm.revertToState(snap);

        _swapEveryPeripheryImplementation();
        ExitOutcome memory afterSwap = _exitEverything();

        assertEq(keccak256(abi.encode(afterSwap)), keccak256(abi.encode(before)), "an exit paid differently");
        assertGt(before.closed0, 0, "the close paid no token0");
        assertGt(before.closed1, 0, "the close paid no token1");
        assertGt(before.redeemed0, 0, "the redeem paid nothing");
        assertGt(before.withdrawnShares1, 0, "the withdraw burned nothing");
        assertGt(before.lpBurned0 + before.lpBurned1, 0, "the LP burn paid nothing");
        assertGt(before.routedOut, 0, "the routed swap delivered nothing");
        assertEq(supply0.balanceOf(dave), SUPPLIED / 4, "the supply moved through the allowance");
        assertEq(supply0.allowance(lender, spender), 0, "the allowance was not spent");
        _okManager("after the periphery exits");
    }

    function test_swapPeripheryImplementations_underLivePositions_everyInitializerStaysLocked() public {
        _swapEveryPeripheryImplementation();

        vm.expectRevert(Initializable.InvalidInitialization.selector);
        router.initialize(address(this), address(0), IMorpho(address(0)), address(0));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        quoter.initialize(address(this), IUniPoolFactory(address(factory)));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        manager.initialize(address(this), IUniPoolFactory(address(factory)), IAllowanceTransfer(address(permit2)));
        vm.prank(address(factory));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        supply0.initialize(IUniPoolPair(address(pair)), false);
        vm.prank(address(factory));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        IUniPoolLPToken(address(lpToken)).initialize(IUniPoolPair(address(pair)));
    }

    function test_swapPeripheryImplementationsTwice_theStateNeverMoves() public {
        bytes32 state = peripheryDigest();

        _swapEveryPeripheryImplementation();
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        _swapEveryPeripheryImplementation();

        vm.warp(vm.getBlockTimestamp() - 1 hours);
        assertEq(peripheryDigest(), state, "two rounds of swaps moved the periphery's state");
    }
}
