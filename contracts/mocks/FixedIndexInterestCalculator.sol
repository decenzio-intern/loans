//SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @title FixedIndexInterestCalculator
 * @notice Malicious/broken InterestCalculator replacement for testing trust boundaries.
 * @dev Implements the same external surface as `InterestCalculator` but returns a fixed index,
 *      allowing tests to force `currentIndex < 1e18` or `currentIndex < borrowIndexAtStart`.
 */
contract FixedIndexInterestCalculator {
    uint256 public immutable fixedIndex;

    constructor(uint256 fixedIndex_) {
        fixedIndex = fixedIndex_;
    }

    function calculateInterest(
        uint256,
        uint256,
        uint256,
        uint256,
        uint256
    ) external pure returns (uint256 interest) {
        return 0;
    }

    function getRatePerBlock(uint256, uint256) public pure returns (uint256 ratePerBlock) {
        // Just return a non-reverting value so `updateInterestCalculator()` accepts this contract.
        return 1;
    }

    function updateBorrowIndex(
        uint256,
        uint256,
        uint256,
        uint256,
        uint256,
        uint256 currentBlock
    ) external view returns (uint256 newIndex, uint256 newLastUpdateBlock) {
        return (fixedIndex, currentBlock);
    }

    function getCurrentBorrowIndexView(
        uint256,
        uint256,
        uint256,
        uint256,
        uint256,
        uint256
    ) external view returns (uint256 calculatedIndex) {
        return fixedIndex;
    }
}

