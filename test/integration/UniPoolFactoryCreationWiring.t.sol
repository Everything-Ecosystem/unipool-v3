// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolLPToken } from "../../src/interfaces/IUniPoolLPToken.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolSupplyToken } from "../../src/interfaces/IUniPoolSupplyToken.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { beaconProxyCreationCode } from "../utils/DeployArtifact.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolFactoryCreationWiringTest is UniPoolPairFillFixture {
    uint128 internal constant GENESIS = 1_000_000e18;

    function _create(address tokenX, address tokenY) internal returns (IUniPoolPair created_) {
        token0.mint(owner, GENESIS);
        token1.mint(owner, GENESIS);
        (created_,) = factory.createPairWithConfig(
            tokenX, tokenY, OnePercentGrid.TIER, GENESIS, GENESIS, lp, defaultPairCreationConfig()
        );
    }

    function _onlyLogOf(Vm.Log[] memory logs, address emitter, bytes32 topic) internal pure returns (uint256 at_) {
        uint256 count;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics.length != 0 && logs[i].topics[0] == topic) {
                at_ = i;
                ++count;
            }
        }
        assertEq(count, 1, "the event is emitted exactly once");
    }

    function _pausedMaskLog(Vm.Log[] memory logs, address emitter, uint64 mask) internal pure returns (uint256 at_) {
        uint256 count;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != emitter || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] != IUniPoolPairCore.PausedMaskUpdated.selector) continue;
            if (abi.decode(logs[i].data, (uint64)) != mask) continue;
            at_ = i;
            ++count;
        }
        assertEq(count, 1, "the mask is announced exactly once");
    }

    function _proxyAddress(address beacon, bytes memory initializer, bytes32 salt)
        internal
        returns (address predicted_)
    {
        bytes32 initCodeHash = keccak256(abi.encodePacked(beaconProxyCreationCode(), abi.encode(beacon, initializer)));
        predicted_ = computeCreate2Address(salt, initCodeHash, address(factory));
    }

    function _lpTokenAddress(IUniPoolPair target, address tokenX, address tokenY, uint256 salt)
        internal
        returns (address predicted_)
    {
        predicted_ = _proxyAddress(
            factory.getLPTokenBeacon(),
            abi.encodeCall(IUniPoolLPToken.initialize, (target)),
            keccak256(abi.encode(tokenX, tokenY, salt))
        );
    }

    function _supplyTokenAddress(IUniPoolPair target, address tokenX, address tokenY, uint256 salt, bool isToken0)
        internal
        returns (address predicted_)
    {
        predicted_ = _proxyAddress(
            factory.getSupplyTokenBeacon(),
            abi.encodeCall(IUniPoolSupplyToken.initialize, (target, isToken0)),
            keccak256(abi.encode(tokenX, tokenY, salt, isToken0))
        );
    }

    function _assertSatellitesAtTheirSaltedAddresses(IUniPoolPair target, address tokenX, address tokenY, uint256 salt)
        internal
    {
        (address supplyToken0, address supplyToken1) = target.getSupplyTokens();
        assertEq(target.getLPToken(), _lpTokenAddress(target, tokenX, tokenY, salt), "LP token");
        assertEq(supplyToken0, _supplyTokenAddress(target, tokenX, tokenY, salt, true), "token0 supply token");
        assertEq(supplyToken1, _supplyTokenAddress(target, tokenX, tokenY, salt, false), "token1 supply token");
        assertEq(factory.getPairBySalt(tokenX, tokenY, salt), address(target), "the pair under that salt");
    }

    function test_createPairWithConfig_emitsPairCreatedBeforeTheWiringTheBaselineAndTheMint() public {
        token0.mint(owner, GENESIS);
        token1.mint(owner, GENESIS);
        vm.recordLogs();
        (IUniPoolPair created,) = factory.createPairWithConfig(
            address(token0), address(token1), OnePercentGrid.TIER, GENESIS, GENESIS, lp, defaultPairCreationConfig()
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();
        address emitter = address(created);

        uint256 createdAt = _onlyLogOf(logs, address(factory), IUniPoolFactory.PairCreated.selector);
        uint256 lpTokenSetAt = _onlyLogOf(logs, emitter, IUniPoolPairCore.LPTokenSet.selector);
        uint256 supplyTokensSetAt = _onlyLogOf(logs, emitter, IUniPoolPairCore.SupplyTokensSet.selector);
        uint256 gridSetAt = _onlyLogOf(logs, emitter, IUniPoolPairCore.TickGridSet.selector);
        uint256 openMaskAt = _pausedMaskLog(logs, emitter, 0);
        uint256 mintAt = _onlyLogOf(logs, emitter, IUniPoolPairCore.Mint.selector);
        uint256 pausedAt = _pausedMaskLog(logs, emitter, PairConstants.PAUSE_ALL);

        assertLt(createdAt, lpTokenSetAt, "PairCreated precedes the LP token wiring");
        assertLt(lpTokenSetAt, supplyTokensSetAt, "the LP token is wired before the supply tokens");
        assertLt(supplyTokensSetAt, gridSetAt, "the wiring precedes the baseline");
        assertLt(gridSetAt, openMaskAt, "the baseline opens on the grid and closes on the mask");
        assertLt(openMaskAt, mintAt, "the baseline precedes the genesis mint");
        assertLt(mintAt, pausedAt, "the pause follows the genesis mint");
        assertEq(pausedAt, logs.length - 1, "the paused mask is the last event of the creation");

        for (uint256 i; i < createdAt; ++i) {
            if (logs[i].emitter != emitter) continue;
            assertTrue(
                logs[i].topics[0] != IUniPoolPairCore.LPTokenSet.selector
                    && logs[i].topics[0] != IUniPoolPairCore.SupplyTokensSet.selector
                    && logs[i].topics[0] != IUniPoolPairCore.TickGridSet.selector
                    && logs[i].topics[0] != IUniPoolPairCore.FeesUpdated.selector,
                "no wiring or baseline event precedes PairCreated"
            );
        }
        for (uint256 i = gridSetAt; i <= openMaskAt; ++i) {
            assertEq(logs[i].emitter, emitter, "the baseline is one uninterrupted run of the pair's events");
        }
        assertEq(openMaskAt - gridSetAt + 1, 29, "the whole baseline sits between the grid and the mask");
    }

    function test_createPairWithConfig_wiringEventsCarryTheSatellitesThePairReads() public {
        token0.mint(owner, GENESIS);
        token1.mint(owner, GENESIS);
        vm.recordLogs();
        (IUniPoolPair created,) = factory.createPairWithConfig(
            address(token0), address(token1), OnePercentGrid.TIER, GENESIS, GENESIS, lp, defaultPairCreationConfig()
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();

        Vm.Log memory pairCreated = logs[_onlyLogOf(logs, address(factory), IUniPoolFactory.PairCreated.selector)];
        (address announced, uint24 tier, uint256 salt, uint256 totalPairs) =
            abi.decode(pairCreated.data, (address, uint24, uint256, uint256));
        assertEq(announced, address(created), "PairCreated names the pair");
        assertEq(tier, OnePercentGrid.TIER, "tier");
        assertEq(salt, 1, "the second generation of the couple");
        assertEq(totalPairs, 2, "total pairs");

        (address supplyToken0, address supplyToken1) = created.getSupplyTokens();
        assertEq(
            logs[_onlyLogOf(logs, address(created), IUniPoolPairCore.LPTokenSet.selector)].data,
            abi.encode(created.getLPToken()),
            "LPTokenSet"
        );
        assertEq(
            logs[_onlyLogOf(logs, address(created), IUniPoolPairCore.SupplyTokensSet.selector)].data,
            abi.encode(supplyToken0, supplyToken1),
            "SupplyTokensSet"
        );
        assertEq(address(IUniPoolSupplyToken(supplyToken0).getPair()), address(created), "token0 satellite's pair");
        assertEq(address(IUniPoolSupplyToken(supplyToken1).getPair()), address(created), "token1 satellite's pair");
        assertEq(address(IUniPoolLPToken(created.getLPToken()).getPair()), address(created), "LP token's pair");
        assertTrue(IUniPoolSupplyToken(supplyToken0).getIsToken0(), "token0 satellite's side");
        assertFalse(IUniPoolSupplyToken(supplyToken1).getIsToken0(), "token1 satellite's side");
    }

    function test_createPairWithConfig_deploysTheSatellitesAtTheirSaltedAddresses() public {
        _assertSatellitesAtTheirSaltedAddresses(IUniPoolPair(address(pair)), address(token0), address(token1), 0);

        IUniPoolPair second = _create(address(token0), address(token1));
        _assertSatellitesAtTheirSaltedAddresses(second, address(token0), address(token1), 1);

        IUniPoolPair reversed = _create(address(token1), address(token0));
        _assertSatellitesAtTheirSaltedAddresses(reversed, address(token1), address(token0), 2);
    }

    function test_createPairWithConfig_noSatelliteSharesAnAddressAcrossGenerations() public {
        IUniPoolPair second = _create(address(token0), address(token1));
        IUniPoolPair reversed = _create(address(token1), address(token0));
        IUniPoolPair[3] memory generations = [IUniPoolPair(address(pair)), second, reversed];

        address[12] memory deployed;
        for (uint256 i; i < 3; ++i) {
            (address supplyToken0, address supplyToken1) = generations[i].getSupplyTokens();
            deployed[4 * i] = address(generations[i]);
            deployed[4 * i + 1] = generations[i].getLPToken();
            deployed[4 * i + 2] = supplyToken0;
            deployed[4 * i + 3] = supplyToken1;
        }
        for (uint256 i; i < deployed.length; ++i) {
            assertGt(deployed[i].code.length, 0, "deployed");
            for (uint256 j = i + 1; j < deployed.length; ++j) {
                assertTrue(deployed[i] != deployed[j], "two deployments share an address");
            }
        }
    }
}
