// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ERC20 } from "@openzeppelin-contracts-5/token/ERC20/ERC20.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { lpOf } from "../utils/LPToken.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

contract GenesisHookToken is ERC20 {
    error GenesisHookRefused();

    enum Mode {
        OFF,
        MINT,
        REFUSE
    }

    Mode public mode;
    uint256 public hookCalls;
    IUniPoolFactory internal _factory;
    IERC20 internal _other;
    address internal _recipient;
    uint128 internal _amountThis;
    uint128 internal _amountOther;
    bool internal _isToken0;

    constructor() ERC20("Genesis Hook Token", "GHOOK") { }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function refuse(IUniPoolFactory factory) external {
        _factory = factory;
        mode = Mode.REFUSE;
    }

    function arm(
        IUniPoolFactory factory,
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

    function transferFrom(address from, address to, uint256 value) public override returns (bool ok_) {
        Mode current = mode;
        if (current != Mode.OFF && to == address(_factory)) {
            mode = Mode.OFF;
            require(current != Mode.REFUSE, GenesisHookRefused());
            _mintGenesis();
        }
        ok_ = super.transferFrom(from, to, value);
    }

    function _mintGenesis() private {
        (address tokenX, address tokenY) =
            _isToken0 ? (address(this), address(_other)) : (address(_other), address(this));
        uint256 generations = _factory.getPairCount(tokenX, tokenY);
        IUniPoolPair pair = IUniPoolPair(_factory.getPairBySalt(tokenX, tokenY, generations - 1));
        _approve(address(this), address(pair), _amountThis);
        _other.approve(address(pair), _amountOther);
        (uint128 amount0, uint128 amount1) = _isToken0 ? (_amountThis, _amountOther) : (_amountOther, _amountThis);
        pair.mint(amount0, amount1, _recipient, "");
        ++hookCalls;
    }
}

contract StrictAllowanceNoReturnToken {
    error StrictAllowanceOverwrite();

    string public name = "Strict No Return";
    string public symbol = "SNRT";
    uint8 public constant decimals = 6;
    uint256 public totalSupply;
    mapping(address account => uint256) public balanceOf;
    mapping(address owner => mapping(address spender => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        totalSupply += amount;
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external {
        require(amount == 0 || allowance[msg.sender][spender] == 0, StrictAllowanceOverwrite());
        allowance[msg.sender][spender] = amount;
    }

    function transfer(address to, uint256 amount) external {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
    }

    function transferFrom(address from, address to, uint256 amount) external {
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
    }
}

contract UniPoolFactoryCreationTokenBehavioursTest is UniPoolPairFillFixture {
    uint128 internal constant GENESIS_HOOK = 2_000_000e18;
    uint128 internal constant GENESIS_PLAIN = 1_000_000e18;
    uint128 internal constant GENESIS_STRICT = 1_000_000e6;

    address internal hookRecipient = address(0x400C);

    GenesisHookToken internal hook;
    MockERC20 internal plain;
    StrictAllowanceNoReturnToken internal strict;

    function setUp() public override {
        super.setUp();
        hook = new GenesisHookToken();
        plain = new MockERC20("Plain", "PLN");
        strict = new StrictAllowanceNoReturnToken();
        hook.approve(address(factory), type(uint256).max);
        plain.approve(address(factory), type(uint256).max);
    }

    function _fundCreator() internal {
        hook.mint(owner, GENESIS_HOOK);
        plain.mint(owner, GENESIS_PLAIN);
    }

    function _armHook(uint128 amountHook, uint128 amountPlain, bool hookIsToken0) internal {
        hook.mint(address(hook), amountHook);
        plain.mint(address(hook), amountPlain);
        hook.arm(
            IUniPoolFactory(address(factory)),
            IERC20(address(plain)),
            hookRecipient,
            amountHook,
            amountPlain,
            hookIsToken0
        );
    }

    function _createOnHook(bool hookIsToken0) internal returns (IUniPoolPair created_, uint256 lpAmount_) {
        (created_, lpAmount_) = hookIsToken0
            ? factory.createPairWithConfig(
                address(hook),
                address(plain),
                OnePercentGrid.TIER,
                GENESIS_HOOK,
                GENESIS_PLAIN,
                lp,
                defaultPairCreationConfig()
            )
            : factory.createPairWithConfig(
                address(plain),
                address(hook),
                OnePercentGrid.TIER,
                GENESIS_PLAIN,
                GENESIS_HOOK,
                lp,
                defaultPairCreationConfig()
            );
    }

    function _assertTheHookMintedGenesisAndTheCreatorMintedInProportion(bool hookIsToken0) internal {
        _fundCreator();
        _armHook(GENESIS_HOOK, GENESIS_PLAIN, hookIsToken0);

        (IUniPoolPair created, uint256 creatorLp) = _createOnHook(hookIsToken0);

        assertEq(hook.hookCalls(), 1, "the hook minted once");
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
        assertEq(created.getPausedMask(), PairConstants.PAUSE_ALL, "the pair ends its creation paused");
        assertTrue(factory.isPair(address(created)), "registered");
        assertEq(factory.getPairCount(address(hook), address(plain)), 1, "one generation");
        assertEq(hook.balanceOf(owner), 0, "the creator paid its hook-token amount");
        assertEq(plain.balanceOf(owner), 0, "the creator paid its plain-token amount");
    }

    function test_createPairWithConfig_aToken0HookThatMintsGenesisAtTheSameRatioLeavesTheCreatorAProportionalMint()
        public
    {
        _assertTheHookMintedGenesisAndTheCreatorMintedInProportion(true);
    }

    function test_createPairWithConfig_aToken1HookThatMintsGenesisAtTheSameRatioLeavesTheCreatorAProportionalMint()
        public
    {
        _assertTheHookMintedGenesisAndTheCreatorMintedInProportion(false);
    }

    function test_createPairWithConfig_aHookGenesisOfAnotherSizeAtTheSameRatioStillAdmitsTheCreator() public {
        _fundCreator();
        _armHook(GENESIS_HOOK / 4, GENESIS_PLAIN / 4, true);

        (IUniPoolPair created, uint256 creatorLp) = _createOnHook(true);

        uint256 genesisSupply = lpOf(address(created)).balanceOf(hookRecipient) + created.getLockedLiquidity();
        assertEq(creatorLp, 4 * genesisSupply, "four times the genesis deposit mints four times its supply");
        (,, uint256 priceScale,,,) = created.getCurveParams();
        assertEq(priceScale, uint256(GENESIS_HOOK) * 1e18 / GENESIS_PLAIN, "the peg is the shared ratio");
    }

    function test_createPairWithConfig_aHookGenesisAtAnotherRatioRevertsTheWholeCreation() public {
        _fundCreator();
        _armHook(GENESIS_HOOK, GENESIS_PLAIN / 2, true);
        uint256 pairsBefore = factory.getAllPairsLength();

        vm.expectRevert(IUniPoolPairCore.UniPoolPairMintNotProportional.selector);
        factory.createPairWithConfig(
            address(hook),
            address(plain),
            OnePercentGrid.TIER,
            GENESIS_HOOK,
            GENESIS_PLAIN,
            lp,
            defaultPairCreationConfig()
        );

        assertEq(factory.getPairCount(address(hook), address(plain)), 0, "no generation is counted");
        assertEq(factory.getPairCount(address(plain), address(hook)), 0, "in either order");
        assertEq(factory.getAllPairsLength(), pairsBefore, "nothing is registered");
        assertEq(factory.getPairBySalt(address(hook), address(plain), 0), address(0), "no pair under the salt");
        assertEq(hook.balanceOf(owner), GENESIS_HOOK, "the creator keeps its hook-token amount");
        assertEq(plain.balanceOf(owner), GENESIS_PLAIN, "the creator keeps its plain-token amount");
        assertEq(hook.balanceOf(address(hook)), GENESIS_HOOK, "the hook keeps what it would have minted with");
        assertEq(hook.hookCalls(), 0, "the hook's mint is rolled back");
        assertEq(uint256(hook.mode()), uint256(GenesisHookToken.Mode.MINT), "and it stays armed");
    }

    function test_createPairWithConfig_aRevertingTokenHookBlocksTheCreation() public {
        _fundCreator();
        hook.refuse(IUniPoolFactory(address(factory)));
        uint256 pairsBefore = factory.getAllPairsLength();

        vm.expectRevert(GenesisHookToken.GenesisHookRefused.selector);
        factory.createPairWithConfig(
            address(hook),
            address(plain),
            OnePercentGrid.TIER,
            GENESIS_HOOK,
            GENESIS_PLAIN,
            lp,
            defaultPairCreationConfig()
        );
        vm.expectRevert(GenesisHookToken.GenesisHookRefused.selector);
        factory.createPairWithConfig(
            address(plain),
            address(hook),
            OnePercentGrid.TIER,
            GENESIS_PLAIN,
            GENESIS_HOOK,
            lp,
            defaultPairCreationConfig()
        );

        assertEq(factory.getPairCount(address(hook), address(plain)), 0, "no generation is counted");
        assertEq(factory.getAllPairsLength(), pairsBefore, "nothing is registered");
    }

    function _createOnStrict(bool strictIsToken0) internal returns (IUniPoolPair created_) {
        strict.mint(owner, GENESIS_STRICT);
        plain.mint(owner, GENESIS_PLAIN);
        strict.approve(address(factory), GENESIS_STRICT);
        (created_,) = strictIsToken0
            ? factory.createPairWithConfig(
                address(strict),
                address(plain),
                OnePercentGrid.TIER,
                GENESIS_STRICT,
                GENESIS_PLAIN,
                lp,
                defaultPairCreationConfig()
            )
            : factory.createPairWithConfig(
                address(plain),
                address(strict),
                OnePercentGrid.TIER,
                GENESIS_PLAIN,
                GENESIS_STRICT,
                lp,
                defaultPairCreationConfig()
            );
        assertEq(strict.balanceOf(address(created_)), GENESIS_STRICT, "the pair holds the strict token's genesis");
        assertEq(plain.balanceOf(address(created_)), GENESIS_PLAIN, "the pair holds the plain token's genesis");
        assertEq(strict.allowance(address(factory), address(created_)), 0, "the pair spent the factory's allowance");
        assertEq(strict.allowance(owner, address(factory)), 0, "the factory spent the creator's allowance");
        assertEq(strict.balanceOf(address(factory)), 0, "the factory keeps nothing");
        assertGt(lpOf(address(created_)).balanceOf(lp), 0, "the genesis LP is minted");
        assertEq(created_.getPausedMask(), PairConstants.PAUSE_ALL, "the pair ends its creation paused");
    }

    function test_createPairWithConfig_takesAToken1ThatReturnsNothingAndRefusesAnAllowanceOverwrite() public {
        IUniPoolPair first = _createOnStrict(false);
        IUniPoolPair second = _createOnStrict(false);

        assertTrue(address(first) != address(second), "two generations");
        assertEq(factory.getPairCount(address(plain), address(strict)), 2, "both are counted");
        (,,,,, uint64 precision1) = first.getCurveParams();
        assertEq(precision1, 1e12, "the six-decimal side is scaled");
    }

    function test_createPairWithConfig_takesAToken0ThatReturnsNothingAndRefusesAnAllowanceOverwrite() public {
        IUniPoolPair first = _createOnStrict(true);
        IUniPoolPair second = _createOnStrict(true);

        assertTrue(address(first) != address(second), "two generations");
        assertEq(factory.getPairCount(address(strict), address(plain)), 2, "both are counted");
        (,,,, uint64 precision0,) = first.getCurveParams();
        assertEq(precision0, 1e12, "the six-decimal side is scaled");
    }

    function test_strictToken_refusesANonZeroAllowanceOverANonZeroOne() public {
        strict.approve(address(factory), 1);
        vm.expectRevert(StrictAllowanceNoReturnToken.StrictAllowanceOverwrite.selector);
        strict.approve(address(factory), 2);
        strict.approve(address(factory), 0);
        strict.approve(address(factory), 2);
        assertEq(strict.allowance(owner, address(factory)), 2, "a reset opens the allowance again");
    }
}
