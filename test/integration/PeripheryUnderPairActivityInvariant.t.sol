// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { WETH9 } from "@aave-v3/contracts/dependencies/weth/WETH9.sol";
import { IERC4626 } from "@openzeppelin-contracts-5/interfaces/IERC4626.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { Vm, console } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { Commands } from "../../src/UniPoolRouter/Commands.sol";
import { UniPoolRouter } from "../../src/UniPoolRouter/UniPoolRouter.sol";
import { UniPoolSupplyToken } from "../../src/UniPoolSupplyToken.sol";
import {
    Action,
    Delegation,
    InterestParams,
    LiquidationResult,
    PairCreationConfig,
    PairToken
} from "../../src/UniPoolTypes.sol";
import { UniPoolMorphoSupplyAdapter } from "../../src/adapters/morpho/UniPoolMorphoSupplyAdapter.sol";
import { UniPoolMorphoSupplyAdapterFactory } from "../../src/adapters/morpho/UniPoolMorphoSupplyAdapterFactory.sol";
import { IMorphoVaultV2 } from "../../src/interfaces/IMorphoVaultV2.sol";
import { IMorphoVaultV2Factory } from "../../src/interfaces/IMorphoVaultV2Factory.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolModule } from "../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolRouter } from "../../src/interfaces/IUniPoolRouter.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { deployUniPoolMorphoSupplyAdapterFactory } from "../utils/MorphoSupplyAdapter.sol";
import { defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deployRouter } from "../utils/RouterProxy.sol";
import { VaultV2 } from "../vendor/morpho-vault-v2/VaultV2.sol";
import { VaultV2Factory } from "../vendor/morpho-vault-v2/VaultV2Factory.sol";
import { MAX_MAX_RATE, WAD as VAULT_WAD } from "../vendor/morpho-vault-v2/libraries/ConstantsLib.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { SupplyShareHandler } from "./UniPoolPairSupplyShareAccountingInvariant.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { MockAggregator, MockPermit2 } from "./UniPoolRouter/utils/Mocks.sol";

struct DoorFrame {
    bool isToken0;
    bool atMax;
    bool unsettled;
    address owner;
    address payer;
    address sender;
    address receiver;
    uint256 amount;
    uint256 preview;
    uint256 shares;
    uint256 supply;
    uint256 cash;
    uint256 pairCash;
    uint256 real0;
    uint256 real1;
}

struct MoveFrame {
    bool isToken0;
    address from;
    address to;
    uint128 rawFrom;
    uint128 sharesFrom;
    uint128 rawTo;
    uint128 sharesTo;
    uint128 supplyBalance;
    uint256 supply;
}

struct VaultFrame {
    bool isToken0;
    uint256 idle;
    uint256 real;
}

contract PeripheryUnderPairActivityHandler is SupplyShareHandler {
    uint256 internal constant ENTRY_CAP = 400e18;
    uint256 internal constant VAULT_DEPOSIT_CAP = 600e18;
    uint256 internal constant KEEPER_TICKS = 400;
    address public constant SPENDER = address(0x5E4D);
    address public constant DEPOSITOR = address(0xDE90);

    IUniPoolRouter internal _router;
    uint256 internal _routerUserKey;
    uint256 internal _nonce;
    mapping(bool => UniPoolSupplyToken) internal _satellites;
    mapping(bool => VaultV2) internal _vaults;
    mapping(bool => UniPoolMorphoSupplyAdapter) internal _adapters;
    address[] internal _holders;

    address public routerUser;
    mapping(address => mapping(bool => uint256)) public movedIn;
    mapping(address => mapping(bool => uint256)) public movedOut;
    mapping(bool => uint256) public countedShares;
    mapping(bool => uint256) public giftedShares;
    mapping(bool => uint256) public settledValue;
    mapping(bool => uint256) public realAssetsFloor;

    uint256 public numDeposits;
    uint256 public numMints;
    uint256 public numWithdrawals;
    uint256 public numRedemptions;
    uint256 public numTransfers;
    uint256 public numTransfersFrom;
    uint256 public numZeroTransfers;
    uint256 public numTransfersRefused;
    uint256 public numSpenderExits;
    uint256 public numGifts;
    uint256 public numRouterLends;
    uint256 public numRouterUnlends;
    uint256 public numRouterSweptUnlends;
    uint256 public numVaultDeposits;
    uint256 public numVaultWithdrawals;
    uint256 public numAllocations;
    uint256 public numDeallocations;
    uint256 public numForcedDeallocations;
    uint256 public numSettlements;
    uint256 public numKeeperPasses;
    uint256 public numKeeperLiquidations;
    uint256 public numParkedPasses;
    uint256 public numEntriesClosed;
    uint256 public numDustEntriesRefused;
    uint256 public numExitsClosed;
    uint256 public numExitsAtTheMax;
    uint256 public numExitsUnderTheBalance;
    uint256 public numExitsRefusedBelowTheMax;
    uint256 public numAllocationsClosed;
    uint256 public numDeallocationsClosed;
    uint256 public numDeferredDeallocations;
    uint256 public numDoorsOverALiquidation;
    uint256 public numDoorsOverUnsettledInterest;

    constructor(UniPoolPairFillHarness harness, MockERC20 mockToken0, MockERC20 mockToken1, IUniPoolRouter router)
        SupplyShareHandler(harness, mockToken0, mockToken1)
    {
        _router = router;
        (routerUser, _routerUserKey) = makeAddrAndKey("periphery router user");
        (address supply0, address supply1) = ip.getSupplyTokens();
        _satellites[true] = UniPoolSupplyToken(supply0);
        _satellites[false] = UniPoolSupplyToken(supply1);
        for (uint256 i; i < suppliers.length; ++i) {
            _holders.push(suppliers[i]);
            _approveBoth(suppliers[i], supply0, supply1);
        }
        token0.mint(routerUser, 1e30);
        token1.mint(routerUser, 1e30);
        _approveBoth(routerUser, address(router), address(router));
        token0.mint(DEPOSITOR, 1e30);
        token1.mint(DEPOSITOR, 1e30);
        _holders.push(routerUser);
        _holders.push(address(this));
        _holders.push(address(router));
    }

    function wireVault(bool isToken0, VaultV2 vault, UniPoolMorphoSupplyAdapter adapter) external {
        _vaults[isToken0] = vault;
        _adapters[isToken0] = adapter;
        _holders.push(address(adapter));
        vm.prank(DEPOSITOR);
        _token(isToken0).approve(address(vault), type(uint256).max);
    }

    function holderCount() external view returns (uint256 count_) {
        count_ = _holders.length;
    }

    function holderAt(uint256 i) external view returns (address holder_) {
        holder_ = _holders[i];
    }

    function expectedShares(address holder, bool isToken0) external view returns (uint256 shares_) {
        shares_ = creditedShares[holder][isToken0] + movedIn[holder][isToken0] - burnedShares[holder][isToken0]
            - movedOut[holder][isToken0];
    }

    function s_deposit(uint256 callerSeed, uint256 receiverSeed, bool isToken0, uint256 amountSeed) external act {
        UniPoolSupplyToken satellite = _satellites[isToken0];
        address caller = _actor(callerSeed);
        address receiver = _receiver(receiverSeed, isToken0);
        uint256 max = satellite.maxDeposit(receiver);
        if (max == 0) {
            numEntriesClosed++;
            return;
        }
        DoorFrame memory f = _doorFrame(isToken0, receiver, caller);
        f.amount = bound(amountSeed, 1, FixedPointMathLib.min(max, ENTRY_CAP));
        f.preview = satellite.previewDeposit(f.amount);
        if (f.preview == 0) {
            vm.prank(caller);
            vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
            satellite.deposit(f.amount, receiver);
            vm.getRecordedLogs();
            numDustEntriesRefused++;
            return;
        }
        vm.prank(caller);
        uint256 shares = satellite.deposit(f.amount, receiver);
        assertEq(shares, f.preview, "deposit: the mint is not previewDeposit");
        _settleEntry(f, f.amount, shares);
        numDeposits++;
    }

    function s_mint(uint256 callerSeed, uint256 receiverSeed, bool isToken0, uint256 sharesSeed) external act {
        UniPoolSupplyToken satellite = _satellites[isToken0];
        address caller = _actor(callerSeed);
        address receiver = _receiver(receiverSeed, isToken0);
        uint256 max = satellite.maxMint(receiver);
        if (max == 0) {
            numEntriesClosed++;
            return;
        }
        DoorFrame memory f = _doorFrame(isToken0, receiver, caller);
        f.amount = bound(sharesSeed, 1, FixedPointMathLib.min(max, ENTRY_CAP));
        f.preview = satellite.previewMint(f.amount);
        vm.prank(caller);
        uint256 assets = satellite.mint(f.amount, receiver);
        assertEq(assets, f.preview, "mint: the charge is not previewMint");
        _settleEntry(f, assets, f.amount);
        numMints++;
    }

    function s_withdraw(uint256 ownerSeed, uint256 receiverSeed, bool isToken0, uint256 amountSeed, bool bySpender)
        external
        act
    {
        UniPoolSupplyToken satellite = _satellites[isToken0];
        address owner = _actor(ownerSeed);
        uint256 max = satellite.maxWithdraw(owner);
        uint256 worth = satellite.convertToAssets(satellite.balanceOf(owner));
        assertLe(max, worth, "maxWithdraw: above what the owner's shares are worth");
        if (max == 0) {
            numExitsClosed++;
            return;
        }
        if (max < worth) numExitsUnderTheBalance++;
        DoorFrame memory f = _doorFrame(isToken0, owner, _actor(receiverSeed));
        f.atMax = amountSeed % 3 == 0;
        f.amount = f.atMax ? max : bound(amountSeed, 1, max);
        f.preview = satellite.previewWithdraw(f.amount);
        f.sender = _exitCaller(satellite, owner, f.preview, bySpender);
        vm.prank(f.sender);
        try satellite.withdraw(f.amount, f.receiver, owner) returns (uint256 burned) {
            assertEq(burned, f.preview, "withdraw: the burn is not previewWithdraw");
            _settleExit(f, f.amount, burned);
            numWithdrawals++;
        } catch (bytes memory err) {
            _acceptExitGateBelowTheMax(err, f.atMax);
        }
    }

    function s_redeem(uint256 ownerSeed, uint256 receiverSeed, bool isToken0, uint256 sharesSeed, bool bySpender)
        external
        act
    {
        UniPoolSupplyToken satellite = _satellites[isToken0];
        address owner = _actor(ownerSeed);
        uint256 max = satellite.maxRedeem(owner);
        uint256 held = satellite.balanceOf(owner);
        assertLe(max, held, "maxRedeem: above the owner's shares");
        if (max == 0) {
            numExitsClosed++;
            return;
        }
        if (max < held) numExitsUnderTheBalance++;
        DoorFrame memory f = _doorFrame(isToken0, owner, _actor(receiverSeed));
        f.atMax = sharesSeed % 3 == 0;
        f.amount = f.atMax ? max : bound(sharesSeed, 1, max);
        f.preview = satellite.previewRedeem(f.amount);
        f.sender = _exitCaller(satellite, owner, f.amount, bySpender);
        vm.prank(f.sender);
        try satellite.redeem(f.amount, f.receiver, owner) returns (uint256 assets) {
            assertEq(assets, f.preview, "redeem: the payout is not previewRedeem");
            _settleExit(f, assets, f.amount);
            numRedemptions++;
        } catch (bytes memory err) {
            _acceptExitGateBelowTheMax(err, f.atMax);
        }
    }

    function s_transfer(uint256 fromSeed, uint256 toSeed, bool isToken0, uint256 sharesSeed, bool viaAllowance)
        external
        act
    {
        UniPoolSupplyToken satellite = _satellites[isToken0];
        MoveFrame memory m = _moveFrame(isToken0, _actor(fromSeed), _receiver(toSeed, isToken0));
        if (m.to == m.from) return;
        DoorFrame memory f = _doorFrame(isToken0, m.from, m.to);
        uint256 value =
            sharesSeed % 4 == 0 ? m.sharesFrom : sharesSeed % 4 == 1 ? 0 : bound(sharesSeed, 0, m.sharesFrom);
        if (viaAllowance) {
            vm.prank(m.from);
            satellite.approve(SPENDER, value);
        }
        vm.prank(viaAllowance ? SPENDER : m.from);
        (bool ok,) = address(satellite)
            .call(
                viaAllowance
                    ? abi.encodeCall(IERC20.transferFrom, (m.from, m.to, value))
                    : abi.encodeCall(IERC20.transfer, (m.to, value))
            );
        if (!ok) {
            _refuseMove(m, value);
            if (viaAllowance) {
                vm.prank(m.from);
                satellite.approve(SPENDER, 0);
            }
        } else {
            if (viaAllowance) {
                assertEq(satellite.allowance(m.from, SPENDER), 0, "transferFrom: the allowance is not spent");
                numTransfersFrom++;
            }
            _settleMove(m, value);
        }
        _assertAdaptersUnmoved(f);
    }

    function r_lend(uint256 ownerSeed, bool isToken0, uint256 amountSeed) external act {
        uint256 max = ip.getMaxLendAssets(isToken0);
        if (max == 0) {
            numEntriesClosed++;
            return;
        }
        address owner = ownerSeed % 2 == 0 ? routerUser : _actor(ownerSeed);
        DoorFrame memory f = _doorFrame(isToken0, owner, routerUser);
        f.sender = address(_router);
        f.amount = bound(amountSeed, 1, FixedPointMathLib.min(max, ENTRY_CAP));
        f.preview = _satellites[isToken0].previewDeposit(f.amount);
        if (f.preview == 0) return;
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(
            address(pair),
            isToken0,
            f.amount,
            owner == routerUser ? ActionConstants.MSG_SENDER : owner,
            IUniPoolModule.PaymentType.TransferFrom
        );
        vm.prank(routerUser);
        _router.execute(abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_LEND))), inputs);
        _settleEntry(f, f.amount, f.preview);
        _assertRouterKeepsNothing();
        numRouterLends++;
    }

    function r_unlend(bool isToken0, uint256 amountSeed, bool byShares, bool throughTheRouter) external act {
        uint256 max =
            byShares ? ip.getMaxUnlendShares(routerUser, isToken0) : ip.getMaxUnlendAssets(routerUser, isToken0);
        if (max == 0) {
            numExitsClosed++;
            return;
        }
        DoorFrame memory f = _doorFrame(isToken0, routerUser, routerUser);
        f.sender = address(_router);
        if (throughTheRouter) f.receiver = address(_router);
        f.atMax = amountSeed % 3 == 0;
        f.amount = f.atMax ? max : bound(amountSeed, 1, max);
        f.preview =
            byShares ? _satellites[isToken0].previewRedeem(f.amount) : _satellites[isToken0].previewWithdraw(f.amount);
        (bytes memory commands, bytes[] memory inputs) = _unlendBatch(isToken0, f.amount, byShares, throughTheRouter);
        vm.prank(routerUser);
        try _router.execute(commands, inputs) {
            if (byShares) _settleExit(f, f.preview, f.amount);
            else _settleExit(f, f.amount, f.preview);
            _assertRouterKeepsNothing();
            numRouterUnlends++;
            if (throughTheRouter) numRouterSweptUnlends++;
        } catch (bytes memory err) {
            _acceptExitGateBelowTheMax(_routerFailure(err), f.atMax);
        }
    }

    function v_deposit(bool isToken0, uint256 amountSeed) external act {
        VaultV2 vault = _vaults[isToken0];
        MockERC20 token = _token(isToken0);
        uint256 assets = bound(amountSeed, 1e6, VAULT_DEPOSIT_CAP);
        DoorFrame memory f = _doorFrame(isToken0, DEPOSITOR, DEPOSITOR);
        uint256 idle = token.balanceOf(address(vault));
        uint256 held = vault.balanceOf(DEPOSITOR);
        vm.prank(DEPOSITOR);
        uint256 shares = vault.deposit(assets, DEPOSITOR);
        assertEq(token.balanceOf(address(vault)) - idle, assets, "vault deposit: idle cash did not rise by the assets");
        assertEq(vault.balanceOf(DEPOSITOR) - held, shares, "vault deposit: the depositor is not credited the shares");
        _takeLogs();
        _assertAdaptersUnmoved(f);
        numVaultDeposits++;
    }

    function v_withdraw(bool isToken0, uint256 amountSeed) external act {
        VaultV2 vault = _vaults[isToken0];
        MockERC20 token = _token(isToken0);
        uint256 idle = token.balanceOf(address(vault));
        uint256 max = FixedPointMathLib.min(idle, vault.previewRedeem(vault.balanceOf(DEPOSITOR)));
        if (max == 0) {
            numExitsClosed++;
            return;
        }
        uint256 assets = bound(amountSeed, 1, max);
        DoorFrame memory f = _doorFrame(isToken0, DEPOSITOR, DEPOSITOR);
        vm.prank(DEPOSITOR);
        vault.withdraw(assets, DEPOSITOR, DEPOSITOR);
        assertEq(token.balanceOf(DEPOSITOR) - f.cash, assets, "vault withdraw: the depositor is not paid the assets");
        assertEq(idle - token.balanceOf(address(vault)), assets, "vault withdraw: idle cash did not fall by the assets");
        _takeLogs();
        _assertAdaptersUnmoved(f);
        numVaultWithdrawals++;
    }

    function v_allocate(bool isToken0, uint256 amountSeed) external act {
        VaultFrame memory f = _vaultFrame(isToken0);
        uint256 max = FixedPointMathLib.min(f.idle, ip.getMaxLendAssets(isToken0));
        if (max == 0) {
            numAllocationsClosed++;
            return;
        }
        uint256 assets = bound(amountSeed, 1, max);
        uint256 minted = _satellites[isToken0].previewDeposit(assets);
        if (minted == 0) {
            numAllocationsClosed++;
            return;
        }
        _vaults[isToken0].allocate(address(_adapters[isToken0]), abi.encode(ip), assets);
        countedShares[isToken0] += minted;
        uint256 real = _settleVaultFlow(f);
        uint256 idle = _token(isToken0).balanceOf(address(_vaults[isToken0]));
        assertEq(f.idle - idle, assets, "allocate: idle cash did not fall by the assets");
        assertGe(real, f.real, "allocate: the position value fell");
        assertLe(real - f.real, assets, "allocate: the position value rose by more than the assets");
        assertGe(
            real - f.real + SupplyIndex._toUnderlying(1, _index(isToken0)) + 1,
            assets,
            "allocate: the entry cost more than one share's price"
        );
        numAllocations++;
    }

    function v_deallocate(bool isToken0, uint256 amountSeed, bool forced) external act {
        UniPoolMorphoSupplyAdapter adapter = _adapters[isToken0];
        VaultFrame memory f = _vaultFrame(isToken0);
        uint256 deliverable = adapter.deliverableAssets(ip);
        assertLe(deliverable, f.real, "adapter: the deliverable exceeds realAssets");
        if (deliverable < f.real) numDeferredDeallocations++;
        if (deliverable == 0) {
            numDeallocationsClosed++;
            return;
        }
        bool atMax = amountSeed % 3 == 0;
        uint256 assets = atMax ? deliverable : bound(amountSeed, 1, deliverable);
        uint256 burned = _satellites[isToken0].previewWithdraw(assets);
        if (forced) {
            vm.prank(DEPOSITOR);
            try _vaults[isToken0].forceDeallocate(address(adapter), abi.encode(ip), assets, DEPOSITOR) returns (
                uint256 penaltyShares
            ) {
                assertEq(penaltyShares, 0, "forceDeallocate: a penalty was taken at a zero rate");
                _settleDeallocation(f, assets, burned, atMax);
                numForcedDeallocations++;
            } catch (bytes memory err) {
                _acceptExitGateBelowTheMax(err, atMax);
            }
        } else {
            try _vaults[isToken0].deallocate(address(adapter), abi.encode(ip), assets) {
                _settleDeallocation(f, assets, burned, atMax);
                numDeallocations++;
            } catch (bytes memory err) {
                _acceptExitGateBelowTheMax(err, atMax);
            }
        }
    }

    function v_settle(bool isToken0) external act {
        if (countedShares[isToken0] == 0) return;
        VaultFrame memory f = _vaultFrame(isToken0);
        _vaults[isToken0].deallocate(address(_adapters[isToken0]), abi.encode(ip), 0);
        uint256 real = _settleVaultFlow(f);
        assertEq(real, f.real, "settle: a zero deallocation moved realAssets");
        assertEq(
            _token(isToken0).balanceOf(address(_vaults[isToken0])), f.idle, "settle: a zero deallocation moved cash"
        );
        numSettlements++;
    }

    function k_liquidate() external act {
        DoorFrame memory f = _doorFrame(true, address(this), address(this));
        LiquidationResult memory result = pair.liquidate(KEEPER_TICKS);
        numKeeperPasses++;
        if (result.liquidatedTicks0 + result.liquidatedTicks1 != 0) numKeeperLiquidations++;
        if (result.parked0 || result.parked1) numParkedPasses++;
        _takeLogs();
        _assertAdaptersUnmoved(f);
    }

    function p_borrowLadder(uint256 actorSeed, uint256 targetSeed, bool isToken0, bool collateralLent) external {
        Ledger memory l = isToken0 ? pair.ledger0() : pair.ledger1();
        if (l.totalBorrowed + l.frontedYield > pair.committedSideCap(isToken0) + 30e18) return;
        this.h_borrowLadder(actorSeed, targetSeed, isToken0, collateralLent);
    }

    function _approveBoth(address who, address spender0, address spender1) internal {
        vm.prank(who);
        token0.approve(spender0, type(uint256).max);
        vm.prank(who);
        token1.approve(spender1, type(uint256).max);
    }

    function _exitCaller(UniPoolSupplyToken satellite, address owner, uint256 shares, bool bySpender)
        internal
        returns (address caller_)
    {
        if (!bySpender) return owner;
        vm.prank(owner);
        satellite.approve(SPENDER, shares);
        caller_ = SPENDER;
    }

    function _settleEntry(DoorFrame memory f, uint256 assets, uint256 shares) internal {
        UniPoolSupplyToken satellite = _satellites[f.isToken0];
        MockERC20 token = _token(f.isToken0);
        assertEq(satellite.balanceOf(f.owner), f.shares + shares, "entry: the receiver is not credited the mint");
        assertEq(satellite.totalSupply(), f.supply + shares, "entry: the supply did not rise by the mint");
        assertEq(f.cash - token.balanceOf(f.payer), assets, "entry: the payer did not pay the assets");
        assertEq(token.balanceOf(address(pair)) - f.pairCash, assets, "entry: the pair did not receive the assets");
        assertEq(token.balanceOf(address(satellite)), 0, "entry: the satellite holds the underlying");
        Vm.Log[] memory logs = _takeLogs();
        assertEq(
            _seen(logs, address(satellite), _topics(IERC20.Transfer.selector, address(0), f.owner), abi.encode(shares)),
            1,
            "entry: not one mint Transfer to the receiver"
        );
        assertEq(
            _seen(
                logs,
                address(satellite),
                _topics(IERC4626.Deposit.selector, f.sender, f.owner),
                abi.encode(assets, shares)
            ),
            1,
            "entry: not one Deposit of the assets and the shares"
        );
        _assertSatelliteEventCounts(logs, satellite, 1, 1);
        if (f.owner == address(_adapters[f.isToken0])) {
            giftedShares[f.isToken0] += shares;
            numGifts++;
        }
        _noteDoor(logs, f);
        _assertAdaptersUnmoved(f);
    }

    function _settleExit(DoorFrame memory f, uint256 assets, uint256 burned) internal {
        UniPoolSupplyToken satellite = _satellites[f.isToken0];
        MockERC20 token = _token(f.isToken0);
        assertEq(f.shares - satellite.balanceOf(f.owner), burned, "exit: the owner is not debited the burn");
        assertEq(f.supply - satellite.totalSupply(), burned, "exit: the supply did not fall by the burn");
        assertEq(token.balanceOf(f.payer) - f.cash, assets, "exit: the receiver is not paid the assets");
        assertEq(f.pairCash - token.balanceOf(address(pair)), assets, "exit: the pair did not pay the assets");
        Vm.Log[] memory logs = _takeLogs();
        assertEq(
            _seen(logs, address(satellite), _topics(IERC20.Transfer.selector, f.owner, address(0)), abi.encode(burned)),
            1,
            "exit: not one burn Transfer from the owner"
        );
        assertEq(
            _seen(
                logs,
                address(satellite),
                _topics(IERC4626.Withdraw.selector, f.sender, f.receiver, f.owner),
                abi.encode(assets, burned)
            ),
            1,
            "exit: not one Withdraw of the assets and the shares"
        );
        _assertSatelliteEventCounts(logs, satellite, 1, 1);
        if (f.sender == SPENDER) {
            assertEq(satellite.allowance(f.owner, SPENDER), 0, "exit: the allowance is not charged the burn");
            numSpenderExits++;
        }
        if (f.atMax) numExitsAtTheMax++;
        _noteDoor(logs, f);
        _assertAdaptersUnmoved(f);
    }

    function _refuseMove(MoveFrame memory m, uint256 value) internal {
        assertFalse(_exitThenDepositPasses(m, uint128(value)), "transfer: refused where the exit then the deposit pass");
        vm.getRecordedLogs();
        assertEq(
            keccak256(abi.encode(_moveFrame(m.isToken0, m.from, m.to))),
            keccak256(abi.encode(m)),
            "transfer: a refused transfer moved a position"
        );
        numTransfersRefused++;
    }

    function _exitThenDepositPasses(MoveFrame memory m, uint128 shares) internal returns (bool ok_) {
        uint256 snap = vm.snapshotState();
        vm.prank(m.from);
        (ok_,) = address(pair).call(abi.encodeCall(IUniPoolPairCore.unlendShares, (m.isToken0, shares, m.from)));
        if (ok_) {
            MockERC20 token = _token(m.isToken0);
            token.mint(m.from, 1);
            vm.prank(m.from);
            token.approve(address(pair), type(uint256).max);
            vm.prank(m.from);
            (ok_,) = address(pair).call(abi.encodeCall(IUniPoolPairCore.lendShares, (m.isToken0, shares, m.to)));
        }
        vm.revertToState(snap);
    }

    function _settleMove(MoveFrame memory m, uint256 value) internal {
        UniPoolSupplyToken satellite = _satellites[m.isToken0];
        MoveFrame memory n = _moveFrame(m.isToken0, m.from, m.to);
        uint256 principal =
            value == m.sharesFrom ? m.rawFrom : FixedPointMathLib.fullMulDivUp(value, m.rawFrom, m.sharesFrom);
        assertEq(uint256(m.sharesFrom - n.sharesFrom), value, "transfer: the sender is not debited the shares");
        assertEq(uint256(n.sharesTo - m.sharesTo), value, "transfer: the recipient is not credited the shares");
        assertEq(uint256(m.rawFrom - n.rawFrom), principal, "transfer: the principal does not follow the shares");
        uint256 growth = value == 0
            ? 0
            : FixedPointMathLib.zeroFloorSub(SupplyIndex._toUnderlying(value, _index(m.isToken0)), principal);
        assertEq(
            uint256(n.rawTo - m.rawTo), principal + growth, "transfer: the recipient is not credited the principal"
        );
        assertEq(n.supply, m.supply, "transfer: the supply moved");
        assertEq(uint256(n.supplyBalance), uint256(m.supplyBalance) + growth, "transfer: the side's principal moved");
        Vm.Log[] memory logs = _takeLogs();
        assertEq(
            _countTopic(logs, address(pair), IUniPoolPairCore.Supplied.selector),
            growth == 0 ? 0 : 1,
            "transfer: not one re-lend for a growth, or one with none"
        );
        assertEq(
            _seen(logs, address(satellite), _topics(IERC20.Transfer.selector, m.from, m.to), abi.encode(value)),
            1,
            "transfer: not one Transfer of the value"
        );
        _assertSatelliteEventCounts(logs, satellite, 1, 0);
        assertEq(
            _countTopic(logs, address(pair), IUniPoolPairCore.SupplyTransferred.selector),
            value == 0 ? 0 : 1,
            "transfer: not one position move on the pair for a non-zero value, or one for a zero value"
        );
        movedOut[m.from][m.isToken0] += value;
        movedIn[m.to][m.isToken0] += value;
        if (value == 0) numZeroTransfers++;
        else numTransfers++;
        if (value != 0 && m.to == address(_adapters[m.isToken0])) {
            giftedShares[m.isToken0] += value;
            numGifts++;
        }
    }

    function _settleDeallocation(VaultFrame memory f, uint256 assets, uint256 burned, bool atMax) internal {
        countedShares[f.isToken0] -= burned;
        _settleVaultFlow(f);
        uint256 idle = _token(f.isToken0).balanceOf(address(_vaults[f.isToken0]));
        assertEq(idle - f.idle, assets, "deallocate: idle cash did not rise by the assets");
        if (atMax) numExitsAtTheMax++;
    }

    function _settleVaultFlow(VaultFrame memory f) internal returns (uint256 value_) {
        UniPoolMorphoSupplyAdapter adapter = _adapters[f.isToken0];
        MockERC20 token = _token(f.isToken0);
        Vm.Log[] memory logs = _takeLogs();
        if (_countTopic(logs, address(pair), IUniPoolPairCore.LiquidationCommitted.selector) != 0) {
            numDoorsOverALiquidation++;
        }
        pair.updateState();
        uint256 counted = countedShares[f.isToken0];
        assertEq(
            uint256(adapter.getSupplyShares(ip)), counted, "adapter: the count is not its own mints less its burns"
        );
        value_ = SupplyIndex._toUnderlying(counted, _index(f.isToken0));
        assertEq(adapter.realAssets(), value_, "adapter: realAssets is not the count at the asset side's index");
        bytes32[] memory ids = adapter.getIds(ip);
        for (uint256 i; i < ids.length; ++i) {
            assertEq(_vaults[f.isToken0].allocation(ids[i]), value_, "vault: an id's record is not the position value");
        }
        assertEq(token.balanceOf(address(adapter)), 0, "adapter: the asset rests in it");
        assertEq(
            token.allowance(address(adapter), address(pair)), 0, "adapter: an allowance to the pair outlives the call"
        );
        assertEq(adapter.getPairs().length, counted == 0 ? 0 : 1, "adapter: the list does not follow the position");
        settledValue[f.isToken0] = value_;
        realAssetsFloor[f.isToken0] = value_;
    }

    function _acceptExitGateBelowTheMax(bytes memory err, bool atMax) internal {
        bytes4 selector = bytes4(err);
        bool gate = selector == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector
            || selector == IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector;
        if (atMax || !gate) _rethrow(err);
        vm.getRecordedLogs();
        numExitsRefusedBelowTheMax++;
    }

    function _noteDoor(Vm.Log[] memory logs, DoorFrame memory f) internal {
        if (_countTopic(logs, address(pair), IUniPoolPairCore.LiquidationCommitted.selector) != 0) {
            numDoorsOverALiquidation++;
        }
        if (f.unsettled) numDoorsOverUnsettledInterest++;
    }

    function _assertAdaptersUnmoved(DoorFrame memory f) internal {
        _assertAdapterUnmoved(true, f.real0);
        _assertAdapterUnmoved(false, f.real1);
    }

    function _assertAdapterUnmoved(bool isToken0, uint256 realBefore) internal {
        UniPoolMorphoSupplyAdapter adapter = _adapters[isToken0];
        if (address(adapter) == address(0)) return;
        uint256 real = adapter.realAssets();
        assertEq(real, realBefore, "adapter: realAssets moved without an allocation or a deallocation");
        assertEq(
            uint256(adapter.getSupplyShares(ip)), countedShares[isToken0], "adapter: the count moved outside its calls"
        );
        assertEq(
            _vaults[isToken0].allocation(adapter.getPairId(ip)),
            settledValue[isToken0],
            "vault: the record moved outside an allocation or a deallocation"
        );
        realAssetsFloor[isToken0] = real;
    }

    function _assertRouterKeepsNothing() internal view {
        assertEq(token0.balanceOf(address(_router)), 0, "router: token0 rests on it");
        assertEq(token1.balanceOf(address(_router)), 0, "router: token1 rests on it");
        assertEq(token0.allowance(address(_router), address(pair)), 0, "router: a token0 allowance outlives the batch");
        assertEq(token1.allowance(address(_router), address(pair)), 0, "router: a token1 allowance outlives the batch");
        assertEq(_satellites[true].balanceOf(address(_router)), 0, "router: it owns a token0 supply position");
        assertEq(_satellites[false].balanceOf(address(_router)), 0, "router: it owns a token1 supply position");
    }

    function _assertSatelliteEventCounts(
        Vm.Log[] memory logs,
        UniPoolSupplyToken satellite,
        uint256 transfers,
        uint256 flows
    ) internal pure {
        assertEq(
            _countTopic(logs, address(satellite), IERC20.Transfer.selector), transfers, "satellite: a stray Transfer"
        );
        assertEq(
            _countTopic(logs, address(satellite), IERC4626.Deposit.selector)
                + _countTopic(logs, address(satellite), IERC4626.Withdraw.selector),
            flows,
            "satellite: a stray Deposit or Withdraw"
        );
    }

    function _takeLogs() internal returns (Vm.Log[] memory logs_) {
        logs_ = vm.getRecordedLogs();
        _drainSupplyLogs(logs_);
    }

    function _doorFrame(bool isToken0, address owner, address payer) internal view returns (DoorFrame memory f_) {
        UniPoolSupplyToken satellite = _satellites[isToken0];
        MockERC20 token = _token(isToken0);
        f_.isToken0 = isToken0;
        f_.owner = owner;
        f_.payer = payer;
        f_.sender = payer;
        f_.receiver = payer;
        f_.shares = satellite.balanceOf(owner);
        f_.supply = satellite.totalSupply();
        f_.cash = token.balanceOf(payer);
        f_.pairCash = token.balanceOf(address(pair));
        f_.real0 = _realAssets(true);
        f_.real1 = _realAssets(false);
        f_.unsettled = vm.getBlockTimestamp() > ip.getLastUpdateTimestamp() && _debt(isToken0) != 0;
    }

    function _moveFrame(bool isToken0, address from, address to) internal view returns (MoveFrame memory m_) {
        m_.isToken0 = isToken0;
        m_.from = from;
        m_.to = to;
        (m_.rawFrom, m_.sharesFrom,) = ip.getSupplyPosition(from, isToken0);
        (m_.rawTo, m_.sharesTo,) = ip.getSupplyPosition(to, isToken0);
        (,, m_.supplyBalance,,,) = ip.getSideLedger(isToken0);
        m_.supply = _satellites[isToken0].totalSupply();
    }

    function _vaultFrame(bool isToken0) internal view returns (VaultFrame memory f_) {
        f_.isToken0 = isToken0;
        f_.idle = _token(isToken0).balanceOf(address(_vaults[isToken0]));
        f_.real = _realAssets(isToken0);
    }

    function _realAssets(bool isToken0) internal view returns (uint256 real_) {
        UniPoolMorphoSupplyAdapter adapter = _adapters[isToken0];
        if (address(adapter) == address(0)) return 0;
        real_ = adapter.realAssets();
        assertGe(real_, realAssetsFloor[isToken0], "adapter: realAssets fell without a deallocation");
    }

    function _unlendBatch(bool isToken0, uint256 amount, bool byShares, bool throughTheRouter)
        internal
        returns (bytes memory commands_, bytes[] memory inputs_)
    {
        Action[] memory actions = new Action[](1);
        actions[0] = Action({
            kind: uint8(
                byShares ? IUniPoolPairCore.ActionKind.UNLEND_SHARES : IUniPoolPairCore.ActionKind.UNLEND_ASSETS
            ),
            data: abi.encode(isToken0, uint128(amount), throughTheRouter ? address(_router) : routerUser)
        });
        Delegation memory delegation = Delegation({
            actions: actions,
            executor: address(_router),
            nonce: _nonce++,
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            reusable: false
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(_routerUserKey, ip.hashDelegation(routerUser, delegation));
        inputs_ = new bytes[](throughTheRouter ? 2 : 1);
        inputs_[0] = abi.encode(address(pair), delegation, abi.encodePacked(r, s, v), new bytes[](0));
        commands_ = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_EXECUTE_FOR)));
        if (throughTheRouter) {
            inputs_[1] = abi.encode(address(_token(isToken0)), ActionConstants.MSG_SENDER, uint256(0), uint256(0));
            commands_ = abi.encodePacked(commands_, bytes1(uint8(Commands.SWEEP)));
        }
    }

    function _receiver(uint256 seed, bool isToken0) internal view returns (address receiver_) {
        uint256 pick = seed % 5;
        if (pick < 3) return suppliers[pick];
        if (pick == 3) return routerUser;
        receiver_ = address(_adapters[isToken0]);
        if (receiver_ == address(0)) receiver_ = suppliers[0];
    }

    function _token(bool isToken0) internal view returns (MockERC20 token_) {
        token_ = isToken0 ? token0 : token1;
    }

    function _index(bool isToken0) internal view returns (uint256 index_) {
        index_ = (isToken0 ? pair.ledger0() : pair.ledger1()).supplyIndex;
    }

    function _debt(bool isToken0) internal view returns (uint256 debt_) {
        debt_ = isToken0 ? ip.getTotalBorrowed0() : ip.getTotalBorrowed1();
    }

    function _routerFailure(bytes memory err) internal pure returns (bytes memory inner_) {
        if (bytes4(err) != IUniPoolRouter.RouterExecutionFailed.selector) return err;
        bytes memory payload = new bytes(err.length - 4);
        for (uint256 i; i < payload.length; ++i) {
            payload[i] = err[i + 4];
        }
        (, inner_) = abi.decode(payload, (uint256, bytes));
    }

    function _rethrow(bytes memory err) internal pure {
        assembly ("memory-safe") {
            revert(add(err, 0x20), mload(err))
        }
    }

    function _seen(Vm.Log[] memory logs, address emitter, bytes32[] memory topics, bytes memory data)
        internal
        pure
        returns (uint256 count_)
    {
        bytes32 dataHash = keccak256(data);
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != emitter || logs[i].topics.length != topics.length) continue;
            bool same = keccak256(logs[i].data) == dataHash;
            for (uint256 k; k < topics.length; ++k) {
                if (logs[i].topics[k] != topics[k]) same = false;
            }
            if (same) count_++;
        }
    }

    function _countTopic(Vm.Log[] memory logs, address emitter, bytes32 topic) internal pure returns (uint256 count_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics.length != 0 && logs[i].topics[0] == topic) count_++;
        }
    }

    function _topics(bytes32 signature, address first, address second)
        internal
        pure
        returns (bytes32[] memory topics_)
    {
        topics_ = new bytes32[](3);
        topics_[0] = signature;
        topics_[1] = bytes32(uint256(uint160(first)));
        topics_[2] = bytes32(uint256(uint160(second)));
    }

    function _topics(bytes32 signature, address first, address second, address third)
        internal
        pure
        returns (bytes32[] memory topics_)
    {
        topics_ = new bytes32[](4);
        topics_[0] = signature;
        topics_[1] = bytes32(uint256(uint160(first)));
        topics_[2] = bytes32(uint256(uint160(second)));
        topics_[3] = bytes32(uint256(uint160(third)));
    }
}

contract PeripheryUnderPairActivityInvariantTest is UniPoolPairFillFixture {
    UniPoolRouter internal _router;
    PeripheryUnderPairActivityHandler internal _handler;
    UniPoolMorphoSupplyAdapterFactory internal _adapterFactory;
    mapping(bool => UniPoolSupplyToken) internal _satellites;
    mapping(bool => VaultV2) internal _vaults;
    mapping(bool => UniPoolMorphoSupplyAdapter) internal _adapters;

    function setUp() public override {
        super.setUp();
        vm.startPrank(address(factory));
        pair.setLendFactor(true, 50_000);
        pair.setLendFactor(false, 50_000);
        vm.stopPrank();
        _setBaseRate(true);
        _setBaseRate(false);

        (address supply0, address supply1) = _p().getSupplyTokens();
        _satellites[true] = UniPoolSupplyToken(supply0);
        _satellites[false] = UniPoolSupplyToken(supply1);
        _router = deployRouter(
            owner,
            address(factory),
            address(new MockPermit2()),
            address(new WETH9()),
            address(new MockAggregator()),
            address(0),
            address(0)
        );
        _handler = new PeripheryUnderPairActivityHandler(pair, token0, token1, IUniPoolRouter(address(_router)));
        _adapterFactory = deployUniPoolMorphoSupplyAdapterFactory(
            IUniPoolFactory(address(factory)), IMorphoVaultV2Factory(address(new VaultV2Factory())), 0
        );
        _wireVault(true);
        _wireVault(false);

        _handler.h_borrow(0, 60e18, 25, true, false);
        _handler.h_borrow(1, 20e18, 25, false, false);
        _handler.h_warp(45 days);
        _handler.h_accrue();
        assertGt(pair.ledger0().supplyIndex, RAY, "setup: the token0 index never left RAY");
        assertGt(pair.ledger1().supplyIndex, RAY, "setup: the token1 index never left RAY");
        assertNotEq(pair.ledger0().supplyIndex, pair.ledger1().supplyIndex, "setup: the two indices coincide");

        targetSelector(FuzzSelector({ addr: address(_handler), selectors: _selectors() }));
        targetContract(address(_handler));
    }

    function _genesis() internal pure override returns (uint128 amount0_, uint128 amount1_) {
        (amount0_, amount1_) = (1000e18, 500e18);
    }

    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function _pairConfig() internal pure override returns (PairCreationConfig memory config_) {
        config_ = defaultPairCreationConfig();
    }

    function _p() internal view returns (IUniPoolPair p_) {
        p_ = IUniPoolPair(address(pair));
    }

    function _token(bool isToken0) internal view returns (MockERC20 token_) {
        token_ = isToken0 ? token0 : token1;
    }

    function _index(bool isToken0) internal view returns (uint256 index_) {
        index_ = (isToken0 ? pair.ledger0() : pair.ledger1()).supplyIndex;
    }

    function _setBaseRate(bool isToken0) internal {
        PairToken[] memory sides = new PairToken[](1);
        sides[0] = PairToken({ pair: _p(), isToken0: isToken0 });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 1000,
                interestRateOptimalBps: 1500,
                interestRateAddBps: 18_500
            }),
            sides
        );
    }

    function _wireVault(bool isToken0) internal {
        VaultV2 vault = new VaultV2(address(this), address(_token(isToken0)));
        vault.setCurator(address(this));
        UniPoolMorphoSupplyAdapter adapter =
            UniPoolMorphoSupplyAdapter(address(_adapterFactory.createAdapter(IMorphoVaultV2(address(vault)))));
        _run(vault, abi.encodeCall(vault.setIsAllocator, (address(_handler), true)));
        _run(vault, abi.encodeCall(vault.setIsAllocator, (address(this), true)));
        _run(vault, abi.encodeCall(vault.addAdapter, (address(adapter))));
        bytes[] memory idData = adapter.getIdData(_p());
        for (uint256 i; i < idData.length; ++i) {
            _run(vault, abi.encodeCall(vault.increaseAbsoluteCap, (idData[i], type(uint128).max)));
            _run(vault, abi.encodeCall(vault.increaseRelativeCap, (idData[i], VAULT_WAD)));
        }
        vault.setMaxRate(MAX_MAX_RATE);
        _vaults[isToken0] = vault;
        _adapters[isToken0] = adapter;
        _handler.wireVault(isToken0, vault, adapter);
    }

    function _run(VaultV2 vault, bytes memory data) internal {
        vault.submit(data);
        (bool ok,) = address(vault).call(data);
        assertTrue(ok, "setup: a timelocked vault call failed");
    }

    function _selectors() internal pure returns (bytes4[] memory selectors_) {
        selectors_ = new bytes4[](44);
        selectors_[0] = PeripheryUnderPairActivityHandler.s_deposit.selector;
        selectors_[1] = PeripheryUnderPairActivityHandler.s_deposit.selector;
        selectors_[2] = PeripheryUnderPairActivityHandler.s_mint.selector;
        selectors_[3] = PeripheryUnderPairActivityHandler.s_withdraw.selector;
        selectors_[4] = PeripheryUnderPairActivityHandler.s_withdraw.selector;
        selectors_[5] = PeripheryUnderPairActivityHandler.s_redeem.selector;
        selectors_[6] = PeripheryUnderPairActivityHandler.s_redeem.selector;
        selectors_[7] = PeripheryUnderPairActivityHandler.s_transfer.selector;
        selectors_[8] = PeripheryUnderPairActivityHandler.s_transfer.selector;
        selectors_[9] = PeripheryUnderPairActivityHandler.r_lend.selector;
        selectors_[10] = PeripheryUnderPairActivityHandler.r_unlend.selector;
        selectors_[11] = PeripheryUnderPairActivityHandler.r_unlend.selector;
        selectors_[12] = PeripheryUnderPairActivityHandler.v_deposit.selector;
        selectors_[13] = PeripheryUnderPairActivityHandler.v_deposit.selector;
        selectors_[14] = PeripheryUnderPairActivityHandler.v_allocate.selector;
        selectors_[15] = PeripheryUnderPairActivityHandler.v_allocate.selector;
        selectors_[16] = PeripheryUnderPairActivityHandler.v_deallocate.selector;
        selectors_[17] = PeripheryUnderPairActivityHandler.v_deallocate.selector;
        selectors_[18] = PeripheryUnderPairActivityHandler.v_settle.selector;
        selectors_[19] = PeripheryUnderPairActivityHandler.v_withdraw.selector;
        selectors_[20] = PeripheryUnderPairActivityHandler.k_liquidate.selector;
        selectors_[21] = PeripheryUnderPairActivityHandler.p_borrowLadder.selector;
        selectors_[22] = SupplyShareHandler.h_lend.selector;
        selectors_[23] = SupplyShareHandler.h_lendDust.selector;
        selectors_[24] = SupplyShareHandler.h_unlendSlice.selector;
        selectors_[25] = SupplyShareHandler.h_unlendAll.selector;
        selectors_[26] = SupplyShareHandler.h_unlendOneShare.selector;
        selectors_[27] = SupplyShareHandler.h_unlendWithinCapacity.selector;
        selectors_[28] = SupplyShareHandler.h_borrow.selector;
        selectors_[29] = SupplyShareHandler.h_borrow.selector;
        selectors_[30] = SupplyShareHandler.h_borrow.selector;
        selectors_[31] = SupplyShareHandler.h_repay.selector;
        selectors_[32] = SupplyShareHandler.h_repay.selector;
        selectors_[33] = SupplyShareHandler.h_lendCollateral.selector;
        selectors_[34] = SupplyShareHandler.h_unlendCollateral.selector;
        selectors_[35] = SupplyShareHandler.h_swap.selector;
        selectors_[36] = SupplyShareHandler.h_swap.selector;
        selectors_[37] = SupplyShareHandler.h_placeOrder.selector;
        selectors_[38] = SupplyShareHandler.h_cancelOrder.selector;
        selectors_[39] = SupplyShareHandler.h_fillTick.selector;
        selectors_[40] = SupplyShareHandler.h_warp.selector;
        selectors_[41] = SupplyShareHandler.h_warp.selector;
        selectors_[42] = SupplyShareHandler.h_warp.selector;
        selectors_[43] = SupplyShareHandler.h_accrue.selector;
    }

    function _assertSatellitesMirrorThePair() internal {
        uint256[2] memory totalAssets = [_satellites[true].totalAssets(), _satellites[false].totalAssets()];
        uint256[2] memory price = [_satellites[true].pricePerShare(), _satellites[false].pricePerShare()];
        pair.updateState();
        _assertSatelliteMirrorsThePair(true, totalAssets[0], price[0]);
        _assertSatelliteMirrorsThePair(false, totalAssets[1], price[1]);
    }

    function _assertSatelliteMirrorsThePair(bool isToken0, uint256 totalAssets, uint256 price) internal view {
        UniPoolSupplyToken satellite = _satellites[isToken0];
        MockERC20 token = _token(isToken0);
        uint256 supply = satellite.totalSupply();
        assertEq(supply, uint256(_p().getSupplyPositionShares(isToken0)), "satellite: totalSupply is not the pair's");
        assertEq(_sumOfHolders(isToken0), supply, "satellite: the holders' balances do not sum to totalSupply");
        uint256 index = _index(isToken0);
        assertEq(
            totalAssets, SupplyIndex._toUnderlying(supply, index), "satellite: totalAssets is not at its side's index"
        );
        assertEq(
            price,
            SupplyIndex._toUnderlying(10 ** satellite.decimals(), index),
            "satellite: pricePerShare is not at its side's index"
        );
        assertEq(token.balanceOf(address(satellite)), 0, "satellite: it holds the underlying");
        assertEq(token.balanceOf(address(_router)), 0, "router: a balance rests on it");
        assertEq(token.allowance(address(_router), address(pair)), 0, "router: an allowance outlives its batch");
        assertEq(satellite.balanceOf(address(_router)), 0, "router: it owns a supply position");
    }

    function _sumOfHolders(bool isToken0) internal view returns (uint256 sum_) {
        UniPoolSupplyToken satellite = _satellites[isToken0];
        uint256 count = _handler.holderCount();
        for (uint256 i; i < count; ++i) {
            address holder = _handler.holderAt(i);
            uint256 balance = satellite.balanceOf(holder);
            (, uint128 shares,) = _p().getSupplyPosition(holder, isToken0);
            assertEq(balance, uint256(shares), "satellite: a balance is not the pair's position shares");
            assertEq(
                balance,
                _handler.expectedShares(holder, isToken0),
                "satellite: a balance is not its mints and transfers in less its burns and transfers out"
            );
            sum_ += balance;
        }
    }

    function _assertAdaptersReportTheirOwnShares() internal {
        uint256[2] memory real = [_adapters[true].realAssets(), _adapters[false].realAssets()];
        pair.updateState();
        _assertAdapterReportsItsOwnShares(true, real[0]);
        _assertAdapterReportsItsOwnShares(false, real[1]);
    }

    function _assertAdapterReportsItsOwnShares(bool isToken0, uint256 real) internal view {
        UniPoolMorphoSupplyAdapter adapter = _adapters[isToken0];
        MockERC20 token = _token(isToken0);
        uint256 counted = adapter.getSupplyShares(_p());
        uint256 held = _satellites[isToken0].balanceOf(address(adapter));
        assertEq(counted, _handler.countedShares(isToken0), "adapter: the count is not its own mints less its burns");
        assertLe(counted + adapter.getWrittenOffShares(_p()), held, "adapter: the position does not cover the counts");
        assertEq(held, counted + _handler.giftedShares(isToken0), "adapter: a given share entered or left the count");
        assertEq(
            real,
            SupplyIndex._toUnderlying(counted, _index(isToken0)),
            "adapter: realAssets is not the count at the asset side's index"
        );
        assertGe(real, _handler.realAssetsFloor(isToken0), "adapter: realAssets fell without a deallocation");
        (,, uint256 positionValue) = _p().getSupplyPosition(address(adapter), isToken0);
        assertLe(real, positionValue, "adapter: realAssets exceeds the pair's value of its position");
        if (held == counted) {
            assertEq(real, positionValue, "adapter: realAssets is not the pair's value of its position");
        }
        uint256 deliverable = adapter.deliverableAssets(_p());
        assertLe(deliverable, real, "adapter: the deliverable exceeds realAssets");
        assertEq(adapter.deliverableAssets(), deliverable, "adapter: the summed deliverable is not the pair's");
        uint256 settled = _handler.settledValue(isToken0);
        bytes32[] memory ids = adapter.getIds(_p());
        for (uint256 i; i < ids.length; ++i) {
            assertEq(_vaults[isToken0].allocation(ids[i]), settled, "vault: a record moved outside its calls");
        }
        assertLe(settled, real, "vault: the record exceeds the position value");
        assertEq(token.balanceOf(address(adapter)), 0, "adapter: the asset rests in it");
        assertEq(token.allowance(address(adapter), address(pair)), 0, "adapter: an allowance to the pair stands");
        assertEq(adapter.getPairs().length, counted == 0 ? 0 : 1, "adapter: the list does not follow the position");
    }

    function _walkTheSatelliteDoors(bool isToken0) internal {
        _handler.s_deposit(0, 0, isToken0, 120e18);
        _handler.s_deposit(1, 2, isToken0, 40e18 + 7);
        _handler.s_deposit(2, 2, isToken0, 1);
        _handler.s_mint(2, 1, isToken0, 33e18 + 1);
        _handler.h_warp(3 days);
        _handler.s_withdraw(0, 1, isToken0, 10e18 + 1, false);
        _handler.s_withdraw(2, 2, isToken0, 5e18 + 2, true);
        _handler.s_redeem(1, 0, isToken0, 3, false);
        _handler.s_redeem(0, 0, isToken0, 7e18 + 1, true);
        _handler.s_withdraw(2, 0, isToken0, 0, false);
        _handler.s_transfer(0, 1, isToken0, 2e18 + 2, false);
        _handler.s_transfer(0, 2, isToken0, 4, true);
        _handler.s_transfer(1, 3, isToken0, 1, false);
        _handler.s_transfer(1, 4, isToken0, 1e18 + 2, false);
    }

    function _walkTheRouter(bool isToken0) internal {
        _handler.r_lend(0, isToken0, 90e18 + 5);
        _handler.r_lend(1, isToken0, 30e18 + 1);
        _handler.h_warp(2 days);
        _handler.r_unlend(isToken0, 20e18 + 2, true, false);
        _handler.r_unlend(isToken0, 10e18, false, true);
        _handler.r_unlend(isToken0, 0, true, true);
    }

    function _walkTheVault(bool isToken0) internal {
        _handler.v_deposit(isToken0, 300e18);
        _handler.v_allocate(isToken0, 200e18 + 9);
        _handler.s_deposit(0, 4, isToken0, 15e18 + 3);
        uint256 real = _adapters[isToken0].realAssets();
        _handler.h_warp(5 days);
        assertGt(_adapters[isToken0].realAssets(), real, "walk: the interest of five days did not reach realAssets");
        _handler.v_settle(isToken0);
        _handler.v_deallocate(isToken0, 50e18, false);
        _handler.v_deallocate(isToken0, 40e18, true);
        _handler.v_withdraw(isToken0, 60e18);
        _handler.v_deallocate(isToken0, 0, false);
        _handler.v_withdraw(isToken0, 100e18);
    }

    function _assertThePeripheryKeepsItsPromises() internal {
        _assertSatellitesMirrorThePair();
        _assertAdaptersReportTheirOwnShares();
    }

    function test_setUp_theCampaignDrivesEveryPeripheryDoor() public view {
        bytes4[14] memory doors = [
            PeripheryUnderPairActivityHandler.s_deposit.selector,
            PeripheryUnderPairActivityHandler.s_mint.selector,
            PeripheryUnderPairActivityHandler.s_withdraw.selector,
            PeripheryUnderPairActivityHandler.s_redeem.selector,
            PeripheryUnderPairActivityHandler.s_transfer.selector,
            PeripheryUnderPairActivityHandler.r_lend.selector,
            PeripheryUnderPairActivityHandler.r_unlend.selector,
            PeripheryUnderPairActivityHandler.v_deposit.selector,
            PeripheryUnderPairActivityHandler.v_withdraw.selector,
            PeripheryUnderPairActivityHandler.v_allocate.selector,
            PeripheryUnderPairActivityHandler.v_deallocate.selector,
            PeripheryUnderPairActivityHandler.v_settle.selector,
            PeripheryUnderPairActivityHandler.k_liquidate.selector,
            PeripheryUnderPairActivityHandler.p_borrowLadder.selector
        ];
        bytes4[] memory targeted = targetSelectors()[0].selectors;
        for (uint256 i; i < doors.length; ++i) {
            bool wired;
            for (uint256 k; k < targeted.length; ++k) {
                if (targeted[k] == doors[i]) wired = true;
            }
            assertTrue(wired, "the campaign no longer drives one of the periphery's doors");
        }
        assertGt(_index(true), _index(false), "setup: the token0 index does not lead the token1 index");
    }

    function test_handlerWalk_everySatelliteDoorLandsOnItsPreviewAndItsEvents() public {
        _walkTheSatelliteDoors(true);
        _walkTheSatelliteDoors(false);

        assertEq(_handler.numDeposits(), 4, "deposits");
        assertEq(_handler.numDustEntriesRefused(), 2, "deposits worth no share, refused");
        assertEq(_handler.numMints(), 2, "mints");
        assertEq(_handler.numWithdrawals(), 6, "withdrawals");
        assertEq(_handler.numRedemptions(), 4, "redemptions");
        assertEq(_handler.numSpenderExits(), 4, "exits by a spender");
        assertEq(_handler.numExitsAtTheMax(), 4, "exits at their maximum");
        assertEq(_handler.numTransfers(), 6, "transfers");
        assertEq(_handler.numZeroTransfers(), 2, "transfers of zero");
        assertEq(_handler.numTransfersFrom(), 2, "transfers on an allowance");
        assertEq(_handler.numGifts(), 2, "shares given to an adapter");
        assertEq(_handler.numDoorsOverUnsettledInterest(), 2, "doors priced over unsettled interest");
        _assertThePeripheryKeepsItsPromises();
    }

    function test_handlerWalk_theRouterLendsForItsUserAndUnlendsOnItsSignature() public {
        _walkTheRouter(true);
        _walkTheRouter(false);

        assertEq(_handler.numRouterLends(), 4, "router lends");
        assertEq(_handler.numRouterUnlends(), 6, "router unlends");
        assertEq(_handler.numRouterSweptUnlends(), 4, "router unlends swept to the user");
        assertEq(_handler.numExitsAtTheMax(), 2, "router unlends at their maximum");
        assertEq(_handler.numDoorsOverUnsettledInterest(), 2, "doors priced over unsettled interest");
        assertGt(_satellites[true].balanceOf(_handler.supplierAt(1)), 0, "a named owner holds the router's lend");
        _assertThePeripheryKeepsItsPromises();
    }

    function test_handlerWalk_theVaultAllocatesAndDeallocatesThroughItsAdapter() public {
        _walkTheVault(true);
        _walkTheVault(false);

        assertEq(_handler.numVaultDeposits(), 2, "vault deposits");
        assertEq(_handler.numVaultWithdrawals(), 4, "vault withdrawals");
        assertEq(_handler.numAllocations(), 2, "allocations");
        assertEq(_handler.numDeallocations(), 4, "deallocations");
        assertEq(_handler.numForcedDeallocations(), 2, "forced deallocations");
        assertEq(_handler.numSettlements(), 2, "zero deallocations");
        assertEq(_handler.numExitsAtTheMax(), 2, "deallocations at the deliverable");
        assertEq(_handler.numGifts(), 2, "positions lent to an adapter");
        assertEq(_handler.numDeferredDeallocations(), 0, "no deallocation is deferred while nothing borrows the supply");
        _assertThePeripheryKeepsItsPromises();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_handlerWalk_exitsDeferredByDebtAreQuotedAndPaidAtTheirMaximum() public {
        _handler.v_deposit(true, 400e18);
        _handler.v_allocate(true, 300e18);
        _handler.s_deposit(0, 0, true, 100e18);
        _handler.r_lend(0, true, 50e18);
        _handler.p_borrowLadder(2, pair.committedSideCap(true) - 70e18, true, true);
        assertGt(_handler.numLendCollatOnBorrow(), 0, "walk: the ladder lent no collateral");
        _handler.s_withdraw(0, 0, true, 0, false);
        _handler.v_deallocate(true, 0, false);
        _handler.r_unlend(true, 0, true, false);
        assertEq(_adapters[true].deliverableAssets(_p()), 0, "walk: the borrowed-out side still delivers");
        _handler.h_repay(2, type(uint256).max);
        _handler.h_repay(3, type(uint256).max);
        _handler.h_repay(4, type(uint256).max);
        _handler.v_deallocate(true, 0, true);

        assertEq(_handler.numRepay(), 3, "repays");
        assertEq(_handler.numWithdrawals(), 1, "withdrawals");
        assertEq(_handler.numExitsUnderTheBalance(), 1, "exits quoted under the balance");
        assertEq(_handler.numDeallocationsClosed(), 1, "deallocations with nothing deliverable");
        assertEq(_handler.numExitsClosed(), 1, "router unlends with nothing admitted");
        assertEq(_handler.numForcedDeallocations(), 1, "forced deallocations");
        assertEq(_handler.numDeferredDeallocations(), 2, "deallocations met with the deliverable under realAssets");
        assertEq(_handler.numExitsAtTheMax(), 2, "exits at their maximum");
        assertGt(_adapters[true].realAssets(), 0, "walk: the deferred remainder left the adapter");
        _assertThePeripheryKeepsItsPromises();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_handlerWalk_liquidationsUnderTheDoorsLeaveThePreviewsAndRealAssets() public {
        _handler.v_deposit(true, 300e18);
        _handler.v_allocate(true, 200e18);
        _handler.v_deposit(false, 200e18);
        _handler.v_allocate(false, 150e18);
        _handler.s_deposit(0, 0, false, 80e18);
        _handler.h_borrow(1, 40e18, 1, false, false);
        _handler.h_swap(false, type(uint256).max);
        _handler.h_warp(1 days);
        _handler.s_deposit(1, 1, false, 10e18);
        _handler.h_borrow(1, 40e18, 1, false, false);
        _handler.h_swap(false, type(uint256).max);
        _handler.h_warp(1 days);
        _handler.k_liquidate();
        _handler.s_redeem(0, 0, false, 0, false);
        _handler.v_settle(true);
        _handler.v_settle(false);

        assertEq(_handler.numBorrow(), 4, "borrows");
        assertEq(_handler.numSwap(), 2, "swaps");
        assertEq(_handler.numDeposits(), 2, "deposits");
        assertEq(_handler.numDoorsOverALiquidation(), 1, "doors that liquidated in their own preamble");
        assertEq(_handler.numDoorsOverUnsettledInterest(), 1, "doors priced over unsettled interest");
        assertEq(_handler.numKeeperLiquidations(), 1, "keeper passes that liquidated");
        assertEq(_handler.numRedemptions(), 1, "redemptions");
        assertEq(_handler.numSettlements(), 2, "zero deallocations");
        _assertThePeripheryKeepsItsPromises();
    }

    /// forge-config: default.isolate = false
    function test_handlerWalk_aRepayReHomeMintsSharesThatStayWithTheirHolderInTheDebtsTransaction() public {
        address owner = _handler.supplierAt(2);
        _handler.h_borrow(2, 30e18, 10, true, true);
        _handler.h_borrow(1, 5e18, 12, false, false);
        _handler.h_repay(2, type(uint256).max);
        uint256 reHomed = _satellites[false].balanceOf(owner);
        uint256 nextHeld = _satellites[false].balanceOf(_handler.supplierAt(0));
        _handler.s_redeem(2, 2, false, 0, false);
        _handler.s_transfer(2, 0, false, 4, false);

        assertEq(_handler.numLendCollatOnBorrow(), 1, "loans with lent collateral");
        assertEq(_handler.numRehomeCredits(), 1, "repays re-homed onto a supply position");
        assertGt(reHomed, 0, "walk: the repay re-homed no share");
        assertEq(_handler.numExitsClosed(), 1, "exits closed in the transaction that booked the debt");
        assertEq(_handler.numTransfers(), 0, "transfers");
        assertEq(
            _handler.numTransfersRefused(), 1, "transfers refused in the transaction that booked the debt, as its exits"
        );
        assertEq(_satellites[false].balanceOf(owner), reHomed, "the re-homed shares stay with their holder");
        assertEq(_satellites[false].balanceOf(_handler.supplierAt(0)), nextHeld, "and none reach the next");
        _assertThePeripheryKeepsItsPromises();
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 64
    function invariant_satelliteSharesAreThePairsSupplyPositions_andTheRouterKeepsNothing() public {
        _assertSatellitesMirrorThePair();
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 64
    function invariant_adapterCountsItsOwnSharesOnly_realAssetsFallOnlyByADeallocation_andCoverTheDeliverable() public {
        _assertAdaptersReportTheirOwnShares();
    }

    function afterInvariant() external view {
        console.log("=== satellite doors ===");
        console.log("deposit / mint:", _handler.numDeposits(), _handler.numMints());
        console.log("withdraw / redeem:", _handler.numWithdrawals(), _handler.numRedemptions());
        console.log("  by a spender:", _handler.numSpenderExits());
        console.log(
            "transfer / of zero / refused:",
            _handler.numTransfers(),
            _handler.numZeroTransfers(),
            _handler.numTransfersRefused()
        );
        console.log("  by transferFrom:", _handler.numTransfersFrom());
        console.log("=== router ===");
        console.log("lend / unlend:", _handler.numRouterLends(), _handler.numRouterUnlends());
        console.log("  unlend swept off the router:", _handler.numRouterSweptUnlends());
        console.log("=== vault and adapter ===");
        console.log("vault deposit / withdraw:", _handler.numVaultDeposits(), _handler.numVaultWithdrawals());
        console.log("allocate / deallocate:", _handler.numAllocations(), _handler.numDeallocations());
        console.log("forceDeallocate / zero deallocate:", _handler.numForcedDeallocations(), _handler.numSettlements());
        console.log("shares given to an adapter:", _handler.numGifts());
        console.log("deallocations met with the deliverable under realAssets:", _handler.numDeferredDeallocations());
        console.log("=== gates ===");
        console.log("entries closed / dust refused:", _handler.numEntriesClosed(), _handler.numDustEntriesRefused());
        console.log("exits closed / at the max:", _handler.numExitsClosed(), _handler.numExitsAtTheMax());
        console.log("exits with a max under the balance:", _handler.numExitsUnderTheBalance());
        console.log("exits refused below the max:", _handler.numExitsRefusedBelowTheMax());
        console.log("allocations / deallocations closed:", _handler.numAllocationsClosed());
        console.log("  deallocations closed:", _handler.numDeallocationsClosed());
        console.log("=== pair activity under the doors ===");
        console.log("doors over a liquidation / over unsettled interest:", _handler.numDoorsOverALiquidation());
        console.log("  over unsettled interest:", _handler.numDoorsOverUnsettledInterest());
        console.log("keeper passes / that liquidated / that parked:", _handler.numKeeperPasses());
        console.log("  that liquidated / that parked:", _handler.numKeeperLiquidations(), _handler.numParkedPasses());
        console.log("borrow / repay / swap:", _handler.numBorrow(), _handler.numRepay(), _handler.numSwap());
        console.log("pair lend / unlend:", _handler.numLendOk(), _handler.numUnlendOk());
        console.log("repay re-homes onto a position:", _handler.numRehomeCredits());
        console.log("max L0 / L1:", _handler.maxSupplyIndex0(), _handler.maxSupplyIndex1());
    }
}
