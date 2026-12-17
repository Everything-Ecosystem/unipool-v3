// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolLPToken } from "../../src/UniPoolLPToken.sol";
import { UniPoolSupplyToken } from "../../src/UniPoolSupplyToken.sol";
import { IUniPoolLiquidityPositionManager } from "../../src/interfaces/IUniPoolLiquidityPositionManager.sol";
import { IUniPoolQuoter } from "../../src/interfaces/IUniPoolQuoter.sol";
import { IUniPoolRouter } from "../../src/interfaces/IUniPoolRouter.sol";
import {
    FlatStorageLayoutProbe,
    PROBE_ID,
    PROBE_OWNER,
    PROBE_TICK,
    StorageLayoutCheck
} from "../utils/StorageLayoutCheck.sol";

contract SupplyTokenStorageProbe is FlatStorageLayoutProbe {
    UniPoolSupplyToken.Storage internal _s;
    uint256 internal _end;

    function clear(bytes32 member) external {
        if (member == "pair") delete _s.pair;
        else if (member == "isToken0") delete _s.isToken0;
        else if (member == "decimals") delete _s.decimals;
        else revert UnknownMember(member);
    }

    function clearAll() external {
        delete _s;
    }

    function size() external pure returns (uint256 slots_) {
        assembly ("memory-safe") {
            slots_ := _end.slot
        }
    }
}

contract LPTokenStorageProbe is FlatStorageLayoutProbe {
    UniPoolLPToken.Storage internal _s;
    uint256 internal _end;

    function clear(bytes32 member) external {
        if (member == "pair") delete _s.pair;
        else if (member == "balances") delete _s.balances[PROBE_OWNER];
        else revert UnknownMember(member);
    }

    function clearAll() external {
        delete _s;
    }

    function size() external pure returns (uint256 slots_) {
        assembly ("memory-safe") {
            slots_ := _end.slot
        }
    }
}

contract RouterStorageProbe is FlatStorageLayoutProbe {
    IUniPoolRouter.Storage internal _s;
    uint256 internal _end;

    function clear(bytes32 member) external {
        if (member == "morpho") delete _s.morpho;
        else if (member == "enso") delete _s.enso;
        else if (member == "nordstern") delete _s.nordstern;
        else if (member == "kyber") delete _s.kyber;
        else revert UnknownMember(member);
    }

    function clearAll() external {
        delete _s;
    }

    function size() external pure returns (uint256 slots_) {
        assembly ("memory-safe") {
            slots_ := _end.slot
        }
    }
}

contract QuoterStorageProbe is FlatStorageLayoutProbe {
    IUniPoolQuoter.Storage internal _s;
    uint256 internal _end;

    function clear(bytes32 member) external {
        if (member == "factory") delete _s.factory;
        else revert UnknownMember(member);
    }

    function clearAll() external {
        delete _s;
    }

    function size() external pure returns (uint256 slots_) {
        assembly ("memory-safe") {
            slots_ := _end.slot
        }
    }
}

contract PositionManagerStorageProbe is FlatStorageLayoutProbe {
    IUniPoolLiquidityPositionManager.Storage internal _s;
    uint256 internal _end;

    function clear(bytes32 member) external {
        if (member == "factory") delete _s.factory;
        else if (member == "permit2") delete _s.permit2;
        else if (member == "lastTokenId") delete _s.lastTokenId;
        else if (member == "positions") delete _s.positions[PROBE_ID];
        else if (member == "tickShares") delete _s.tickShares[PROBE_OWNER][PROBE_TICK];
        else revert UnknownMember(member);
    }

    function clearAll() external {
        delete _s;
    }

    function size() external pure returns (uint256 slots_) {
        assembly ("memory-safe") {
            slots_ := _end.slot
        }
    }
}

contract PositionManagerPositionProbe is FlatStorageLayoutProbe {
    IUniPoolLiquidityPositionManager.Position internal _s;
    uint256 internal _end;

    function clear(bytes32 member) external {
        if (member == "pair") delete _s.pair;
        else if (member == "ticks") delete _s.ticks;
        else if (member == "ticks[1]") delete _s.ticks[1];
        else if (member == "legs") delete _s.legs[PROBE_TICK];
        else revert UnknownMember(member);
    }

    function clearAll() external {
        delete _s;
    }

    function size() external pure returns (uint256 slots_) {
        assembly ("memory-safe") {
            slots_ := _end.slot
        }
    }
}

contract PositionManagerLegProbe is FlatStorageLayoutProbe {
    IUniPoolLiquidityPositionManager.Leg internal _s;
    uint256 internal _end;

    function clear(bytes32 member) external {
        if (member == "shares") delete _s.shares;
        else if (member == "generation") delete _s.generation;
        else if (member == "index") delete _s.index;
        else revert UnknownMember(member);
    }

    function clearAll() external {
        delete _s;
    }

    function size() external pure returns (uint256 slots_) {
        assembly ("memory-safe") {
            slots_ := _end.slot
        }
    }
}

contract PositionManagerTickSharesProbe is FlatStorageLayoutProbe {
    IUniPoolLiquidityPositionManager.TickShares internal _s;
    uint256 internal _end;

    function clear(bytes32 member) external {
        if (member == "shares") delete _s.shares;
        else if (member == "generation") delete _s.generation;
        else revert UnknownMember(member);
    }

    function clearAll() external {
        delete _s;
    }

    function size() external pure returns (uint256 slots_) {
        assembly ("memory-safe") {
            slots_ := _end.slot
        }
    }
}

contract PeripheryStorageLayoutTest is StorageLayoutCheck {
    function test_storageLayout_supplyTokenKeepsEveryMemberWhereItIs() public {
        _open(new SupplyTokenStorageProbe(), "SupplyToken.Storage");
        _value("pair", 0, 0, 20);
        _value("isToken0", 0, 20, 1);
        _value("decimals", 0, 21, 1);
        _close(1);
    }

    function test_storageLayout_lpTokenKeepsEveryMemberWhereItIs() public {
        _open(new LPTokenStorageProbe(), "LPToken.Storage");
        _value("pair", 0, 0, 20);
        _mapping("balances", _at(1, PROBE_OWNER), 1, 32);
        _close(2);
    }

    function test_storageLayout_routerKeepsEveryMemberWhereItIs() public {
        _open(new RouterStorageProbe(), "Router.Storage");
        _value("morpho", 0, 0, 20);
        _value("enso", 1, 0, 20);
        _value("nordstern", 2, 0, 20);
        _value("kyber", 3, 0, 20);
        _close(4);
    }

    function test_storageLayout_quoterKeepsEveryMemberWhereItIs() public {
        _open(new QuoterStorageProbe(), "Quoter.Storage");
        _value("factory", 0, 0, 20);
        _close(1);
    }

    function test_storageLayout_positionManagerKeepsEveryMemberWhereItIs() public {
        _open(new PositionManagerStorageProbe(), "PositionManager.Storage");
        _value("factory", 0, 0, 20);
        _value("permit2", 1, 0, 20);
        _value("lastTokenId", 2, 0, 32);
        _mapping("positions", _at(3, PROBE_ID), 2, 20);
        _mapping("tickShares", _at(_at(4, PROBE_OWNER), PROBE_TICK), 1, 24);
        _close(5);
    }

    function test_storageLayout_positionManagerMappedStructsKeepEveryMemberWhereItIs() public {
        PositionManagerPositionProbe position = new PositionManagerPositionProbe();
        _open(position, "PositionManager.Position");
        _value("pair", 0, 0, 20);
        _dynamic("ticks", 1);
        vm.store(address(position), bytes32(uint256(1)), bytes32(uint256(2)));
        _element("ticks[1]", uint256(keccak256(abi.encode(uint256(1)))), 3, 3);
        vm.store(address(position), bytes32(uint256(1)), bytes32(0));
        _mapping("legs", _at(2, PROBE_TICK), 1, 28);
        _close(3);

        _open(new PositionManagerLegProbe(), "PositionManager.Leg");
        _value("shares", 0, 0, 16);
        _value("generation", 0, 16, 8);
        _value("index", 0, 24, 4);
        _close(1);

        _open(new PositionManagerTickSharesProbe(), "PositionManager.TickShares");
        _value("shares", 0, 0, 16);
        _value("generation", 0, 16, 8);
        _close(1);
    }
}
