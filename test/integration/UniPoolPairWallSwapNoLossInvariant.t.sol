// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPairWallSwapNoLossFixture } from "./UniPoolPairWallSwapNoLossFixture.t.sol";

contract UniPoolPairWallSwapNoLossHandler {
    UniPoolPairWallSwapNoLossInvariantBase internal immutable suite;

    constructor(UniPoolPairWallSwapNoLossInvariantBase suite_) {
        suite = suite_;
    }

    function swap(uint256 seed) external {
        suite.actSwap(seed);
    }

    function exit(uint256 seed) external {
        suite.actExit(seed);
    }

    function placeWalls(uint256 seed) external {
        try suite.actPlaceWalls(seed) { }
        catch (bytes memory err) {
            _onlyPanicsFail(err);
        }
    }

    function frontRun(uint256 seed) external {
        suite.actFrontRun(seed);
    }

    function wait(uint256 seed) external {
        suite.actWait(seed);
    }

    function _onlyPanicsFail(bytes memory err) internal pure {
        if (err.length >= 4 && bytes4(err) == bytes4(0x4e487b71)) {
            assembly ("memory-safe") {
                revert(add(err, 0x20), mload(err))
            }
        }
    }
}

abstract contract UniPoolPairWallSwapNoLossInvariantBase is UniPoolPairWallSwapNoLossFixture {
    UniPoolPairWallSwapNoLossHandler internal handler;
    uint256 public swaps;

    function _invariantShape() internal pure virtual returns (Shape memory s_);

    function setUp() public override {
        super.setUp();
        _openShape(_invariantShape());
        _walls(6, 20_000, false, true);
        _liquidityWalls(3, 10_000, true);
        handler = new UniPoolPairWallSwapNoLossHandler(this);
        targetContract(address(handler));
    }

    function actSwap(uint256 seed) external {
        pair.stabilize();
        bool isToken0Out = seed % 2 == 0;
        uint128 amountIn = _amount(seed >> 1, isToken0Out, 20);
        Coverage memory cov;
        _assertNoLoss(isToken0Out, amountIn, uint16(seed >> 200), _shapeName(_invariantShape()), cov);
        if (_otherSwap(amountIn, isToken0Out)) ++swaps;
        _check("after the campaign's swap");
    }

    function actExit(uint256 seed) external {
        pair.updateState();
        MakerBook memory b = _readBook();
        if (b.ids.length == 0) return;
        uint256 id = b.ids[seed % b.ids.length];
        if ((seed >> 8) % 2 == 0) _assertCashCancelPaysTheView(id);
        else _assertCollectPaysTheView(id);
        _check("after the campaign's exit");
    }

    function actPlaceWalls(uint256 seed) external {
        bool isToken0Out = seed % 2 == 0;
        uint256 n = bound(seed >> 8, 1, 8);
        uint256 units = bound(seed >> 16, 10, isToken0Out ? 60_000 : 30_000);
        if ((seed >> 40) % 3 == 0) _liquidityWalls(n, units, isToken0Out);
        else _walls(n, units, isToken0Out, (seed >> 48) % 2 == 0);
        _check("after the campaign's walls");
    }

    function actFrontRun(uint256 seed) external {
        bool isToken0Out = (seed >> 1) % 2 == 0;
        _otherSwap(uint128(bound(seed >> 8, 1, _reserveIn(isToken0Out) / 50 + 1)), isToken0Out);
        _check("after the campaign's front-run");
    }

    function actWait(uint256 seed) external {
        _nextBlock(bound(seed, 1, 1 days));
    }

    function invariant_neverShortOfBacking() public {
        _check("invariant");
    }
}

contract UniPoolPairWallSwapNoLossInvariantFinestFlattest is UniPoolPairWallSwapNoLossInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 17, curve: 0, fee: STATIC_FEE, decimals0: 18, decimals1: 18 });
    }
}

contract UniPoolPairWallSwapNoLossInvariantBasisPointConcentrated is UniPoolPairWallSwapNoLossInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 100, curve: 1, fee: MAKER_FEE, decimals0: 6, decimals1: 18 });
    }
}

contract UniPoolPairWallSwapNoLossInvariantFiveBasisPointWideGamma is UniPoolPairWallSwapNoLossInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 500, curve: 2, fee: UTILIZATION_FEE, decimals0: 6, decimals1: 6 });
    }
}

contract UniPoolPairWallSwapNoLossInvariantTenBasisPointDefault is UniPoolPairWallSwapNoLossInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 1000, curve: 4, fee: DYNAMIC_FEE, decimals0: 18, decimals1: 6 });
    }
}

contract UniPoolPairWallSwapNoLossInvariantThirtyBasisPointSteep is UniPoolPairWallSwapNoLossInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 3000, curve: 7, fee: MAKER_FEE, decimals0: 8, decimals1: 18 });
    }
}

contract UniPoolPairWallSwapNoLossInvariantOnePercentMostConcentrated is UniPoolPairWallSwapNoLossInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: 9, fee: STATIC_FEE, decimals0: 18, decimals1: 18 });
    }
}
