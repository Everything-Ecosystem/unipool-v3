// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20Errors } from "@openzeppelin-contracts-5/interfaces/draft-IERC6093.sol";
import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { MessageHashUtils } from "@openzeppelin-contracts-5/utils/cryptography/MessageHashUtils.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import {
    ReentrancyGuardTransientUpgradeable
} from "@openzeppelin-contracts-upgradeable-5/utils/ReentrancyGuardTransientUpgradeable.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    Action,
    BorrowMultipleParams,
    Delegation,
    FillTickParams,
    LoanId,
    LoanInfo,
    LoanParams,
    Order,
    RepayParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairLoanTransferCallback } from "../../src/interfaces/IUniPoolPairLoanTransferCallback.sol";
import { IUniPoolPairRepayCallback } from "../../src/interfaces/IUniPoolPairRepayCallback.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OwnedLoans } from "../utils/LoanLists.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract ApprovingWallet {
    mapping(bytes32 => bool) internal approved;

    function approveHash(bytes32 hash) external {
        approved[hash] = true;
    }

    function isValidSignature(bytes32 hash, bytes calldata) external view returns (bytes4 magic_) {
        magic_ = approved[hash] ? bytes4(0x1626ba7e) : bytes4(0);
    }
}

contract ReenteringLoanReceiver is IUniPoolPairLoanTransferCallback, IERC165 {
    IUniPoolPair internal immutable PAIR;
    uint256 internal orderId;

    constructor(IUniPoolPair pair) {
        PAIR = pair;
    }

    function arm(uint256 id) external {
        orderId = id;
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return
            interfaceId == type(IUniPoolPairLoanTransferCallback).interfaceId
                || interfaceId == type(IERC165).interfaceId;
    }

    function uniPoolPairLoanTransferCallback(LoanId, address) external {
        PAIR.cancelOrder(orderId, 0, false, address(this));
    }

    function uniPoolPairLoansTransferCallback(LoanId[] calldata, address) external { }
}

contract ReenteringExecutor is IUniPoolPairRepayCallback {
    IUniPoolPair internal immutable PAIR;
    uint256 internal orderId;

    constructor(IUniPoolPair pair) {
        PAIR = pair;
    }

    function arm(uint256 id) external {
        orderId = id;
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IUniPoolPairRepayCallback).interfaceId || interfaceId == type(IERC165).interfaceId;
    }

    function uniPoolPairRepayCallback(IERC20, uint256, address, bytes calldata) external {
        PAIR.cancelOrder(orderId, 0, false, address(this));
    }

    function run(address signer, Delegation calldata delegation, bytes calldata signature) external {
        PAIR.executeFor(signer, delegation, signature);
    }
}

contract Sequencer {
    IUniPoolPair internal immutable PAIR;

    constructor(IUniPoolPair pair) {
        PAIR = pair;
    }

    function run(address signer, Delegation calldata delegation, bytes calldata signature, uint256 orderId)
        external
        returns (bytes4 directRevert_)
    {
        PAIR.executeFor(signer, delegation, signature);
        try PAIR.cancelOrder(orderId, 0, false, address(this), OrderBook.batchOf(address(PAIR), orderId)) returns (
            uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(PAIR), bookBatch);
        } catch (bytes memory err) {
            directRevert_ = bytes4(err);
        }
    }
}

contract BurnSequencer {
    IUniPoolPair internal immutable PAIR;

    constructor(IUniPoolPair pair) {
        PAIR = pair;
    }

    function run(address signer, Delegation calldata delegation, bytes calldata signature, uint256 lpAmount)
        external
        returns (bytes memory directRevert_)
    {
        PAIR.executeFor(signer, delegation, signature);
        try PAIR.burn(lpAmount, address(this)) { }
        catch (bytes memory err) {
            directRevert_ = err;
        }
    }
}

interface IHookedRecipient {
    function onTokenReceived() external;
}

contract HookedERC20 is IERC20 {
    string public name;
    string public symbol;
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    address public hook;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    constructor(string memory _name, string memory _symbol) {
        name = _name;
        symbol = _symbol;
    }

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
        _transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            allowance[from][msg.sender] = allowed - amount;
        }
        _transfer(from, to, amount);
        return true;
    }

    function _transfer(address from, address to, uint256 amount) internal {
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
        if (to == hook) IHookedRecipient(to).onTokenReceived();
    }
}

contract ReenteringBurnRecipient is IHookedRecipient {
    IUniPoolPair internal immutable PAIR;

    constructor(IUniPoolPair pair) {
        PAIR = pair;
    }

    function onTokenReceived() external {
        PAIR.burn(1, address(this));
    }
}

contract UniPoolPairDelegationTest is Test {
    uint256 internal constant SIGNER_PK = 0xA11CE;
    uint256 internal constant WRONG_PK = 0xBAD;
    uint128 internal constant LOAN = 1e19;
    uint128 internal constant SIZE = 100e18;
    uint128 internal constant SUPPLY = 50e18;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0x11);
    address internal signer;
    address internal executor = address(0x5EED);
    address internal recipient = address(0xCAFE);
    address internal mallory = address(0xBAD);
    address internal taker = address(0x7A4E);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    IUniPoolPair internal views;
    IUniPoolPair internal pair2;

    function setUp() public {
        signer = vm.addr(SIGNER_PK);

        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");

        UniPoolPairFillHarness pairImpl = deployUniPoolPairFillHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(pairImpl), owner);

        UniPoolFactory factoryImpl = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(factoryImpl),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            feeCollector,
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );

        (token0, token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);

        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        pair = UniPoolPairFillHarness(address(p));
        views = p;

        MockERC20 tokenC = new MockERC20("Mock C", "MCKC");
        token1.mint(owner, 1_000_000e18);
        tokenC.mint(owner, 1_000_000e18);
        tokenC.approve(address(factory), type(uint256).max);
        (pair2,) = createOpenPair(factory, address(token1), address(tokenC), 10_000, 1_000_000e18, 1_000_000e18, lp);

        token0.mint(owner, 1000e18);
        token0.approve(address(pair), type(uint256).max);
        _fund(signer);
        _fund(executor);
        _fund(mallory);
        _fund(taker);
    }

    function test_executeFor_cancelOrder_zeroAmountOutRunsAsTheSignerAndPaysTheRecipient() public {
        uint256 id = _placeOrder(signer, _spotTick() - 4, false);
        Delegation memory d = _delegation(_one(_cancel(id, 0, recipient)), executor, 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);
        uint256 executorBefore = token0.balanceOf(executor);
        uint256 signerBefore = token0.balanceOf(signer);

        vm.prank(executor);
        pair.executeFor(signer, d, sig);

        assertEq(token0.balanceOf(recipient), SIZE, "the resting principal is paid to the recipient");
        assertEq(token0.balanceOf(executor), executorBefore, "nothing to the executor");
        assertEq(token0.balanceOf(signer), signerBefore, "nothing to the signer");
        assertEq(views.getOrder(id).owner, address(0), "the order left the book");
        assertTrue(_nonceUsed(signer, 1), "the nonce is consumed");
        _assertPoolNotShort();
    }

    function test_executeFor_cancelOrder_zeroRecipientPaysTheSigner_neverTheExecutor() public {
        uint256 id = _placeOrder(signer, _spotTick() - 4, false);
        Delegation memory d = _delegation(_one(_cancel(id, 0, address(0))), executor, 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);
        uint256 executorBefore = token0.balanceOf(executor);
        uint256 signerBefore = token0.balanceOf(signer);

        vm.prank(executor);
        pair.executeFor(signer, d, sig);

        assertEq(token0.balanceOf(signer) - signerBefore, SIZE, "the unnamed recipient is the signer");
        assertEq(token0.balanceOf(executor), executorBefore, "never the executor");
    }

    function test_executeFor_cancelOrder_nonzeroAmountOutPaysTheSliceAndLeavesTheRestTheSigners() public {
        uint256 id = _placeOrder(signer, _spotTick() - 4, false);
        Action memory slice = _cancel(id, 40e18, recipient);
        Delegation memory d = _delegation(_one(slice), executor, 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);

        vm.prank(executor);
        pair.executeFor(signer, d, sig);

        assertEq(token0.balanceOf(recipient), 40e18, "the slice is paid to the recipient");
        Order memory rest = views.getOrder(id);
        assertEq(rest.owner, signer, "the rest keeps resting, still the signer's");
        assertEq(rest.inputAmount, SIZE - 40e18, "at the lowered anchor");
    }

    function test_executeFor_collectOrder_paysTheFilledOutputToTheRecipient() public {
        int24 tick = _spotTick();
        uint256 id = _placeOrder(signer, tick, false);
        _fillAtTick(tick, 20e18);
        Action memory collect = _act(IUniPoolPairCore.ActionKind.COLLECT_ORDER, abi.encode(id, recipient));
        Delegation memory d = _delegation(_one(collect), executor, 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);
        uint256 executorBefore = token1.balanceOf(executor);

        vm.prank(executor);
        pair.executeFor(signer, d, sig);

        assertGt(token1.balanceOf(recipient), 0, "the filled output is paid to the recipient");
        assertEq(token1.balanceOf(executor), executorBefore, "nothing to the executor");
        assertEq(views.getOrder(id).owner, signer, "the order is still the signer's");
    }

    function test_executeFor_closeLiquidity_redeemsTheSignersPositionToTheRecipient() public {
        int24 tick = _spotTick() - 4;
        vm.prank(signer);
        (uint128 shares,,) = pair.placeLiquidity(tick, SIZE, 0, 0, address(0));
        Action memory close =
            _act(IUniPoolPairCore.ActionKind.CLOSE_LIQUIDITY, abi.encode(tick, uint256(0.5e18), recipient));
        Delegation memory d = _delegation(_one(close), executor, 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);
        uint256 executorBefore = token0.balanceOf(executor);

        vm.prank(executor);
        pair.executeFor(signer, d, sig);

        assertEq(views.getLiquidityPosition(signer, tick).shares, shares - shares / 2, "the close landed on the signer");
        assertGt(token0.balanceOf(recipient), 0, "the recipient is paid");
        assertEq(token0.balanceOf(executor), executorBefore, "nothing to the executor");
    }

    function test_executeFor_unlendShares_drawsTheSignersPositionAndPaysTheRecipient() public {
        uint128 shares = _supply(signer);
        Action memory exit = _act(IUniPoolPairCore.ActionKind.UNLEND_SHARES, abi.encode(true, shares, recipient));
        Delegation memory d = _delegation(_one(exit), executor, 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);
        uint256 recipientBefore = token0.balanceOf(recipient);

        vm.prank(executor);
        pair.executeFor(signer, d, sig);

        (uint128 raw, uint128 posShares,) = views.getSupplyPosition(signer, true);
        assertEq(posShares, 0, "the signer's shares are burned");
        assertEq(raw, 0, "the signer's principal is released");
        assertEq(token0.balanceOf(recipient) - recipientBefore, SUPPLY, "paid to the recipient");
        (, uint128 executorShares,) = views.getSupplyPosition(executor, true);
        assertEq(executorShares, 0, "the executor's position is untouched");
        _assertPoolNotShort();
    }

    function test_executeFor_unlendAssets_drawsTheSignersPosition() public {
        _supply(signer);
        Action memory exit =
            _act(IUniPoolPairCore.ActionKind.UNLEND_ASSETS, abi.encode(true, uint128(20e18), recipient));
        Delegation memory d = _delegation(_one(exit), executor, 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);
        uint256 recipientBefore = token0.balanceOf(recipient);

        vm.prank(executor);
        pair.executeFor(signer, d, sig);

        assertEq(token0.balanceOf(recipient) - recipientBefore, 20e18, "paid exactly to the recipient");
        (uint128 raw,,) = views.getSupplyPosition(signer, true);
        assertEq(raw, SUPPLY - 20e18, "the signer's principal followed the burn");
    }

    function test_executeFor_repay_executorPaysTheDebtAndTheCollateralGoesToTheRecipient() public {
        LoanId[] memory ids = _openLoans(signer, 1);
        uint256 collateral = views.getLoan(ids[0]).collateral;
        Delegation memory d = _delegation(_one(_repay(ids[0], LOAN, recipient, false)), executor, 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);
        uint256 executorBefore = token0.balanceOf(executor);
        uint256 signerBefore = token0.balanceOf(signer);

        vm.prank(executor);
        pair.executeFor(signer, d, sig);

        assertEq(OwnedLoans.countActive(views, signer), 0, "the loan is closed");
        assertEq(token1.balanceOf(recipient), collateral, "the collateral went to the recipient");
        assertEq(executorBefore - token0.balanceOf(executor), LOAN, "the executor paid the debt");
        assertEq(token0.balanceOf(signer), signerBefore, "the signer paid nothing");
        _assertPoolNotShort();
    }

    function test_executeFor_repay_requireCashOnANonLentLoan_paysCashForTheSlice() public {
        LoanId[] memory ids = _openLoans(signer, 1);
        uint256 collateral = views.getLoan(ids[0]).collateral;
        Delegation memory d = _delegation(_one(_repay(ids[0], LOAN / 2, address(0), true)), executor, 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);
        uint256 signerBefore = token1.balanceOf(signer);

        vm.prank(executor);
        pair.executeFor(signer, d, sig);

        assertEq(views.getLoan(ids[0]).amount, LOAN / 2, "half the principal remains");
        assertApproxEqAbs(token1.balanceOf(signer) - signerBefore, collateral / 2, 1, "half the collateral, in cash");
    }

    function test_executeFor_transferLoan_movesTheSignersLoan() public {
        LoanId[] memory ids = _openLoans(signer, 1);
        Action memory move = _act(IUniPoolPairCore.ActionKind.TRANSFER_LOAN, abi.encode(ids[0], recipient));
        Delegation memory d = _delegation(_one(move), executor, 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);

        vm.expectEmit();
        emit IUniPoolPairCore.LoanOwnershipTransferred(ids[0], signer, recipient);
        vm.prank(executor);
        pair.executeFor(signer, d, sig);

        assertEq(views.getLoan(ids[0]).owner, recipient, "the loan moved");
        assertEq(OwnedLoans.ids(views, signer).length, 0, "the signer holds no loan");
    }

    function test_executeFor_lendCollateral_optsTheSignersLoanIn() public {
        LoanId[] memory ids = _openLoans(signer, 1);
        Action memory lend = _act(IUniPoolPairCore.ActionKind.LEND_COLLATERAL, abi.encode(ids[0]));
        Delegation memory d = _delegation(_one(lend), executor, 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);

        vm.prank(executor);
        pair.executeFor(signer, d, sig);

        LoanInfo memory loan = views.getLoan(ids[0]);
        assertTrue(loan.isLent, "the collateral is lent");
        assertGt(loan.collateralShares, 0, "it owns shares");
    }

    function test_executeFor_lendThenUnlendCollateral_inOneBatch() public {
        LoanId[] memory ids = _openLoans(signer, 1);
        uint256 collateralBefore = views.getLoan(ids[0]).collateral;
        Action[] memory actions = new Action[](2);
        actions[0] = _act(IUniPoolPairCore.ActionKind.LEND_COLLATERAL, abi.encode(ids[0]));
        actions[1] = _act(IUniPoolPairCore.ActionKind.UNLEND_COLLATERAL, abi.encode(ids[0]));
        Delegation memory d = _delegation(actions, executor, 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);

        vm.prank(executor);
        pair.executeFor(signer, d, sig);

        LoanInfo memory loan = views.getLoan(ids[0]);
        assertFalse(loan.isLent, "back to plain custody");
        assertEq(loan.collateralShares, 0, "no shares left");
        assertGe(loan.collateral, collateralBefore, "the collateral never shrank");
    }

    function test_executeFor_burn_debitsTheSignersLpAndPaysTheRecipient() public {
        uint256 lpAmount = _giveLp(signer, 1000e18);
        _giveLp(executor, 1000e18);
        Delegation memory d = _delegation(_one(_burn(lpAmount, recipient)), executor, 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);
        IERC20 lpToken = lpOf(address(pair));
        uint256 supplyBefore = lpToken.totalSupply();
        uint256 executorLpBefore = lpToken.balanceOf(executor);
        uint256 pool0Before = token0.balanceOf(address(pair));
        uint256 pool1Before = token1.balanceOf(address(pair));
        uint256 recipient0Before = token0.balanceOf(recipient);
        uint256 recipient1Before = token1.balanceOf(recipient);

        vm.expectEmit(true, true, false, false, address(pair));
        emit IUniPoolPairCore.Burn(signer, recipient, 0, 0, 0, 0, 0, false);
        vm.prank(executor);
        pair.executeFor(signer, d, sig);

        assertEq(lpToken.balanceOf(signer), 0, "the signer's LP is burned");
        assertEq(supplyBefore - lpToken.totalSupply(), lpAmount, "the supply shrank by the signer's LP");
        assertEq(lpToken.balanceOf(executor), executorLpBefore, "the executor's LP is untouched");
        uint256 paid0 = token0.balanceOf(recipient) - recipient0Before;
        uint256 paid1 = token1.balanceOf(recipient) - recipient1Before;
        assertGt(paid0, 0, "token0 paid");
        assertGt(paid1, 0, "token1 paid");
        assertEq(pool0Before - token0.balanceOf(address(pair)), paid0, "what left the pool reached the recipient");
        assertEq(pool1Before - token1.balanceOf(address(pair)), paid1, "what left the pool reached the recipient");
        assertTrue(_nonceUsed(signer, 1), "the nonce is consumed");
        _assertPoolNotShort();
    }

    function test_executeFor_burn_zeroRecipientPaysTheSigner_neverTheExecutor() public {
        uint256 lpAmount = _giveLp(signer, 1000e18);
        Delegation memory d = _delegation(_one(_burn(lpAmount, address(0))), executor, 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);
        uint256 signer0Before = token0.balanceOf(signer);
        uint256 signer1Before = token1.balanceOf(signer);
        uint256 executor0Before = token0.balanceOf(executor);
        uint256 executor1Before = token1.balanceOf(executor);

        vm.prank(executor);
        pair.executeFor(signer, d, sig);

        assertGt(token0.balanceOf(signer) - signer0Before, 0, "the unnamed recipient is the signer");
        assertGt(token1.balanceOf(signer) - signer1Before, 0, "on both sides");
        assertEq(token0.balanceOf(executor), executor0Before, "never the executor");
        assertEq(token1.balanceOf(executor), executor1Before, "never the executor");
        assertEq(lpOf(address(pair)).balanceOf(signer), 0, "the signer's LP is burned");
        _assertPoolNotShort();
    }

    function test_executeFor_burn_moreThanTheSignerHolds_reverts() public {
        uint256 held = _giveLp(signer, 100e18);
        _giveLp(executor, 1000e18);
        Delegation memory d = _delegation(_one(_burn(held + 1, recipient)), executor, 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);

        vm.prank(executor);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, signer, held, held + 1));
        pair.executeFor(signer, d, sig);

        assertEq(lpOf(address(pair)).balanceOf(executor), 1000e18, "the executor's LP was never the source");
        assertEq(token0.balanceOf(recipient), 0, "nothing was paid");
    }

    function test_executeFor_burnThenUnlendShares_inOneBatch() public {
        uint256 lpAmount = _giveLp(signer, 1000e18);
        uint128 shares = _supply(signer);
        Action[] memory actions = new Action[](2);
        actions[0] = _burn(lpAmount, recipient);
        actions[1] = _act(IUniPoolPairCore.ActionKind.UNLEND_SHARES, abi.encode(true, shares, recipient));
        Delegation memory d = _delegation(actions, executor, 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);
        uint256 recipient0Before = token0.balanceOf(recipient);
        uint256 pool0Before = token0.balanceOf(address(pair));

        vm.prank(executor);
        pair.executeFor(signer, d, sig);

        assertEq(lpOf(address(pair)).balanceOf(signer), 0, "the LP exit landed");
        (, uint128 posShares,) = views.getSupplyPosition(signer, true);
        assertEq(posShares, 0, "the supply exit landed");
        uint256 paid0 = token0.balanceOf(recipient) - recipient0Before;
        assertGt(paid0, SUPPLY, "the burn payout and the supply principal both reached the recipient");
        assertEq(pool0Before - token0.balanceOf(address(pair)), paid0, "what left the pool reached the recipient");
        _assertPoolNotShort();
    }

    function test_executeFor_burn_recipientCannotReenterAsTheSigner() public {
        HookedERC20 hooked = new HookedERC20("Hooked", "HOOK");
        hooked.mint(owner, 1_000_000e18);
        token1.mint(owner, 1_000_000e18);
        hooked.approve(address(factory), type(uint256).max);
        (IUniPoolPair hookedPair, uint256 genesisLp) =
            createOpenPair(factory, address(hooked), address(token1), 10_000, 1_000_000e18, 1_000_000e18, signer);
        ReenteringBurnRecipient reenterer = new ReenteringBurnRecipient(hookedPair);
        hooked.arm(address(reenterer));
        Delegation memory d = _delegation(_one(_burn(genesisLp / 2, address(reenterer))), executor, 1, false);
        bytes memory sig = _sign(SIGNER_PK, hookedPair, d);

        vm.prank(executor);
        vm.expectRevert(ReentrancyGuardTransientUpgradeable.ReentrancyGuardReentrantCall.selector);
        hookedPair.executeFor(signer, d, sig);

        assertEq(lpOf(address(hookedPair)).balanceOf(signer), genesisLp, "the signer's LP is untouched");
        assertEq(hooked.balanceOf(address(reenterer)), 0, "nothing was paid");
    }

    function test_executeFor_burn_actorDoesNotLeakIntoALaterDirectBurn() public {
        uint256 lpAmount = _giveLp(signer, 1000e18);
        BurnSequencer sequencer = new BurnSequencer(views);
        Delegation memory d = _delegation(_one(_burn(lpAmount / 2, recipient)), address(sequencer), 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);

        bytes memory directRevert = sequencer.run(signer, d, sig, lpAmount / 2);

        assertEq(
            directRevert,
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, address(sequencer), 0, lpAmount / 2),
            "the direct burn debits the caller, not the earlier signer"
        );
        assertEq(lpOf(address(pair)).balanceOf(signer), lpAmount - lpAmount / 2, "only the delegated burn landed");
    }

    function test_executeFor_unknownKind_reverts() public {
        uint8 unknown = uint8(type(IUniPoolPairCore.ActionKind).max) + 1;
        Delegation memory d = _delegation(_one(Action({ kind: unknown, data: "" })), executor, 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);

        vm.prank(executor);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidActionKind.selector);
        pair.executeFor(signer, d, sig);
    }

    function testFuzz_executeFor_unknownKind_reverts(uint8 kind) public {
        kind = uint8(bound(kind, uint8(type(IUniPoolPairCore.ActionKind).max) + 1, 255));
        Delegation memory d = _delegation(_one(Action({ kind: kind, data: "" })), executor, 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);

        vm.prank(executor);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidActionKind.selector);
        pair.executeFor(signer, d, sig);
    }

    function test_executeFor_deadlinePassed_reverts() public {
        uint256 id = _placeOrder(signer, _spotTick() - 4, false);
        Delegation memory d = _delegation(_one(_cancel(id, 0, recipient)), executor, 1, false);
        d.deadline = uint40(vm.getBlockTimestamp() - 1);
        bytes memory sig = _sign(SIGNER_PK, views, d);

        vm.prank(executor);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairDeadline.selector);
        pair.executeFor(signer, d, sig);
    }

    function test_executeFor_wrongExecutor_reverts() public {
        uint256 id = _placeOrder(signer, _spotTick() - 4, false);
        Delegation memory d = _delegation(_one(_cancel(id, 0, recipient)), executor, 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);

        vm.prank(mallory);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.executeFor(signer, d, sig);
    }

    function test_executeFor_zeroExecutorIsAnyone() public {
        uint256 id = _placeOrder(signer, _spotTick() - 4, false);
        Delegation memory d = _delegation(_one(_cancel(id, 0, address(0))), address(0), 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);
        uint256 signerBefore = token0.balanceOf(signer);
        uint256 malloryBefore = token0.balanceOf(mallory);

        vm.prank(mallory);
        pair.executeFor(signer, d, sig);

        assertEq(
            token0.balanceOf(signer) - signerBefore, SIZE, "anyone may submit an open delegation paying its signer"
        );
        assertEq(token0.balanceOf(mallory), malloryBefore, "the submitter gets nothing");
        assertTrue(_nonceUsed(signer, 1), "the nonce is consumed");
        _assertPoolNotShort();
    }

    function test_executeFor_unpinned_recipientNamingTheSignerRuns() public {
        uint256 lpAmount = _giveLp(signer, 1000e18);
        Delegation memory d = _delegation(_one(_burn(lpAmount, signer)), address(0), 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);
        uint256 signer0Before = token0.balanceOf(signer);
        uint256 signer1Before = token1.balanceOf(signer);
        uint256 mallory0Before = token0.balanceOf(mallory);

        vm.prank(mallory);
        pair.executeFor(signer, d, sig);

        assertEq(lpOf(address(pair)).balanceOf(signer), 0, "the signer's LP is burned");
        assertGt(token0.balanceOf(signer) - signer0Before, 0, "token0 paid to the signer");
        assertGt(token1.balanceOf(signer) - signer1Before, 0, "token1 paid to the signer");
        assertEq(token0.balanceOf(mallory), mallory0Before, "the submitter gets nothing");
        _assertPoolNotShort();
    }

    function test_executeFor_unpinned_actionWithoutARecipientRuns() public {
        LoanId[] memory ids = _openLoans(signer, 1);
        Action memory lend = _act(IUniPoolPairCore.ActionKind.LEND_COLLATERAL, abi.encode(ids[0]));
        Delegation memory d = _delegation(_one(lend), address(0), 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);

        vm.prank(mallory);
        pair.executeFor(signer, d, sig);

        assertTrue(views.getLoan(ids[0]).isLent, "the collateral is lent");
    }

    function test_executeFor_unpinned_cancelOrderToAThirdParty_reverts() public {
        uint256 id = _placeOrder(signer, _spotTick() - 4, false);

        _assertUnpinnedRefused(_cancel(id, 0, recipient));

        assertEq(views.getOrder(id).owner, signer, "the order still rests");
        assertEq(token0.balanceOf(recipient), 0, "nothing was paid");
    }

    function test_executeFor_unpinned_collectOrderToAThirdParty_reverts() public {
        int24 tick = _spotTick();
        uint256 id = _placeOrder(signer, tick, false);
        _fillAtTick(tick, 20e18);

        _assertUnpinnedRefused(_act(IUniPoolPairCore.ActionKind.COLLECT_ORDER, abi.encode(id, recipient)));

        assertEq(token1.balanceOf(recipient), 0, "nothing was collected");
    }

    function test_executeFor_unpinned_unlendSharesToAThirdParty_reverts() public {
        uint128 shares = _supply(signer);

        _assertUnpinnedRefused(_act(IUniPoolPairCore.ActionKind.UNLEND_SHARES, abi.encode(true, shares, recipient)));

        (, uint128 posShares,) = views.getSupplyPosition(signer, true);
        assertEq(posShares, shares, "the position is untouched");
    }

    function test_executeFor_unpinned_unlendAssetsToAThirdParty_reverts() public {
        uint128 shares = _supply(signer);

        _assertUnpinnedRefused(
            _act(IUniPoolPairCore.ActionKind.UNLEND_ASSETS, abi.encode(true, uint128(20e18), recipient))
        );

        (, uint128 posShares,) = views.getSupplyPosition(signer, true);
        assertEq(posShares, shares, "the position is untouched");
    }

    function test_executeFor_unpinned_repayToAThirdParty_reverts() public {
        LoanId[] memory ids = _openLoans(signer, 1);

        _assertUnpinnedRefused(_repay(ids[0], LOAN, recipient, false));

        assertEq(OwnedLoans.countActive(views, signer), 1, "the loan is still open");
        assertEq(token1.balanceOf(recipient), 0, "no collateral was released");
    }

    function test_executeFor_unpinned_transferLoanToAThirdParty_reverts() public {
        LoanId[] memory ids = _openLoans(signer, 1);

        _assertUnpinnedRefused(_act(IUniPoolPairCore.ActionKind.TRANSFER_LOAN, abi.encode(ids[0], recipient)));

        assertEq(views.getLoan(ids[0]).owner, signer, "the loan did not move");
    }

    function test_executeFor_unpinned_burnToAThirdParty_reverts() public {
        uint256 lpAmount = _giveLp(signer, 1000e18);

        _assertUnpinnedRefused(_burn(lpAmount, recipient));

        assertEq(lpOf(address(pair)).balanceOf(signer), lpAmount, "the LP is untouched");
    }

    function test_executeFor_unpinned_closeLiquidityToAThirdParty_reverts() public {
        int24 tick = _spotTick() - 4;
        vm.prank(signer);
        (uint128 shares,,) = pair.placeLiquidity(tick, SIZE, 0, 0, address(0));

        _assertUnpinnedRefused(
            _act(IUniPoolPairCore.ActionKind.CLOSE_LIQUIDITY, abi.encode(tick, uint256(1e18), recipient))
        );

        assertEq(views.getLiquidityPosition(signer, tick).shares, shares, "the position still holds its shares");
        assertEq(token0.balanceOf(recipient), 0, "nothing was paid");
    }

    function test_executeFor_unpinned_aLaterThirdPartyRecipientUndoesTheWholeBatch() public {
        uint256 lpAmount = _giveLp(signer, 1000e18);
        uint128 shares = _supply(signer);
        Action[] memory actions = new Action[](2);
        actions[0] = _burn(lpAmount, address(0));
        actions[1] = _act(IUniPoolPairCore.ActionKind.UNLEND_SHARES, abi.encode(true, shares, recipient));
        Delegation memory d = _delegation(actions, address(0), 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);

        vm.prank(mallory);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairDelegationUnpinned.selector);
        pair.executeFor(signer, d, sig);

        assertEq(lpOf(address(pair)).balanceOf(signer), lpAmount, "the first action was undone");
        assertFalse(_nonceUsed(signer, 1), "the nonce is untouched");
    }

    function testFuzz_executeFor_unpinned_anyRecipientButZeroOrTheSignerReverts(address to) public {
        vm.assume(to != address(0) && to != signer);
        uint128 shares = _supply(signer);

        _assertUnpinnedRefused(_act(IUniPoolPairCore.ActionKind.UNLEND_SHARES, abi.encode(true, shares, to)));
    }

    function test_executeFor_selfBatch_unpinnedStillPaysAThirdParty() public {
        uint256 id = _placeOrder(signer, _spotTick() - 4, false);
        Delegation memory d = _delegation(_one(_cancel(id, 0, recipient)), address(0), 1, false);

        vm.prank(signer);
        pair.executeFor(signer, d, "");

        assertEq(token0.balanceOf(recipient), SIZE, "the caller's own batch pays whoever it names");
    }

    function test_executeFor_reusableWithoutExecutor_reverts() public {
        uint256 id = _placeOrder(signer, _spotTick() - 4, false);
        Delegation memory d = _delegation(_one(_cancel(id, 0, recipient)), address(0), 1, true);
        bytes memory sig = _sign(SIGNER_PK, views, d);

        vm.prank(mallory);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairDelegationUnpinned.selector);
        pair.executeFor(signer, d, sig);
    }

    function test_executeFor_oneShot_replay_reverts() public {
        uint256 id = _placeOrder(signer, _spotTick() - 4, false);
        Delegation memory d = _delegation(_one(_cancel(id, 0, recipient)), executor, 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);

        vm.prank(executor);
        pair.executeFor(signer, d, sig);

        vm.prank(executor);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidNonce.selector);
        pair.executeFor(signer, d, sig);
    }

    function testFuzz_executeFor_oneShotConsumesItsNonce(uint256 nonce) public {
        uint256 id = _placeOrder(signer, _spotTick() - 4, false);
        Delegation memory d = _delegation(_one(_cancel(id, 0, recipient)), executor, nonce, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);

        vm.prank(executor);
        pair.executeFor(signer, d, sig);

        assertTrue(_nonceUsed(signer, nonce), "the nonce is consumed");
        vm.prank(executor);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidNonce.selector);
        pair.executeFor(signer, d, sig);
    }

    function test_executeFor_reusable_runsAgainUntilItsNonceIsInvalidated() public {
        int24 tick = _spotTick();
        uint256 id = _placeOrder(signer, tick, false);
        Action memory collect = _act(IUniPoolPairCore.ActionKind.COLLECT_ORDER, abi.encode(id, recipient));
        Delegation memory d = _delegation(_one(collect), executor, 300, true);
        bytes memory sig = _sign(SIGNER_PK, views, d);

        _fillAtTick(tick, 10e18);
        vm.prank(executor);
        pair.executeFor(signer, d, sig);
        uint256 afterFirst = token1.balanceOf(recipient);
        assertGt(afterFirst, 0, "the first claim paid");
        assertFalse(_nonceUsed(signer, 300), "a reusable delegation consumes no nonce");

        _fillAtTick(tick, 10e18);
        vm.prank(executor);
        pair.executeFor(signer, d, sig);
        assertGt(token1.balanceOf(recipient), afterFirst, "the second claim paid again");

        vm.prank(signer);
        pair.invalidateNonces(1, 1 << 44);
        _fillAtTick(tick, 10e18);
        vm.prank(executor);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidNonce.selector);
        pair.executeFor(signer, d, sig);
    }

    function test_executeFor_wrongSigner_reverts() public {
        uint256 id = _placeOrder(signer, _spotTick() - 4, false);
        Delegation memory d = _delegation(_one(_cancel(id, 0, recipient)), executor, 1, false);
        bytes memory sig = _sign(WRONG_PK, views, d);

        vm.prank(executor);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.executeFor(signer, d, sig);
    }

    function test_executeFor_malformedSignature_reverts() public {
        uint256 id = _placeOrder(signer, _spotTick() - 4, false);
        Delegation memory d = _delegation(_one(_cancel(id, 0, recipient)), executor, 1, false);

        vm.prank(executor);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.executeFor(signer, d, hex"01020304");
    }

    function test_executeFor_signatureOfAnotherPair_reverts() public {
        uint256 id = _placeOrder(signer, _spotTick() - 4, false);
        Delegation memory d = _delegation(_one(_cancel(id, 0, recipient)), executor, 1, false);
        bytes memory sig = _sign(SIGNER_PK, pair2, d);

        vm.prank(executor);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.executeFor(signer, d, sig);
    }

    function test_executeFor_tamperedAction_reverts() public {
        uint256 id = _placeOrder(signer, _spotTick() - 4, false);
        Delegation memory d = _delegation(_one(_cancel(id, 0, recipient)), executor, 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);
        d.actions[0] = _cancel(id, 0, mallory);

        vm.prank(executor);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.executeFor(signer, d, sig);
    }

    function test_executeFor_erc1271Wallet_signsByApprovingTheDigest() public {
        ApprovingWallet wallet = new ApprovingWallet();
        (uint256 id,) = pair.placeOrderTracked(true, _spotTick() - 4, SIZE, false, address(wallet));
        Delegation memory d = _delegation(_one(_cancel(id, 0, recipient)), executor, 1, false);

        vm.prank(executor);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.executeFor(address(wallet), d, hex"00");

        wallet.approveHash(views.hashDelegation(address(wallet), d));
        vm.prank(executor);
        pair.executeFor(address(wallet), d, hex"00");

        assertEq(token0.balanceOf(recipient), SIZE, "a contract wallet can sign");
    }

    function test_executeFor_selfBatch_emptySignature_runsForTheCallerWithNoCheck() public {
        int24 tick = _spotTick() - 4;
        uint256 first = _placeOrder(signer, tick, false);
        uint256 second = _placeOrder(signer, tick - 1, false);
        Action[] memory actions = new Action[](2);
        actions[0] = _cancel(first, 0, recipient);
        actions[1] = _cancel(second, 0, recipient);
        Delegation memory d = _delegation(actions, mallory, 5, false);
        d.deadline = uint40(vm.getBlockTimestamp() - 1);

        vm.prank(signer);
        pair.executeFor(signer, d, "");

        assertEq(token0.balanceOf(recipient), 2 * SIZE, "both orders cancelled to the recipient");
        assertFalse(_nonceUsed(signer, 5), "an own batch consumes no nonce");
    }

    function test_executeFor_emptySignature_nonSigner_reverts() public {
        uint256 id = _placeOrder(signer, _spotTick() - 4, false);
        Delegation memory d = _delegation(_one(_cancel(id, 0, recipient)), address(0), 1, false);

        vm.prank(mallory);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.executeFor(signer, d, "");
    }

    function test_executeFor_actionsRunInOrder() public {
        LoanId[] memory ids = _openLoans(signer, 1);
        Action[] memory actions = new Action[](2);
        actions[0] = _repay(ids[0], LOAN / 2, address(0), false);
        actions[1] = _act(IUniPoolPairCore.ActionKind.TRANSFER_LOAN, abi.encode(ids[0], recipient));
        Delegation memory d = _delegation(actions, executor, 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);

        vm.prank(executor);
        pair.executeFor(signer, d, sig);

        LoanInfo memory loan = views.getLoan(ids[0]);
        assertEq(loan.amount, LOAN / 2, "the repay ran first");
        assertEq(loan.owner, recipient, "then the transfer");
    }

    function test_executeFor_secondActionReverting_undoesTheFirst() public {
        LoanId[] memory ids = _openLoans(signer, 1);
        Action[] memory actions = new Action[](2);
        actions[0] = _act(IUniPoolPairCore.ActionKind.TRANSFER_LOAN, abi.encode(ids[0], recipient));
        actions[1] = _repay(ids[0], LOAN / 2, address(0), false);
        Delegation memory d = _delegation(actions, executor, 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);

        vm.prank(executor);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.executeFor(signer, d, sig);

        assertEq(views.getLoan(ids[0]).owner, signer, "the transfer was undone");
        assertEq(views.getLoan(ids[0]).amount, LOAN, "nothing repaid");
        assertFalse(_nonceUsed(signer, 1), "the nonce was rolled back");
    }

    function test_executeFor_loanReceiverCannotReenterAsTheSigner() public {
        uint256 id = _placeOrder(signer, _spotTick() - 4, false);
        LoanId[] memory ids = _openLoans(signer, 1);
        ReenteringLoanReceiver receiver = new ReenteringLoanReceiver(views);
        receiver.arm(id);
        Action memory move = _act(IUniPoolPairCore.ActionKind.TRANSFER_LOAN, abi.encode(ids[0], address(receiver)));
        Delegation memory d = _delegation(_one(move), executor, 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);

        vm.prank(executor);
        vm.expectRevert(ReentrancyGuardTransientUpgradeable.ReentrancyGuardReentrantCall.selector);
        pair.executeFor(signer, d, sig);

        assertEq(views.getOrder(id).owner, signer, "the order is untouched");
        assertEq(views.getLoan(ids[0]).owner, signer, "the loan is untouched");
    }

    function test_executeFor_repayCallbackCannotReenterAsTheSigner() public {
        uint256 id = _placeOrder(signer, _spotTick() - 4, false);
        LoanId[] memory ids = _openLoans(signer, 1);
        ReenteringExecutor reenterer = new ReenteringExecutor(views);
        reenterer.arm(id);
        Delegation memory d = _delegation(_one(_repay(ids[0], LOAN, address(0), false)), address(reenterer), 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);

        vm.expectRevert(ReentrancyGuardTransientUpgradeable.ReentrancyGuardReentrantCall.selector);
        reenterer.run(signer, d, sig);

        assertEq(views.getOrder(id).owner, signer, "the order is untouched");
        assertEq(views.getLoan(ids[0]).amount, LOAN, "nothing repaid");
    }

    function test_executeFor_actorDoesNotLeakIntoALaterDirectCall() public {
        int24 tick = _spotTick() - 4;
        uint256 first = _placeOrder(signer, tick, false);
        uint256 second = _placeOrder(signer, tick - 1, false);
        Sequencer sequencer = new Sequencer(views);
        Delegation memory d = _delegation(_one(_cancel(first, 0, recipient)), address(sequencer), 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);

        bytes4 directRevert = sequencer.run(signer, d, sig, second);

        assertEq(directRevert, IUniPoolPairCore.UniPoolPairOrderNotFound.selector, "the direct door saw the caller");
        assertEq(views.getOrder(first).owner, address(0), "the delegated cancel landed");
        assertEq(views.getOrder(second).owner, signer, "the direct cancel did not");
    }

    function test_executeFor_emptyBatch_clearsTheActor() public {
        uint256 id = _placeOrder(signer, _spotTick() - 4, false);
        Sequencer sequencer = new Sequencer(views);
        Delegation memory d = _delegation(new Action[](0), address(sequencer), 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);

        bytes4 directRevert = sequencer.run(signer, d, sig, id);

        assertEq(directRevert, IUniPoolPairCore.UniPoolPairOrderNotFound.selector, "the direct door saw the caller");
        assertEq(views.getOrder(id).owner, signer, "the order is untouched");
        assertTrue(_nonceUsed(signer, 1), "an empty one-shot batch still consumes its nonce");
    }

    function test_hashDelegation_matchesTheTypedDataEncoding() public view {
        Action[] memory actions = new Action[](2);
        actions[0] = _cancel(7, 0, recipient);
        actions[1] = _act(IUniPoolPairCore.ActionKind.CLOSE_LIQUIDITY, abi.encode(int16(7), uint256(1e18), recipient));
        Delegation memory d = _delegation(actions, executor, 42, true);

        bytes32[] memory leaves = new bytes32[](2);
        for (uint256 i; i < 2; ++i) {
            leaves[i] = keccak256(abi.encode(views.ACTION_TYPEHASH(), d.actions[i].kind, keccak256(d.actions[i].data)));
        }
        bytes32 structHash = keccak256(
            abi.encode(
                views.DELEGATION_TYPEHASH(),
                signer,
                keccak256(abi.encodePacked(leaves)),
                d.executor,
                d.nonce,
                d.deadline,
                d.reusable
            )
        );
        (, string memory name, string memory version, uint256 chainId, address verifyingContract,,) =
            pair.eip712Domain();
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes(name)),
                keccak256(bytes(version)),
                chainId,
                verifyingContract
            )
        );
        assertEq(
            views.hashDelegation(signer, d),
            MessageHashUtils.toTypedDataHash(domain, structHash),
            "the digest is the typed-data hash of the struct hash under the pair's domain"
        );
        assertEq(
            views.DELEGATION_TYPEHASH(),
            keccak256(
                "Delegation(address signer,Action[] actions,address executor,uint256 nonce,uint40 deadline,bool reusable)Action(uint8 kind,bytes data)"
            ),
            "delegation typehash"
        );
        assertEq(views.ACTION_TYPEHASH(), keccak256("Action(uint8 kind,bytes data)"), "action typehash");
    }

    function _fund(address who) internal {
        token0.mint(who, 1_000_000e18);
        token1.mint(who, 1_000_000e18);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _spotTick() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    function _placeOrder(address who, int24 tick, bool isLent) internal returns (uint256 id_) {
        vm.prank(who);
        (id_,) = pair.placeOrderTracked(true, tick, SIZE, isLent, address(0));
    }

    function _fillAtTick(int24 tick, uint128 amountIn) internal {
        vm.prank(taker);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker }));
    }

    function _supply(address who) internal returns (uint128 shares_) {
        vm.prank(who);
        (shares_,) = pair.lendAssets(true, SUPPLY, address(0));
    }

    function _openLoans(address who, uint256 n) internal returns (LoanId[] memory ids_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = views.getReserves();
        uint256 m0 = views.getInterestMultiplier0();
        uint256 yieldAcc = views.previewYieldAccumulator(true);
        int24 currentTick = views.calcTickAtPrice((r1 * 1e18) / r0, m0, yieldAcc, true);
        int24 liqTick = currentTick + views.getTickBuffer() + 4;

        LoanParams[] memory loanParams = new LoanParams[](n);
        for (uint256 i; i < n; ++i) {
            loanParams[i] = LoanParams({
                amountOut: LOAN, liquidationTick: liqTick + int16(int256(i)), maxCollateralIn: type(uint128).max
            });
        }
        vm.prank(who);
        (ids_,) = pair.borrowTracked(
            BorrowMultipleParams({ isToken0: true, loanParams: loanParams, owner: who, to: who, callbackData: "" })
        );
    }

    function _act(IUniPoolPairCore.ActionKind kind, bytes memory data) internal pure returns (Action memory a_) {
        a_ = Action({ kind: uint8(kind), data: data });
    }

    function _one(Action memory a) internal pure returns (Action[] memory actions_) {
        actions_ = new Action[](1);
        actions_[0] = a;
    }

    function _cancel(uint256 orderId, uint256 amountOut, address to) internal pure returns (Action memory a_) {
        a_ = _act(IUniPoolPairCore.ActionKind.CANCEL_ORDER, abi.encode(orderId, amountOut, false, to));
    }

    function _burn(uint256 lpAmount, address to) internal pure returns (Action memory a_) {
        a_ = _act(IUniPoolPairCore.ActionKind.BURN, abi.encode(lpAmount, to));
    }

    function _giveLp(address who, uint256 amount) internal returns (uint256 amount_) {
        IERC20 lpToken = lpOf(address(pair));
        vm.prank(lp);
        lpToken.transfer(who, amount);
        amount_ = amount;
    }

    function _repay(LoanId loanId, uint128 amount, address to, bool requireCash)
        internal
        view
        returns (Action memory a_)
    {
        a_ = _act(
            IUniPoolPairCore.ActionKind.REPAY,
            abi.encode(
                RepayParams({
                    loanId: loanId,
                    amount: amount,
                    to: to,
                    deadline: uint40(vm.getBlockTimestamp() + 1),
                    requireCash: requireCash,
                    callbackData: ""
                })
            )
        );
    }

    function _delegation(Action[] memory actions, address exec, uint256 nonce, bool reusable)
        internal
        view
        returns (Delegation memory d_)
    {
        d_ = Delegation({
            actions: actions,
            executor: exec,
            nonce: nonce,
            deadline: uint40(vm.getBlockTimestamp() + 1 days),
            reusable: reusable
        });
    }

    function _sign(uint256 pk, IUniPoolPair on, Delegation memory d) internal view returns (bytes memory sig_) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, on.hashDelegation(signer, d));
        sig_ = abi.encodePacked(r, s, v);
    }

    function _assertUnpinnedRefused(Action memory action) internal {
        Delegation memory d = _delegation(_one(action), address(0), 1, false);
        bytes memory sig = _sign(SIGNER_PK, views, d);

        vm.prank(mallory);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairDelegationUnpinned.selector);
        pair.executeFor(signer, d, sig);

        assertFalse(_nonceUsed(signer, 1), "the refused delegation left its nonce unused");
    }

    function _nonceUsed(address who, uint256 nonce) internal view returns (bool used_) {
        used_ = views.getNonceBitmap(who, nonce >> 8) & (1 << (nonce & 0xff)) != 0;
    }

    function _assertPoolNotShort() internal view {
        (uint256 r0, uint256 r1) = views.getReserves();
        assertGe(token0.balanceOf(address(pair)), r0, "token0 short of its reserve");
        assertGe(token1.balanceOf(address(pair)), r1, "token1 short of its reserve");
    }
}
