// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Lock } from "@uniswap-universal-router-2/contracts/base/Lock.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { LoanBook } from "../../utils/LoanBook.sol";
import { MaliciousAggregator } from "./utils/Mocks.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract AggregatorReentrancyTest is UniPoolRouterFixture {
    bytes internal constant NORDSTERN = abi.encodePacked(bytes1(uint8(Commands.NORDSTERN_SWAP)));

    address internal attacker = makeAddr("attacker");
    MaliciousAggregator internal malicious;

    function setUp() public override {
        super.setUp();
        malicious = new MaliciousAggregator();
        router.setNordstern(address(malicious));
        malicious.arm(address(router), address(token1), attacker);
        token0.mint(address(router), 10e18);
        token1.mint(address(router), 20e18);
    }

    function test_nordsternSwap_maliciousAggregatorReentrancyIsRefusedAndTheBatchEndsUntouched() public {
        uint256 routerToken0Before = token0.balanceOf(address(router));
        uint256 routerToken1Before = token1.balanceOf(address(router));

        bytes memory data = abi.encodeCall(MaliciousAggregator.attack, ());
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(token0), address(token1), uint256(0), data);

        vm.prank(trader);
        LoanBook.routerExecute(router, NORDSTERN, inputs);

        assertEq(malicious.executeError(), Lock.ContractLocked.selector, "reentrant execute was refused");
        assertEq(
            malicious.flashCallbackError(),
            IUniPoolRouter.RouterUnexpectedFlashCallback.selector,
            "the uninvited flash callback was refused"
        );
        assertEq(
            malicious.morphoCallbackError(),
            IUniPoolRouter.RouterUnexpectedFlashCallback.selector,
            "the uninvited morpho callback was refused"
        );
        assertEq(
            malicious.mintCallbackError(),
            IUniPoolModule.UniPoolModuleInvalidPair.selector,
            "the mint callback impersonation was refused"
        );
        assertEq(
            malicious.borrowCallbackError(),
            IUniPoolModule.UniPoolModuleInvalidPair.selector,
            "the borrow callback impersonation was refused"
        );
        assertEq(
            malicious.repayCallbackError(),
            IUniPoolModule.UniPoolModuleInvalidPair.selector,
            "the repay callback impersonation was refused"
        );
        assertEq(
            malicious.swapCallbackError(),
            IUniPoolModule.UniPoolModuleInvalidPair.selector,
            "the swap callback impersonation was refused"
        );
        assertFalse(malicious.stoleOtherBalance(), "no unrelated balance was ever spent");

        assertEq(token0.balanceOf(attacker), 0, "the attacker received no token0");
        assertEq(token1.balanceOf(attacker), 0, "the attacker received no token1");
        assertEq(token0.balanceOf(address(router)), routerToken0Before, "the router's token0 is untouched");
        assertEq(token1.balanceOf(address(router)), routerToken1Before, "the router's token1 is untouched");
        assertEq(token0.allowance(address(router), address(malicious)), 0, "the swap's own approval was reset");
    }
}
