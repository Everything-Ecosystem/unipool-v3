// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import { Lock } from "@uniswap-universal-router-2/contracts/base/Lock.sol";
import { Vm } from "forge-std/Vm.sol";

import { SwapParams } from "../../../src/UniPoolTypes.sol";
import { IUniPoolMintCallback } from "../../../src/interfaces/IUniPoolMintCallback.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolSwapCallback } from "../../../src/interfaces/IUniPoolSwapCallback.sol";
import { lpOf } from "../../utils/LPToken.sol";
import { createOpenPair } from "../../utils/OpenPair.sol";
import { UniPoolRouterTwoTierFixture } from "./utils/TwoTierFixture.sol";

contract CallbackRelay is IUniPoolSwapCallback, IUniPoolMintCallback {
    address internal immutable ROUTER;

    uint256 public swapCallbacks;
    uint256 public mintCallbacks;
    bytes4 public forwardError;

    constructor(address router) {
        ROUTER = router;
    }

    function swapOn(IUniPoolPair pair, SwapParams calldata params) external {
        pair.swap(params);
    }

    function mintOn(IUniPoolPair pair, uint128 amount0, uint128 amount1, bytes calldata data) external {
        pair.mint(amount0, amount1, address(this), data);
    }

    function uniPoolSwapCallback(IERC20 token, uint128 amount, bytes calldata data) external {
        ++swapCallbacks;
        try IUniPoolSwapCallback(ROUTER).uniPoolSwapCallback(token, amount, data) { }
        catch (bytes memory err) {
            forwardError = bytes4(err);
        }
        token.transfer(msg.sender, amount);
    }

    function uniPoolMintCallback(MintCallbackData calldata data) external {
        ++mintCallbacks;
        try IUniPoolMintCallback(ROUTER).uniPoolMintCallback(data) { }
        catch (bytes memory err) {
            forwardError = bytes4(err);
        }
        IERC20(data.token0).transfer(msg.sender, data.amount0);
        IERC20(data.token1).transfer(msg.sender, data.amount1);
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool supports_) {
        supports_ = interfaceId == type(IUniPoolSwapCallback).interfaceId
            || interfaceId == type(IUniPoolMintCallback).interfaceId || interfaceId == type(IERC165).interfaceId;
    }
}

contract RouterReentryProbe {
    Vm internal constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    struct Targets {
        address router;
        address victim;
        address token0;
        address token1;
        address named;
        address other;
        address inside;
        bool isInsideADeposit;
    }

    Targets internal targets;

    uint256 public probes;
    bytes4 public executeError;
    bytes4 public strangerSwapError;
    bytes4 public strangerMintError;
    bytes4 public otherPairSwapError;
    bytes4 public otherPairMintError;
    bytes4 public insidePairSwapError;
    bytes4 public insidePairMintError;

    constructor(Targets memory targets_) {
        targets = targets_;
    }

    function probe() external {
        ++probes;
        executeError = _try(abi.encodeWithSignature("execute(bytes,bytes[])", bytes(""), new bytes[](0)));
        strangerSwapError = _try(_swapCallback());
        strangerMintError = _try(_mintCallback());
        VM.prank(targets.other);
        otherPairSwapError = _try(_swapCallback());
        VM.prank(targets.other);
        otherPairMintError = _try(_mintCallback());
        VM.prank(targets.inside);
        insidePairSwapError = _try(_swapCallback());
        if (targets.isInsideADeposit) return;
        VM.prank(targets.inside);
        insidePairMintError = _try(_mintCallback());
    }

    function _swapCallback() internal view returns (bytes memory data_) {
        data_ = abi.encodeCall(
            IUniPoolSwapCallback.uniPoolSwapCallback,
            (
                IERC20(targets.token0),
                uint128(1e18),
                abi.encode(
                    IUniPoolModule.SwapCallbackData({
                        path: abi.encodePacked(targets.token0, targets.named, targets.token1),
                        payer: targets.victim,
                        payment: IUniPoolModule.PaymentType.TransferFrom
                    })
                )
            )
        );
    }

    function _mintCallback() internal view returns (bytes memory data_) {
        data_ = abi.encodeCall(
            IUniPoolMintCallback.uniPoolMintCallback,
            (IUniPoolMintCallback.MintCallbackData({
                    token0: targets.token0,
                    token1: targets.token1,
                    amount0: 1e18,
                    amount1: 1e18,
                    data: abi.encode(IUniPoolModule.PaymentType.TransferFrom, targets.victim)
                }))
        );
    }

    function _try(bytes memory data) private returns (bytes4 errorSelector_) {
        (bool ok, bytes memory ret) = targets.router.call(data);
        if (!ok && ret.length >= 4) errorSelector_ = bytes4(ret);
    }
}

contract HookedERC20 {
    string public constant name = "Hooked";
    string public constant symbol = "HOOK";
    uint8 public constant decimals = 18;

    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    address public hook;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    function arm(address target) external {
        hook = target;
    }

    function mint(address to, uint256 amount) external {
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        emit Transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        if (allowance[from][msg.sender] != type(uint256).max) allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
        address target = hook;
        if (target != address(0)) {
            hook = address(0);
            RouterReentryProbe(target).probe();
        }
        return true;
    }
}

contract UniPoolRouterPairAddressedCallbackAuthTest is UniPoolRouterTwoTierFixture {
    uint128 internal constant AMOUNT = 1000e18;
    uint256 internal constant VICTIM_FUNDS = 100_000e18;

    address internal victim = makeAddr("victim");
    address internal stranger = makeAddr("stranger");

    function setUp() public override {
        super.setUp();
        token0.mint(victim, VICTIM_FUNDS);
        token1.mint(victim, VICTIM_FUNDS);
        vm.startPrank(victim);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        token0.approve(address(permit2), type(uint256).max);
        token1.approve(address(permit2), type(uint256).max);
        vm.stopPrank();
    }

    function test_uniPoolSwapCallback_fromANonPairWhileTheVictimIsTheLocker_revertsInvalidPair() public {
        vm.prank(victim);
        router.setLocker();

        vm.prank(stranger);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPair.selector);
        router.uniPoolSwapCallback(
            IERC20(address(token0)), AMOUNT, _swapData(coarse, victim, IUniPoolModule.PaymentType.TransferFrom)
        );

        vm.prank(stranger);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPair.selector);
        router.uniPoolSwapCallback(
            IERC20(address(token0)), AMOUNT, _swapData(coarse, victim, IUniPoolModule.PaymentType.Permit2)
        );

        vm.prank(stranger);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPair.selector);
        router.uniPoolSwapCallback(
            IERC20(address(token0)),
            AMOUNT,
            _swapData(IUniPoolPair(stranger), victim, IUniPoolModule.PaymentType.TransferFrom)
        );

        _assertVictimWhole();
    }

    function test_uniPoolMintCallback_fromANonPairWhileTheVictimIsTheLocker_revertsInvalidPair() public {
        vm.prank(victim);
        router.setLocker();

        vm.prank(stranger);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPair.selector);
        router.uniPoolMintCallback(_mintData(victim, IUniPoolModule.PaymentType.TransferFrom));

        vm.prank(stranger);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPair.selector);
        router.uniPoolMintCallback(_mintData(victim, IUniPoolModule.PaymentType.Permit2));

        _assertVictimWhole();
    }

    function test_uniPoolMintCallback_fromAPairWhileTheVictimIsTheLocker_revertsUnexpectedCallback() public {
        vm.prank(victim);
        router.setLocker();

        vm.prank(address(coarse));
        vm.expectRevert(IUniPoolModule.UniPoolModuleUnexpectedCallback.selector);
        router.uniPoolMintCallback(_mintData(victim, IUniPoolModule.PaymentType.TransferFrom));

        vm.prank(address(fine));
        vm.expectRevert(IUniPoolModule.UniPoolModuleUnexpectedCallback.selector);
        router.uniPoolMintCallback(_mintData(victim, IUniPoolModule.PaymentType.Permit2));

        _assertVictimWhole();
    }

    function test_swap_calledDirectlyWithCraftedData_callsBackTheCallerNotTheRouter() public {
        CallbackRelay relay = new CallbackRelay(address(router));
        token0.mint(address(relay), AMOUNT);
        vm.prank(victim);
        router.setLocker();
        uint256 coarseBefore = token0.balanceOf(address(coarse));

        relay.swapOn(
            coarse,
            SwapParams({
                amountIn: AMOUNT,
                amountOut: 0,
                isToken0Out: false,
                to: address(relay),
                callBackData: _swapData(coarse, victim, IUniPoolModule.PaymentType.TransferFrom)
            })
        );

        assertEq(relay.swapCallbacks(), 1, "the pair called its caller back");
        assertEq(relay.forwardError(), IUniPoolModule.UniPoolModuleInvalidPair.selector, "the relay is not a pair");
        assertEq(token0.balanceOf(address(relay)), 0, "the caller paid its own swap");
        assertEq(token0.balanceOf(address(coarse)) - coarseBefore, AMOUNT);
        assertGt(token1.balanceOf(address(relay)), 0);
        _assertVictimWhole();
        _assertRouterEmpty();
    }

    function test_mint_calledDirectlyWithCraftedData_callsBackTheCallerNotTheRouter() public {
        CallbackRelay relay = new CallbackRelay(address(router));
        (uint256 reserve0, uint256 reserve1) = fine.getReserves();
        uint128 amount1 = uint128(uint256(AMOUNT) * reserve1 / reserve0);
        token0.mint(address(relay), AMOUNT);
        token1.mint(address(relay), amount1);
        vm.prank(victim);
        router.setLocker();

        relay.mintOn(fine, AMOUNT, amount1, abi.encode(IUniPoolModule.PaymentType.TransferFrom, victim));

        assertEq(relay.mintCallbacks(), 1, "the pair called its caller back");
        assertEq(relay.forwardError(), IUniPoolModule.UniPoolModuleInvalidPair.selector, "the relay is not a pair");
        assertEq(token0.balanceOf(address(relay)), 0, "the caller paid its own deposit");
        assertGt(lpOf(address(fine)).balanceOf(address(relay)), 0);
        _assertVictimWhole();
        _assertRouterEmpty();
    }

    function test_uniPoolSwapCallback_fromTheOtherPairOfTheCouple_revertsUnexpectedCallback() public {
        vm.prank(victim);
        router.setLocker();

        vm.prank(address(fine));
        vm.expectRevert(IUniPoolModule.UniPoolModuleUnexpectedCallback.selector);
        router.uniPoolSwapCallback(
            IERC20(address(token0)), AMOUNT, _swapData(coarse, victim, IUniPoolModule.PaymentType.TransferFrom)
        );

        vm.prank(address(coarse));
        vm.expectRevert(IUniPoolModule.UniPoolModuleUnexpectedCallback.selector);
        router.uniPoolSwapCallback(
            IERC20(address(token0)), AMOUNT, _swapData(fine, victim, IUniPoolModule.PaymentType.Permit2)
        );

        vm.prank(address(fineBC));
        vm.expectRevert(IUniPoolModule.UniPoolModuleUnexpectedCallback.selector);
        router.uniPoolSwapCallback(
            IERC20(address(token1)), AMOUNT, _swapData(coarse, victim, IUniPoolModule.PaymentType.TransferFrom)
        );

        _assertVictimWhole();
    }

    function test_uniPoolSwapCallback_fromTheNamedPairAskingForItsOutputToken_revertsUnexpectedCallback() public {
        vm.prank(victim);
        router.setLocker();

        vm.prank(address(fine));
        vm.expectRevert(IUniPoolModule.UniPoolModuleUnexpectedCallback.selector);
        router.uniPoolSwapCallback(
            IERC20(address(token1)), AMOUNT, _swapData(fine, victim, IUniPoolModule.PaymentType.TransferFrom)
        );

        _assertVictimWhole();
    }

    function test_uniPoolSwapCallback_forAnIntermediateHopFromAnotherPair_revertsUnexpectedCallback() public {
        token1.mint(address(router), AMOUNT);
        bytes memory hopTwo = abi.encode(
            IUniPoolModule.SwapCallbackData({
                path: abi.encodePacked(address(token1), address(coarseBC), address(tokenC)),
                payer: address(router),
                payment: IUniPoolModule.PaymentType.Transfer
            })
        );

        vm.prank(address(fineBC));
        vm.expectRevert(IUniPoolModule.UniPoolModuleUnexpectedCallback.selector);
        router.uniPoolSwapCallback(IERC20(address(token1)), AMOUNT, hopTwo);

        vm.prank(address(coarse));
        vm.expectRevert(IUniPoolModule.UniPoolModuleUnexpectedCallback.selector);
        router.uniPoolSwapCallback(IERC20(address(token1)), AMOUNT, hopTwo);

        vm.prank(stranger);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPair.selector);
        router.uniPoolSwapCallback(IERC20(address(token1)), AMOUNT, hopTwo);

        assertEq(token1.balanceOf(address(router)), AMOUNT, "the intermediate balance never left the router");
    }

    function test_swapExactIn_twoHops_paysTheSecondHopFromTheRouterToItsNamedPairOnly() public {
        (uint128 hopA,,,) = quoter.quoteAmountOut(address(fine), address(token0), AMOUNT);
        (uint128 hopB,,,) = quoter.quoteAmountOut(address(coarseBC), address(token1), hopA);
        PairState memory coarseBefore = _state(coarse);
        PairState memory fineBCBefore = _state(fineBC);
        uint256 namedBefore = token1.balanceOf(address(coarseBC));
        uint256 victim1Before = token1.balanceOf(victim);

        _swapIn(victim, _hops(address(token0), fine, address(token1), coarseBC, address(tokenC)), AMOUNT, hopB, victim);

        assertEq(token1.balanceOf(address(coarseBC)) - namedBefore, hopA, "hop two is paid hop one's output");
        assertEq(token1.balanceOf(victim), victim1Before, "the payer funds the first hop only");
        assertEq(token0.balanceOf(victim), VICTIM_FUNDS - AMOUNT);
        assertEq(tokenC.balanceOf(victim), hopB);
        _assertUntouched(coarse, coarseBefore, "coarse");
        _assertUntouched(fineBC, fineBCBefore, "fineBC");
        _assertRouterEmpty();
    }

    function test_swapExactIn_reentryFromTheInputTokensHook_reachesNoCallback() public {
        (HookedERC20 hooked, IUniPoolPair hookedPair) = _createHookedPair();
        RouterReentryProbe probe = _probe(address(hookedPair), false);
        _approveRouterAsThis(hooked);
        address[] memory path = new address[](3);
        (path[0], path[1], path[2]) = (address(hooked), address(hookedPair), address(token1));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] =
            abi.encode(uint256(AMOUNT), uint128(0), path, address(this), IUniPoolModule.PaymentType.TransferFrom);
        uint256 token0Before = token0.balanceOf(address(this));
        uint256 token1Before = token1.balanceOf(address(this));
        PairState memory coarseBefore = _state(coarse);
        PairState memory fineBefore = _state(fine);

        hooked.arm(address(probe));
        router.execute(SWAP_IN, inputs);

        assertEq(probe.probes(), 1, "the hook fired inside the swap callback");
        assertEq(probe.executeError(), Lock.ContractLocked.selector, "execute is locked");
        assertEq(probe.strangerSwapError(), IUniPoolModule.UniPoolModuleInvalidPair.selector, "non-pair swap callback");
        assertEq(probe.strangerMintError(), IUniPoolModule.UniPoolModuleInvalidPair.selector, "non-pair mint callback");
        assertEq(
            probe.otherPairSwapError(),
            IUniPoolModule.UniPoolModuleUnexpectedCallback.selector,
            "a pair the path does not name"
        );
        assertEq(
            probe.otherPairMintError(),
            IUniPoolModule.UniPoolModuleUnexpectedCallback.selector,
            "a pair the router is not depositing into"
        );
        assertEq(
            probe.insidePairSwapError(),
            IUniPoolModule.UniPoolModuleUnexpectedCallback.selector,
            "the swapped pair, on data naming another pair"
        );
        assertEq(
            probe.insidePairMintError(),
            IUniPoolModule.UniPoolModuleUnexpectedCallback.selector,
            "the swapped pair, asking for a deposit"
        );
        assertEq(token0.balanceOf(address(this)), token0Before, "no token0 was pulled from the locker");
        assertGt(token1.balanceOf(address(this)), token1Before, "the swap itself settled");
        _assertUntouched(coarse, coarseBefore, "coarse");
        _assertUntouched(fine, fineBefore, "fine");
        _assertRouterEmpty();
    }

    function test_addLiquidity_reentryFromTheDepositTokensHook_reachesNoCallback() public {
        (HookedERC20 hooked, IUniPoolPair hookedPair) = _createHookedPair();
        RouterReentryProbe probe = _probe(address(hookedPair), true);
        _approveRouterAsThis(hooked);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(
            IUniPoolModule.AddLiquidityParams({
                pair: address(hookedPair),
                tokenA: address(hooked),
                tokenB: address(token1),
                amountADesired: AMOUNT,
                amountBDesired: AMOUNT,
                amountAMin: 0,
                amountBMin: 0,
                vrAMaxDelta: BAND_SLACK,
                vrBMaxDelta: BAND_SLACK,
                to: address(this)
            }),
            IUniPoolModule.PaymentType.TransferFrom
        );
        uint256 token0Before = token0.balanceOf(address(this));
        uint256 lpBefore = lpOf(address(hookedPair)).balanceOf(address(this));
        PairState memory coarseBefore = _state(coarse);
        PairState memory fineBefore = _state(fine);

        hooked.arm(address(probe));
        router.execute(ADD_LIQUIDITY, inputs);

        assertEq(probe.probes(), 1, "the hook fired inside the mint callback");
        assertEq(probe.executeError(), Lock.ContractLocked.selector, "execute is locked");
        assertEq(probe.strangerSwapError(), IUniPoolModule.UniPoolModuleInvalidPair.selector, "non-pair swap callback");
        assertEq(probe.strangerMintError(), IUniPoolModule.UniPoolModuleInvalidPair.selector, "non-pair mint callback");
        assertEq(
            probe.otherPairSwapError(),
            IUniPoolModule.UniPoolModuleUnexpectedCallback.selector,
            "a pair the path does not name"
        );
        assertEq(
            probe.otherPairMintError(),
            IUniPoolModule.UniPoolModuleUnexpectedCallback.selector,
            "a pair the router is not depositing into"
        );
        assertEq(
            probe.insidePairSwapError(),
            IUniPoolModule.UniPoolModuleUnexpectedCallback.selector,
            "the deposited pair, on data naming another pair"
        );
        assertEq(token0.balanceOf(address(this)), token0Before, "no token0 was pulled from the locker");
        assertGt(lpOf(address(hookedPair)).balanceOf(address(this)), lpBefore, "the deposit itself settled");
        _assertUntouched(coarse, coarseBefore, "coarse");
        _assertUntouched(fine, fineBefore, "fine");
        _assertRouterEmpty();
    }

    function _swapData(IUniPoolPair named, address payer, IUniPoolModule.PaymentType payment)
        internal
        view
        returns (bytes memory data_)
    {
        data_ = abi.encode(
            IUniPoolModule.SwapCallbackData({
                path: abi.encodePacked(address(token0), address(named), address(token1)), payer: payer, payment: payment
            })
        );
    }

    function _mintData(address payer, IUniPoolModule.PaymentType payment)
        internal
        view
        returns (IUniPoolMintCallback.MintCallbackData memory data_)
    {
        data_ = IUniPoolMintCallback.MintCallbackData({
            token0: address(token0),
            token1: address(token1),
            amount0: AMOUNT,
            amount1: AMOUNT,
            data: abi.encode(payment, payer)
        });
    }

    function _assertVictimWhole() internal view {
        assertEq(token0.balanceOf(victim), VICTIM_FUNDS, "the victim's token0 was pulled");
        assertEq(token1.balanceOf(victim), VICTIM_FUNDS, "the victim's token1 was pulled");
    }

    function _createHookedPair() internal returns (HookedERC20 hooked_, IUniPoolPair hookedPair_) {
        hooked_ = new HookedERC20();
        hooked_.mint(owner, 3_000_000e18);
        token1.mint(owner, 1_000_000e18);
        hooked_.approve(address(factory), type(uint256).max);
        (hookedPair_,) =
            createOpenPair(factory, address(hooked_), address(token1), FINE_TIER, 2_000_000e18, 1_000_000e18, lp);
    }

    function _probe(address inside, bool isInsideADeposit) internal returns (RouterReentryProbe probe_) {
        probe_ = new RouterReentryProbe(
            RouterReentryProbe.Targets({
                router: address(router),
                victim: address(this),
                token0: address(token0),
                token1: address(token1),
                named: address(coarse),
                other: address(fine),
                inside: inside,
                isInsideADeposit: isInsideADeposit
            })
        );
    }

    function _approveRouterAsThis(HookedERC20 hooked) internal {
        token0.mint(address(this), VICTIM_FUNDS);
        token1.mint(address(this), VICTIM_FUNDS);
        hooked.approve(address(router), type(uint256).max);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
    }
}
