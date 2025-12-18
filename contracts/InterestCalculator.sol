// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "prb-math/contracts/PRBMathUD60x18.sol";

/**
 * @title InterestCalculator
 * @notice Contract for calculating compound interest and managing borrow index
 * @dev Deployed separately to reduce main contract size
 */
contract InterestCalculator {
    // ============ Custom Errors ============
    error CalculationOverflow();
    error IndexOverflow();

    // ============ Constants ============
    uint256 private constant SECONDS_PER_YEAR = 365 * 24 * 60 * 60;
    uint256 private constant BASIS_POINTS = 10000;
    uint256 private constant ONE_E18 = 1e18;

    /**
     * @notice Calculate compound interest
     */
    function calculateInterest(
        uint256 principal,
        uint256 blocksElapsed,
        uint256 rateBps,
        uint256 blockTimeSeconds,
        uint256 maxBlocksForInterest
    ) external pure returns (uint256 interest) {
        if (blocksElapsed == 0 || principal == 0 || rateBps == 0) return 0;

        if (blocksElapsed > maxBlocksForInterest) blocksElapsed = maxBlocksForInterest;

        uint256 blocksPerYear = SECONDS_PER_YEAR / blockTimeSeconds;
        if (blocksPerYear == 0) revert CalculationOverflow();

        uint256 ratePerBlock = (rateBps * ONE_E18) / (blocksPerYear * BASIS_POINTS);
        uint256 onePlusRate = ONE_E18 + ratePerBlock;

        uint256 exponentiated = PRBMathUD60x18.powu(onePlusRate, blocksElapsed);
        if (exponentiated < ONE_E18) revert CalculationOverflow();

        uint256 multiplier = exponentiated - ONE_E18;
        if (multiplier == 0) return 0;

        if (principal > type(uint256).max / multiplier) revert CalculationOverflow();
        interest = (principal * multiplier) / ONE_E18;
    }

    function getRatePerBlock(
        uint256 rateBps,
        uint256 blockTimeSeconds
    ) public pure returns (uint256 ratePerBlock) {
        if (rateBps == 0) return 0;

        uint256 blocksPerYear = SECONDS_PER_YEAR / blockTimeSeconds;
        if (blocksPerYear == 0) revert CalculationOverflow();

        ratePerBlock = (rateBps * ONE_E18) / (blocksPerYear * BASIS_POINTS);
    }

    /**
     * @notice Calculate new borrow index (state-modifying version)
     * @dev IMPORTANT: This implementation caps blocksElapsed, and still sets lastUpdateBlock to currentBlock.
     *      This intentionally caps accrual to avoid overflow / unbounded growth.
     */
    function updateBorrowIndex(
        uint256 currentIndex,
        uint256 lastUpdateBlock,
        uint256 rateBps,
        uint256 blockTimeSeconds,
        uint256 maxBlocksForInterest,
        uint256 currentBlock
    ) external pure returns (uint256 newIndex, uint256 newLastUpdateBlock) {
        if (currentBlock <= lastUpdateBlock) return (currentIndex, lastUpdateBlock);

        uint256 blocksElapsed = currentBlock - lastUpdateBlock;
        if (blocksElapsed > maxBlocksForInterest) blocksElapsed = maxBlocksForInterest;
        if (blocksElapsed == 0) return (currentIndex, lastUpdateBlock);

        if (currentIndex == 0) revert IndexOverflow();

        uint256 ratePerBlock = getRatePerBlock(rateBps, blockTimeSeconds);
        uint256 multiplier = PRBMathUD60x18.powu(ONE_E18 + ratePerBlock, blocksElapsed);
        if (multiplier < ONE_E18) revert IndexOverflow();

        if (currentIndex > type(uint256).max / multiplier) revert IndexOverflow();

        newIndex = (currentIndex * multiplier) / ONE_E18;
        newLastUpdateBlock = currentBlock;
    }

    function getCurrentBorrowIndexView(
        uint256 currentIndex,
        uint256 lastUpdateBlock,
        uint256 rateBps,
        uint256 blockTimeSeconds,
        uint256 maxBlocksForInterest,
        uint256 currentBlock
    ) external pure returns (uint256 calculatedIndex) {
        if (currentBlock <= lastUpdateBlock) return currentIndex;

        uint256 blocksElapsed = currentBlock - lastUpdateBlock;
        if (blocksElapsed > maxBlocksForInterest) blocksElapsed = maxBlocksForInterest;
        if (blocksElapsed == 0) return currentIndex;

        if (currentIndex == 0) revert IndexOverflow();

        uint256 ratePerBlock = getRatePerBlock(rateBps, blockTimeSeconds);
        uint256 multiplier = PRBMathUD60x18.powu(ONE_E18 + ratePerBlock, blocksElapsed);
        if (multiplier < ONE_E18) revert IndexOverflow();

        if (currentIndex > type(uint256).max / multiplier) revert IndexOverflow();

        calculatedIndex = (currentIndex * multiplier) / ONE_E18;
        if (calculatedIndex < ONE_E18) revert IndexOverflow();
        return calculatedIndex;
    }
}
