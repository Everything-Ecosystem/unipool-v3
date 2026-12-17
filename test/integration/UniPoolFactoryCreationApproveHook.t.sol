// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ERC20 } from "@openzeppelin-contracts-5/token/ERC20/ERC20.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { lpOf } from "../utils/LPToken.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

contract ApproveHookToken is ERC20 {
    error ApproveHookRefused();

    enum Mode {
        OFF,
        MINT,
        REFUSE
    }

    Mode public mode;
    uint256 public hookCalls;
    uint256 public factoryHeldThis;
    uint256 public factoryHeldOther;
    address internal _factory;
    IERC20 internal _other;
    address internal _recipient;
    uint128 internal _amountThis;
    uint128 internal _amountOther;
    bool internal _isToken0;

    constructor() ERC20("Approve Hook Token", "AHOOK") { }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function refuse(address factory) external {
        _factory = factory;
        mode = Mode.REFUSE;
    }

    function arm(
        address factory,
        IERC20 other,
        address recipient,
        uint128 amountThis,
        uint128 amountOther,
        bool isToken0
    ) external {
        _factory = factory;
        _other = other;
        _recipient = recipient;
        _amountThis = amountThis;
        _amountOther = amountOther;
        _isToken0 = isToken0;
        mode = Mode.MINT;
    }

    function approve(address spender, uint256 value) public override returns (bool ok_) {
        Mode current = mode;
        if (current != Mode.OFF && msg.sender == _factory) {
            require(current != Mode.REFUSE, ApproveHookRefused());
            mode = Mode.OFF;
            factoryHeldThis = balanceOf(_factory);
            factoryHeldOther = _other.balanceOf(_factory);
            _mintGenesis(IUniPoolPair(spender));
        }
        ok_ = super.approve(spender, value);
    }

    function _mintGenesis(IUniPoolPair pair) private {
        _approve(address(this), address(pair), _amountThis);
        _other.approve(address(pair), _amountOther);
        (uint128 amount0, uint128 amount1) = _isToken0 ? (_amountThis, _amountOther) : (_amountOther, _amountThis);
        pair.mint(amount0, amount1, _recipient, "");
        ++hookCalls;
    }
}

contract UniPoolFactoryCreationApproveHookTest is UniPoolPairFillFixture {
    uint128 internal constant GENESIS_HOOK = 2_000_000e18;
    uint128 internal constant GENESIS_PLAIN = 1_000_000e18;

    address internal hookRecipient = address(0x400D);

    ApproveHookToken internal hook;
    MockERC20 internal plain;

    function setUp() public override {
        super.setUp();
        hook = new ApproveHookToken();
        plain = new MockERC20("Plain", "PLN");
        hook.approve(address(factory), type(uint256).max);
        plain.approve(address(factory), type(uint256).max);
        hook.mint(owner, GENESIS_HOOK);
        plain.mint(owner, GENESIS_PLAIN);
    }

    function _arm(uint128 amountHook, uint128 amountPlain, bool hookIsToken0) internal {
        hook.mint(address(hook), amountHook);
        plain.mint(address(hook), amountPlain);
        hook.arm(address(factory), IERC20(address(plain)), hookRecipient, amountHook, amountPlain, hookIsToken0);
    }

    function _create(bool hookIsToken0) internal returns (IUniPoolPair created_, uint256 lpAmount_) {
        (address tokenA, address tokenB) =
            hookIsToken0 ? (address(hook), address(plain)) : (address(plain), address(hook));
        (uint128 amountA, uint128 amountB) =
            hookIsToken0 ? (GENESIS_HOOK, GENESIS_PLAIN) : (GENESIS_PLAIN, GENESIS_HOOK);
        (created_, lpAmount_) = factory.createPairWithConfig(
            tokenA, tokenB, OnePercentGrid.TIER, amountA, amountB, lp, defaultPairCreationConfig()
        );
    }

    function _assertTheApproveHookMintedGenesisAndTheCreatorMintedInProportion(bool hookIsToken0) internal {
        _arm(GENESIS_HOOK, GENESIS_PLAIN, hookIsToken0);

        (IUniPoolPair created, uint256 creatorLp) = _create(hookIsToken0);

        assertEq(hook.hookCalls(), 1, "the approve hook minted once");
        assertEq(hook.factoryHeldThis(), GENESIS_HOOK, "the factory had pulled the hook token before approving it");
        assertEq(hook.factoryHeldOther(), GENESIS_PLAIN, "and the plain token too");
        uint256 hookLp = lpOf(address(created)).balanceOf(hookRecipient);
        uint256 locked = created.getLockedLiquidity();
        assertGt(hookLp, 0, "the hook's mint was the genesis");
        assertEq(lpOf(address(created)).balanceOf(address(0xdead)), locked, "the hook's genesis paid the lock");
        assertEq(creatorLp, hookLp + locked, "the creator's mint doubles the supply the genesis left");
        assertEq(lpOf(address(created)).balanceOf(lp), creatorLp, "the creator's LP goes to its recipient");
        assertEq(created.getLPSupply(), 2 * creatorLp, "the LP supply");
        (uint256 reserve0, uint256 reserve1) = created.getReserves();
        assertEq(reserve0, 2 * uint256(hookIsToken0 ? GENESIS_HOOK : GENESIS_PLAIN), "token0 reserve");
        assertEq(reserve1, 2 * uint256(hookIsToken0 ? GENESIS_PLAIN : GENESIS_HOOK), "token1 reserve");
        assertEq(hook.allowance(address(factory), address(created)), 0, "the pair spent the factory's hook allowance");
        assertEq(plain.allowance(address(factory), address(created)), 0, "and its plain allowance");
        assertEq(hook.balanceOf(address(factory)), 0, "the factory keeps no hook token");
        assertEq(plain.balanceOf(address(factory)), 0, "the factory keeps no plain token");
        assertEq(created.getPausedMask(), PairConstants.PAUSE_ALL, "the pair ends its creation paused");
        assertTrue(factory.isPair(address(created)), "registered");
    }

    function test_createPairWithConfig_aToken0ApproveHookThatMintsGenesisAtTheSameRatio_leavesTheCreatorAProportionalMint()
        public
    {
        _assertTheApproveHookMintedGenesisAndTheCreatorMintedInProportion(true);
    }

    function test_createPairWithConfig_aToken1ApproveHookThatMintsGenesisAtTheSameRatio_leavesTheCreatorAProportionalMint()
        public
    {
        _assertTheApproveHookMintedGenesisAndTheCreatorMintedInProportion(false);
    }

    function test_createPairWithConfig_anApproveHookGenesisAtAnotherRatio_revertsTheWholeCreation() public {
        _arm(GENESIS_HOOK, GENESIS_PLAIN / 2, false);
        uint256 pairsBefore = factory.getAllPairsLength();

        vm.expectRevert(IUniPoolPairCore.UniPoolPairMintNotProportional.selector);
        _create(false);

        assertEq(factory.getPairCount(address(plain), address(hook)), 0, "no generation is counted");
        assertEq(factory.getAllPairsLength(), pairsBefore, "nothing is registered");
        assertEq(hook.balanceOf(owner), GENESIS_HOOK, "the creator keeps its hook-token amount");
        assertEq(plain.balanceOf(owner), GENESIS_PLAIN, "the creator keeps its plain-token amount");
        assertEq(hook.hookCalls(), 0, "the hook's mint is rolled back");
        assertEq(uint256(hook.mode()), uint256(ApproveHookToken.Mode.MINT), "and it stays armed");
    }

    function test_createPairWithConfig_aRevertingApproveHook_blocksTheCreationEvenThroughTheAllowanceReset() public {
        hook.refuse(address(factory));
        uint256 pairsBefore = factory.getAllPairsLength();

        vm.expectRevert(ApproveHookToken.ApproveHookRefused.selector);
        _create(true);
        vm.expectRevert(ApproveHookToken.ApproveHookRefused.selector);
        _create(false);

        assertEq(factory.getPairCount(address(hook), address(plain)), 0, "no generation is counted");
        assertEq(factory.getAllPairsLength(), pairsBefore, "nothing is registered");
        assertEq(hook.balanceOf(owner), GENESIS_HOOK, "the creator keeps its hook-token amount");
    }
}
