// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairState as State } from "../../src/libraries/UniPoolPairState.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairPriceSurfaceFixture } from "./UniPoolPairPriceSurfaceFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

contract UniPoolPairRepegDonateOneSidedTest is UniPoolPairPriceSurfaceFixture, BackingSurplusOracle {
    struct Donated {
        address donor;
        uint256 amount0;
        uint256 amount1;
        uint256 priceScaleOld;
        uint256 priceScaleNew;
        uint256 groups;
    }

    function setUp() public override {
        super.setUp();
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
    }

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = UniPoolPairFillHarness(address(pair));
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = isT0 ? token0 : token1;
    }

    function _assertSyncIsTheStoredGroup(Vm.Log memory log) internal view returns (uint256 group_) {
        bytes32 topic = log.topics[0];
        Surface memory stored = _surface();
        if (topic == IUniPoolPairCore.ReserveSync.selector) {
            (uint128 reserve0, uint128 reserve1, uint256 invariantD) = abi.decode(log.data, (uint128, uint128, uint256));
            assertEq(reserve0, stored.reserve0, "ReserveSync: reserve0");
            assertEq(reserve1, stored.reserve1, "ReserveSync: reserve1");
            assertEq(invariantD, stored.invariantD, "ReserveSync: invariant");
            return State.SYNC_RESERVE;
        }
        if (topic == IUniPoolPairCore.OracleSync.selector) {
            (uint256 priceScale, uint256 lastPrices, uint256 priceOracle, uint256 virtualPrice, uint256 xcpProfit,) =
                abi.decode(log.data, (uint256, uint256, uint256, uint256, uint256, uint256));
            assertEq(priceScale, stored.priceScale, "OracleSync: price scale");
            assertEq(lastPrices, stored.lastPrices, "OracleSync: held spot");
            assertEq(priceOracle, stored.priceOracle, "OracleSync: oracle");
            assertEq(virtualPrice, stored.virtualPrice, "OracleSync: virtual price");
            assertEq(xcpProfit, stored.xcpProfit, "OracleSync: xcpProfit");
            return State.SYNC_ORACLE;
        }
        if (topic == IUniPoolPairCore.SharesSync.selector) {
            bool isToken0 = uint256(log.topics[1]) == 1;
            (uint128 reserveShares,,) = abi.decode(log.data, (uint128, uint256, uint128));
            assertEq(reserveShares, (isToken0 ? pair.ledger0() : pair.ledger1()).reserveShares, "SharesSync: shares");
            return isToken0 ? State.SYNC_SHARES0 : State.SYNC_SHARES1;
        }
        if (topic == IUniPoolPairCore.AccrualSync.selector) return State.SYNC_ACCRUAL;
        if (topic == IUniPoolPairCore.FeeSync.selector) return State.SYNC_FEE;
        if (topic == IUniPoolPairCore.DebtSync.selector) {
            return uint256(log.topics[1]) == 1 ? State.SYNC_DEBT0 : State.SYNC_DEBT1;
        }
    }

    function _donateAndRead(uint256 amount0, uint256 amount1) internal returns (Donated memory donated_) {
        vm.recordLogs();
        assertTrue(_donate(amount0, amount1), "the donation committed the step");
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(_count(logs, IUniPoolPairCore.RepegDonated.selector), 1, "one donation is announced");
        assertEq(_count(logs, IUniPoolPairCore.RepegCommitted.selector), 1, "the donation funds a gated step");
        (, uint256 at) = _first(logs, IUniPoolPairCore.RepegDonated.selector);
        donated_.donor = address(uint160(uint256(logs[at].topics[1])));
        (donated_.amount0, donated_.amount1, donated_.priceScaleOld, donated_.priceScaleNew) =
            abi.decode(logs[at].data, (uint128, uint128, uint256, uint256));
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || !_isSync(logs[i].topics[0])) continue;
            assertGt(i, at, "a sync heartbeat precedes the donation's announcement");
            donated_.groups |= _assertSyncIsTheStoredGroup(logs[i]);
        }
    }

    function _assertAnnounced(Donated memory donated, uint256 amount0, uint256 amount1, Surface memory before)
        internal
        view
    {
        Surface memory after_ = _surface();
        assertEq(donated.donor, donor, "the donor");
        assertEq(donated.amount0, amount0, "the token0 amount");
        assertEq(donated.amount1, amount1, "the token1 amount");
        assertEq(donated.priceScaleOld, before.priceScale, "the scale before the donation");
        assertEq(donated.priceScaleNew, after_.priceScale, "the scale the donation committed");
        assertTrue(after_.priceScale != before.priceScale, "the donation moved the scale");
        assertEq(after_.reserve0, before.reserve0 + amount0, "the token0 donation joined the reserve");
        assertEq(after_.reserve1, before.reserve1 + amount1, "the token1 donation joined the reserve");
        assertEq(token0.balanceOf(donor), 0, "the donor keeps token0");
        assertEq(token1.balanceOf(donor), 0, "the donor keeps token1");
    }

    function test_repegDonate_aToken1DonationSyncsToken1SharesAndReportsTheScaleMove() public {
        pair.seedStarvedRepeg(8000, 4);
        RepegPreview memory v = _preview();
        assertLt(v.donation1, type(uint128).max, "a token1 donation funds the step");
        Surface memory before = _surface();

        Donated memory donated = _donateAndRead(0, v.donation1);

        _assertAnnounced(donated, 0, v.donation1, before);
        assertEq(donated.priceScaleNew, v.candidate, "the previewed step");
        assertLt(donated.priceScaleNew, donated.priceScaleOld, "the step follows the oracle down");
        assertEq(donated.groups, State.SYNC_RESERVE | State.SYNC_ORACLE | State.SYNC_SHARES1);
        _check("after a token1 donation");
    }

    function test_repegDonate_aToken0DonationSyncsToken0SharesAndReportsTheScaleMove() public {
        pair.seedStarvedRepeg(8000, 4);
        RepegPreview memory v = _preview();
        assertLt(v.donation0, type(uint128).max, "a token0 donation funds the step");
        Surface memory before = _surface();

        Donated memory donated = _donateAndRead(v.donation0, 0);

        _assertAnnounced(donated, v.donation0, 0, before);
        assertEq(donated.priceScaleNew, v.candidate, "the previewed step");
        assertEq(donated.groups, State.SYNC_RESERVE | State.SYNC_ORACLE | State.SYNC_SHARES0);
        _check("after a token0 donation");
    }

    function test_repegDonate_aTwoSidedDonationSyncsBothSharesGroupsAndReportsTheScaleMove() public {
        pair.seedStarvedRepeg(10_050, 1);
        RepegPreview memory v = _preview();
        assertTrue(v.available && !v.gatePassed, "the step needs a donation");
        Surface memory before = _surface();

        Donated memory donated = _donateAndRead(20_000e18, 10_000e18);

        _assertAnnounced(donated, 20_000e18, 10_000e18, before);
        assertEq(donated.priceScaleNew, v.candidate, "the previewed step");
        assertGt(donated.priceScaleNew, donated.priceScaleOld, "the step follows the oracle up");
        assertEq(donated.groups, State.SYNC_RESERVE | State.SYNC_ORACLE | State.SYNC_SHARES0 | State.SYNC_SHARES1);
        _check("after a two sided donation");
    }

    function test_repegDonate_aToken1DonationOneUnitShortMovesNothingAndTakesNothing() public {
        pair.seedStarvedRepeg(8000, 4);
        RepegPreview memory v = _preview();
        Surface memory before = _surface();
        token1.mint(donor, v.donation1 - 1);

        uint256 pairBalance = token1.balanceOf(address(pair));
        vm.prank(donor);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector);
        views.repegDonate(0, uint128(v.donation1 - 1));

        assertEq(token1.balanceOf(donor), v.donation1 - 1, "a refused donation took token1");
        assertEq(token1.balanceOf(address(pair)), pairBalance, "a refused donation reached the pair");
        Surface memory after_ = _surface();
        assertEq(after_.priceScale, before.priceScale);
        assertEq(after_.reserve1, before.reserve1);
        assertEq(after_.virtualPrice, before.virtualPrice);
    }
}
