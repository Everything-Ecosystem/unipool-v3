// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ERC1967Utils } from "@openzeppelin-contracts-5/proxy/ERC1967/ERC1967Utils.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import {
    Action,
    BorrowMultipleParams,
    BorrowParams,
    Delegation,
    LoanId,
    LoanParams,
    RepayParams
} from "../../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { lpOf } from "../../utils/LPToken.sol";
import { LoanBook } from "../../utils/LoanBook.sol";
import { OwnedLoans } from "../../utils/LoanLists.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract UniPoolRouterSlotReadsTest is UniPoolRouterFixture {
    uint128 internal constant AMOUNT = 1000e18;
    uint128 internal constant ADD = 20_000e18;
    uint128 internal constant BORROW_AMOUNT = 5000e18;
    uint256 internal constant SLACK = 1e30;

    address internal user = makeAddr("user");

    function setUp() public override {
        super.setUp();
        token0.mint(user, 10_000_000e18);
        token1.mint(user, 10_000_000e18);
        vm.startPrank(user);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        token0.approve(address(permit2), type(uint256).max);
        token1.approve(address(permit2), type(uint256).max);
        vm.stopPrank();
    }

    function test_swapExactIn_transferFromAcrossTwoHops_readsNoRouterSlot() public {
        bytes memory input = abi.encode(
            uint256(AMOUNT),
            uint128(0),
            _path(address(token0), address(token1), address(tokenC)),
            user,
            IUniPoolModule.PaymentType.TransferFrom
        );
        uint256 tokenCBefore = tokenC.balanceOf(user);

        assertFalse(_executeReadsRouterSlot(user, Commands.UNIPOOL_SWAP_EXACT_IN, input), "router slot read");
        assertGt(tokenC.balanceOf(user), tokenCBefore, "the second hop paid out");
    }

    function test_swapExactIn_permit2_readsNoRouterSlot() public {
        bytes memory input = abi.encode(
            uint256(AMOUNT),
            uint128(0),
            _path(address(token0), address(token1)),
            user,
            IUniPoolModule.PaymentType.Permit2
        );
        uint256 token0Before = token0.balanceOf(user);

        assertFalse(_executeReadsRouterSlot(user, Commands.UNIPOOL_SWAP_EXACT_IN, input), "router slot read");
        assertEq(token0Before - token0.balanceOf(user), AMOUNT, "the input went through Permit2");
    }

    function test_addLiquidity_transferFrom_readsNoRouterSlot() public {
        bytes memory input = abi.encode(_addParams(), IUniPoolModule.PaymentType.TransferFrom);

        assertFalse(_executeReadsRouterSlot(user, Commands.UNIPOOL_ADD_LIQUIDITY, input), "router slot read");
        assertGt(lpOf(address(pair)).balanceOf(user), 0, "the mint landed");
    }

    function test_addLiquidity_permit2_pullsBothTokensThroughPermit2_readingNoRouterSlot() public {
        bytes memory input = abi.encode(_addParams(), IUniPoolModule.PaymentType.Permit2);
        uint256 token0Before = token0.balanceOf(user);
        uint256 token1Before = token1.balanceOf(user);

        assertFalse(_executeReadsRouterSlot(user, Commands.UNIPOOL_ADD_LIQUIDITY, input), "router slot read");
        assertGt(lpOf(address(pair)).balanceOf(user), 0, "the mint landed");
        assertGt(token0Before - token0.balanceOf(user), 0, "token0 was pulled");
        assertGt(token1Before - token1.balanceOf(user), 0, "token1 was pulled");
        assertEq(token0.balanceOf(address(router)), 0, "no token0 stays on the router");
        assertEq(token1.balanceOf(address(router)), 0, "no token1 stays on the router");
    }

    function test_removeLiquidity_transferFrom_readsNoRouterSlot() public {
        IERC20 lpToken = lpOf(address(pair));
        uint256 burned = lpToken.balanceOf(lp) / 10;
        vm.prank(lp);
        lpToken.approve(address(router), burned);
        bytes memory input = abi.encode(
            IUniPoolModule.RemoveLiquidityParams({
                pair: address(pair),
                tokenA: address(token0),
                tokenB: address(token1),
                liquidity: burned,
                amountAMin: 0,
                amountBMin: 0,
                to: lp
            }),
            IUniPoolModule.PaymentType.TransferFrom
        );
        uint256 lpBefore = lpToken.balanceOf(lp);

        assertFalse(_executeReadsRouterSlot(lp, Commands.UNIPOOL_REMOVE_LIQUIDITY, input), "router slot read");
        assertEq(lpBefore - lpToken.balanceOf(lp), burned, "the LP was burned");
    }

    function test_borrowMultiple_transferFrom_readsNoRouterSlot() public {
        BorrowParams memory single = _buildToken0Borrow(user, BORROW_AMOUNT, 6);
        LoanParams[] memory loans = new LoanParams[](1);
        loans[0] = single.loanParams;
        bytes memory input = abi.encode(
            address(pair),
            BorrowMultipleParams({ isToken0: true, loanParams: loans, owner: user, to: user, callbackData: "" }),
            IUniPoolModule.PaymentType.TransferFrom
        );

        assertFalse(_executeReadsRouterSlot(user, Commands.UNIPOOL_BORROW_MULTIPLE, input), "router slot read");
        assertEq(OwnedLoans.countActive(IUniPoolPair(address(pair)), user), 1, "the loan opened");
    }

    function test_executeFor_repayByTransferFrom_readsNoRouterSlot() public {
        (address alice, uint256 aliceKey) = makeAddrAndKey("alice");
        LoanId loanId = _openToken0Loan(alice, BORROW_AMOUNT, 6);
        token0.mint(alice, BORROW_AMOUNT);
        vm.prank(alice);
        token0.approve(address(router), type(uint256).max);
        Delegation memory d = _repayDelegation(alice, loanId);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(aliceKey, IUniPoolPair(address(pair)).hashDelegation(alice, d));
        bytes memory input =
            abi.encode(address(pair), d, abi.encodePacked(r, s, v), LoanBook.batchesFor(address(pair), d));

        assertFalse(_executeReadsRouterSlot(alice, Commands.UNIPOOL_EXECUTE_FOR, input), "router slot read");
        assertEq(OwnedLoans.countActive(IUniPoolPair(address(pair)), alice), 0, "the loan closed");
    }

    function test_lend_transferFrom_readsNoRouterSlot() public {
        bytes memory input = abi.encode(
            address(pair), true, uint256(AMOUNT), ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.TransferFrom
        );

        assertFalse(_executeReadsRouterSlot(user, Commands.UNIPOOL_LEND, input), "router slot read");
        (, uint128 shares,) = IUniPoolPair(address(pair)).getSupplyPosition(user, true);
        assertGt(shares, 0, "the supply landed");
    }

    function test_wrapThenUnwrapEth_readsNoRouterSlot() public {
        vm.deal(user, 1 ether);
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = abi.encode(ActionConstants.ADDRESS_THIS, ActionConstants.CONTRACT_BALANCE);
        inputs[1] = abi.encode(ActionConstants.MSG_SENDER, uint256(0));

        vm.record();
        vm.prank(user);
        LoanBook.routerExecute(
            router,
            abi.encodePacked(bytes1(uint8(Commands.WRAP_ETH)), bytes1(uint8(Commands.UNWRAP_ETH))),
            inputs,
            1 ether
        );

        assertFalse(_readsRouterSlot(), "router slot read");
        assertEq(user.balance, 1 ether, "the ETH came back");
    }

    function _executeReadsRouterSlot(address caller, uint256 command, bytes memory input)
        internal
        returns (bool readsRouterSlot_)
    {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = input;

        vm.record();
        vm.prank(caller);
        LoanBook.routerExecute(router, abi.encodePacked(bytes1(uint8(command))), inputs);
        readsRouterSlot_ = _readsRouterSlot();
    }

    function _readsRouterSlot() internal returns (bool readsRouterSlot_) {
        (bytes32[] memory reads,) = vm.accesses(address(router));
        assertGt(reads.length, 0, "the proxy's reads were recorded");
        for (uint256 i; i < reads.length; ++i) {
            if (reads[i] != ERC1967Utils.IMPLEMENTATION_SLOT) return true;
        }
    }

    function _addParams() internal view returns (IUniPoolModule.AddLiquidityParams memory params_) {
        params_ = IUniPoolModule.AddLiquidityParams({
            pair: address(pair),
            tokenA: address(token0),
            tokenB: address(token1),
            amountADesired: ADD,
            amountBDesired: ADD,
            amountAMin: 0,
            amountBMin: 0,
            vrAMaxDelta: SLACK,
            vrBMaxDelta: SLACK,
            to: user
        });
    }

    function _repayDelegation(address owner, LoanId loanId) internal view returns (Delegation memory d_) {
        Action[] memory actions = new Action[](1);
        actions[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.REPAY),
            data: abi.encode(
                RepayParams({
                    loanId: loanId,
                    amount: BORROW_AMOUNT,
                    to: owner,
                    deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                    requireCash: false,
                    callbackData: abi.encode(IUniPoolModule.PaymentType.TransferFrom, owner)
                })
            )
        });
        d_ = Delegation({
            actions: actions,
            executor: address(router),
            nonce: 0,
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            reusable: false
        });
    }
}
