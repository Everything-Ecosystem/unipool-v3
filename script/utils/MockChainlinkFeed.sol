// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

/**
 * @title MockChainlinkAggregator
 * @notice Development stand-in for a Chainlink aggregator, not part of the protocol: the owner posts rounds, each
 * emitting the `AnswerUpdated` an indexer records, and `latestRoundData` answers the newest. Deployed behind a
 * {MockChainlinkProxy} on local development chains.
 */
contract MockChainlinkAggregator {
    /// @notice A round the aggregator answered.
    /// @param answer The price, in `decimals` decimals.
    /// @param updatedAt The chain time the round was posted at.
    struct Round {
        int256 answer;
        uint256 updatedAt;
    }

    /// @notice Chainlink's round event, the one an indexer follows.
    /// @param current The round's answer.
    /// @param roundId The aggregator's own round counter.
    /// @param updatedAt The chain time the round was posted at.
    event AnswerUpdated(int256 indexed current, uint256 indexed roundId, uint256 updatedAt);

    /// @notice The sender is not the owner, the one account that posts rounds.
    error NotOwner(address sender);

    /// @notice The decimals of every answer.
    uint8 public immutable DECIMALS;

    /// @notice The account that posts rounds.
    address public immutable OWNER;

    /// @notice The feed's label, as Chainlink describes a feed ("ETH / USD").
    string public description;

    /// @notice The newest round's id; rounds count from one.
    uint80 public latestRound;

    mapping(uint80 roundId => Round) internal _rounds;

    /**
     * @param decimals_ The decimals of every answer.
     * @param description_ The feed's label.
     * @param initialAnswer The first round, posted at deployment.
     */
    constructor(uint8 decimals_, string memory description_, int256 initialAnswer) {
        DECIMALS = decimals_;
        OWNER = msg.sender;
        description = description_;
        _post(initialAnswer);
    }

    /**
     * @notice Posts a round.
     * @param answer The round's answer, in `decimals` decimals.
     */
    function updateAnswer(int256 answer) external {
        require(msg.sender == OWNER, NotOwner(msg.sender));
        _post(answer);
    }

    /// @notice The decimals of every answer, as `AggregatorV3Interface` names it.
    /// @return decimals_ The decimals.
    function decimals() external view returns (uint8 decimals_) {
        decimals_ = DECIMALS;
    }

    /**
     * @notice The newest round, in the `AggregatorV3Interface` shape.
     * @return roundId The aggregator's own round counter.
     * @return answer The round's answer.
     * @return startedAt The chain time the round was posted at.
     * @return updatedAt The chain time the round was posted at.
     * @return answeredInRound The round the answer was computed in: the round itself.
     */
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound)
    {
        roundId = latestRound;
        Round storage round = _rounds[roundId];
        answer = round.answer;
        startedAt = round.updatedAt;
        updatedAt = round.updatedAt;
        answeredInRound = roundId;
    }

    /// @notice Records a round and emits it.
    /// @param answer The round's answer.
    function _post(int256 answer) internal {
        latestRound += 1;
        _rounds[latestRound] = Round({ answer: answer, updatedAt: block.timestamp });
        emit AnswerUpdated(answer, latestRound, block.timestamp);
    }
}

/**
 * @title MockChainlinkProxy
 * @notice Development stand-in for Chainlink's `AggregatorProxy`, not part of the protocol: forwards every read to
 * the aggregator behind it and emits nothing, as the real proxy does. Its round ids pack a phase into the high bits
 * the way the real proxy does, so a reader that unpacks them is exercised.
 */
contract MockChainlinkProxy {
    /// @notice The phase the proxy reports: the real proxy increments it at every aggregator upgrade.
    uint16 public constant PHASE_ID = 1;

    /// @notice The aggregator behind the proxy.
    MockChainlinkAggregator public immutable AGGREGATOR;

    /// @param aggregator_ The aggregator behind the proxy.
    constructor(MockChainlinkAggregator aggregator_) {
        AGGREGATOR = aggregator_;
    }

    /// @notice The aggregator behind the proxy, as `AggregatorProxy` names it.
    /// @return aggregator_ The aggregator.
    function aggregator() external view returns (address aggregator_) {
        aggregator_ = address(AGGREGATOR);
    }

    /// @notice The decimals of every answer.
    /// @return decimals_ The decimals.
    function decimals() external view returns (uint8 decimals_) {
        decimals_ = AGGREGATOR.DECIMALS();
    }

    /// @notice The feed's label.
    /// @return description_ The label.
    function description() external view returns (string memory description_) {
        description_ = AGGREGATOR.description();
    }

    /**
     * @notice The newest round, with the proxy's phase packed into the round ids.
     * @return roundId The phase in the high 16 bits, the aggregator's own counter in the low 64.
     * @return answer The round's answer.
     * @return startedAt The chain time the round was posted at.
     * @return updatedAt The chain time the round was posted at.
     * @return answeredInRound The round the answer was computed in, packed the same way.
     */
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound)
    {
        (roundId, answer, startedAt, updatedAt, answeredInRound) = AGGREGATOR.latestRoundData();
        roundId = _packed(roundId);
        answeredInRound = _packed(answeredInRound);
    }

    /// @notice Packs the phase into an aggregator round id.
    /// @param aggregatorRoundId The aggregator's own counter.
    /// @return packed_ The proxy round id.
    function _packed(uint80 aggregatorRoundId) internal pure returns (uint80 packed_) {
        packed_ = (uint80(PHASE_ID) << 64) | aggregatorRoundId;
    }
}
