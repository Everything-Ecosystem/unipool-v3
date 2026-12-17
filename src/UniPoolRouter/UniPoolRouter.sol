// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.38;

import { Ownable2StepUpgradeable } from "@openzeppelin-contracts-upgradeable-5/access/Ownable2StepUpgradeable.sol";
import { UUPSUpgradeable } from "@openzeppelin-contracts-upgradeable-5/proxy/utils/UUPSUpgradeable.sol";
import { IWETH9 } from "@uniswap/v4-periphery/src/interfaces/external/IWETH9.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

import { IMorpho } from "../interfaces/IMorpho.sol";
import { IUniPoolFactory } from "../interfaces/IUniPoolFactory.sol";
import { IUniPoolRouter } from "../interfaces/IUniPoolRouter.sol";
import { Commands } from "./Commands.sol";
import { Dispatcher } from "./Dispatcher.sol";
import { RouterImmutables } from "./RouterImmutables.sol";
import { UniPoolRouterUtils as Utils } from "./libraries/UniPoolRouterUtils.sol";

/**
 * @title UniPool Router
 * @notice Router contract for executing a sequence of UniPool commands. Lives behind a UUPS proxy: the factory,
 * Permit2 and WETH9 are immutables of the implementation, the venues it is wired to sit in its own ERC-7201 storage,
 * and the owner can switch the implementation.
 */
contract UniPoolRouter is IUniPoolRouter, UUPSUpgradeable, Ownable2StepUpgradeable, Dispatcher {
    /// @param factory The UniPool factory.
    /// @param permit2 The Permit2 contract.
    /// @param weth9 The WETH9 contract.
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(IUniPoolFactory factory, IAllowanceTransfer permit2, IWETH9 weth9)
        RouterImmutables(factory, permit2, weth9)
    {
        _disableInitializers();
    }

    /// @inheritdoc IUniPoolRouter
    function initialize(address owner, address enso, IMorpho morpho, address nordstern) external initializer {
        _initialize(owner, enso, morpho, nordstern);
    }

    /// @inheritdoc IUniPoolRouter
    function initializeWithKyber(address owner, address enso, IMorpho morpho, address nordstern, address kyber)
        external
        initializer
    {
        _initialize(owner, enso, morpho, nordstern);
        _setKyber(kyber);
    }

    /// @inheritdoc UUPSUpgradeable
    function _authorizeUpgrade(address newImplementation) internal view override onlyOwner {
        IUniPoolRouter next = IUniPoolRouter(newImplementation);
        IUniPoolFactory nextFactory = next.getFactory();
        require(
            nextFactory == FACTORY || address(FACTORY) == address(0),
            RouterUpgradeRepointsFactory({ factory: address(FACTORY), next: address(nextFactory) })
        );
        IAllowanceTransfer nextPermit2 = next.getPermit2();
        require(
            nextPermit2 == PERMIT2,
            RouterUpgradeRepointsPermit2({ permit2: address(PERMIT2), next: address(nextPermit2) })
        );
        IWETH9 nextWeth9 = next.getWeth9();
        require(nextWeth9 == WETH9, RouterUpgradeRepointsWeth9({ weth9: address(WETH9), next: address(nextWeth9) }));
    }

    /// @inheritdoc IUniPoolRouter
    function setMorpho(address morpho) external onlyOwner {
        _setMorpho(morpho);
    }

    /// @inheritdoc IUniPoolRouter
    function setEnso(address enso) external onlyOwner {
        _setEnso(enso);
    }

    /// @inheritdoc IUniPoolRouter
    function setNordstern(address nordstern) external onlyOwner {
        _setNordstern(nordstern);
    }

    /// @inheritdoc IUniPoolRouter
    function setKyber(address kyber) external onlyOwner {
        _setKyber(kyber);
    }

    /// @inheritdoc IUniPoolRouter
    function getFactory() external view returns (IUniPoolFactory factory_) {
        factory_ = FACTORY;
    }

    /// @inheritdoc IUniPoolRouter
    function getPermit2() external view returns (IAllowanceTransfer permit2_) {
        permit2_ = PERMIT2;
    }

    /// @inheritdoc IUniPoolRouter
    function getWeth9() external view returns (IWETH9 weth9_) {
        weth9_ = WETH9;
    }

    /// @inheritdoc IUniPoolRouter
    function getMorpho() external view returns (IMorpho morpho_) {
        morpho_ = Utils._getMainStorage().morpho;
    }

    /// @inheritdoc IUniPoolRouter
    function getEnso() external view returns (address enso_) {
        enso_ = Utils._getMainStorage().enso;
    }

    /// @inheritdoc IUniPoolRouter
    function getNordstern() external view returns (address nordstern_) {
        nordstern_ = Utils._getMainStorage().nordstern;
    }

    /// @inheritdoc IUniPoolRouter
    function getKyber() external view returns (address kyber_) {
        kyber_ = Utils._getMainStorage().kyber;
    }

    receive() external payable {
        require(msg.sender == address(WETH9), RouterInvalidEthSender());
    }

    modifier checkDeadline(uint256 deadline) {
        _checkDeadline(deadline);
        _;
    }

    /// @inheritdoc IUniPoolRouter
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline)
        external
        payable
        checkDeadline(deadline)
    {
        execute(commands, inputs);
    }

    /// @inheritdoc IUniPoolRouter
    function execute(bytes calldata commands, bytes[] calldata inputs) public payable isNotLocked {
        uint256 numberOfCommands = commands.length;
        require(inputs.length == numberOfCommands, RouterLengthMismatch());

        for (uint256 commandIndex = 0; commandIndex < numberOfCommands; commandIndex++) {
            bytes1 command = commands[commandIndex];

            if (_successRequired(command)) {
                (bool success, bytes memory output) = _dispatch(command, inputs[commandIndex]);
                require(success, RouterExecutionFailed({ commandIndex: commandIndex, message: output }));
            } else {
                _tolerantDispatch(command, inputs[commandIndex]);
            }
        }
    }

    /// @inheritdoc IUniPoolRouter
    function dispatch(bytes1 command, bytes calldata input) external returns (bool success_, bytes memory output_) {
        require(msg.sender == address(this), RouterInvalidSelfCall());
        (success_, output_) = _dispatch(command, input);
    }

    /// @notice Runs a {Commands.FLAG_ALLOW_REVERT} command in an isolated call frame so its revert is caught and the
    /// batch continues; an undefined opcode still aborts so a flagged typo cannot be silently skipped.
    /// @param command The command byte (type + flags).
    /// @param input ABI-encoded arguments for the command.
    function _tolerantDispatch(bytes1 command, bytes calldata input) private {
        (bool success, bytes memory output) = address(this).call(abi.encodeCall(this.dispatch, (command, input)));
        if (success) {
            return;
        }
        // an undefined opcode is a malformed batch, not a tolerable failure: always abort regardless of the flag
        // forge-lint: disable-next-line(unsafe-typecast)
        if (output.length >= 4 && bytes4(output) == IUniPoolRouter.InvalidCommandType.selector) {
            revert IUniPoolRouter.InvalidCommandType(uint8(command & Commands.COMMAND_TYPE_MASK));
        }
    }

    /// @param deadline Unix timestamp after which the transaction reverts.
    function _checkDeadline(uint256 deadline) internal view {
        // forge-lint: disable-next-line(block-timestamp)
        require(block.timestamp <= deadline, RouterTransactionDeadlinePassed());
    }

    /// @notice A command without {Commands.FLAG_ALLOW_REVERT} must succeed; flagged commands may fail silently.
    /// @param command The command byte (type + flags).
    /// @return successRequired_ True when the command must succeed.
    function _successRequired(bytes1 command) internal pure returns (bool successRequired_) {
        successRequired_ = command & Commands.FLAG_ALLOW_REVERT == 0;
    }

    /// @notice Runs every OpenZeppelin parent initializer and wires the venues both initializers take.
    /// @param owner The owner of the Router.
    /// @param enso The Enso v2 router. Must not be the zero address.
    /// @param morpho The Morpho Blue contract; zero leaves it unwired.
    /// @param nordstern The Nordstern Guard; zero leaves it unwired.
    function _initialize(address owner, address enso, IMorpho morpho, address nordstern) private {
        __Ownable_init(owner);
        __Ownable2Step_init();
        __UUPSUpgradeable_init();

        _setEnso(enso);
        if (address(morpho) != address(0)) _setMorpho(address(morpho));
        if (nordstern != address(0)) _setNordstern(nordstern);
    }

    /// @notice Sets the Enso router and emits the update.
    /// @param enso The Enso v2 router. Must not be the zero address.
    function _setEnso(address enso) private {
        require(enso != address(0), RouterZeroAddress());
        Utils._getMainStorage().enso = enso;
        emit EnsoUpdated(enso);
    }

    /// @notice Sets the Morpho flash source and emits the update.
    /// @param morpho The Morpho Blue contract. Must not be the zero address.
    function _setMorpho(address morpho) private {
        require(morpho != address(0), RouterZeroAddress());
        Utils._getMainStorage().morpho = IMorpho(morpho);
        emit MorphoUpdated(morpho);
    }

    /// @notice Sets the Nordstern Guard and emits the update.
    /// @param nordstern The Nordstern Guard. Must not be the zero address.
    function _setNordstern(address nordstern) private {
        require(nordstern != address(0), RouterZeroAddress());
        Utils._getMainStorage().nordstern = nordstern;
        emit NordsternUpdated(nordstern);
    }

    /// @notice Sets the KyberSwap router and emits the update.
    /// @param kyber The KyberSwap MetaAggregationRouterV2. Must not be the zero address.
    function _setKyber(address kyber) private {
        require(kyber != address(0), RouterZeroAddress());
        Utils._getMainStorage().kyber = kyber;
        emit KyberUpdated(kyber);
    }
}
