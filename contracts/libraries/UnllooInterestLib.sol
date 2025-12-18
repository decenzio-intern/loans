// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../IUnlloo.sol";
import "../InterestCalculator.sol";
import "../errors/UnllooErrors.sol";

library UnllooInterestLib {
    /**
     * @notice Calculate accrued interest for a loan, using borrow index math.
     * @dev Interest continues accruing after due date (overdue) by design.
     */
    function calculateAccruedInterest(
        IUnlloo.Loan memory loan,
        uint256 borrowIndexAtStart,
        uint256 currentBorrowIndex,
        uint256 lastUpdateBlock,
        uint256 borrowerRateBps,
        uint256 blockTimeSeconds,
        uint256 maxBlocksForInterest,
        InterestCalculator interestCalculator
    ) internal view returns (uint256 interest) {
        if (loan.principal == 0 || loan.startBlock == 0) return 0;
        if (borrowIndexAtStart == 0) revert UnllooErrors.CalculationOverflow();

        // Bring global index current (view), using configured cap inside InterestCalculator.
        uint256 currentIndex = interestCalculator.getCurrentBorrowIndexView(
            currentBorrowIndex,
            lastUpdateBlock,
            borrowerRateBps,
            blockTimeSeconds,
            maxBlocksForInterest,
            block.number
        );

        if (currentIndex < 1e18 || borrowIndexAtStart < 1e18 || currentIndex < borrowIndexAtStart) {
            revert UnllooErrors.CalculationOverflow();
        }
        if (loan.principal > type(uint256).max / currentIndex) {
            revert UnllooErrors.CalculationOverflow();
        }

        uint256 currentDebt = (loan.principal * currentIndex) / borrowIndexAtStart;
        if (currentDebt <= loan.principal) return 0;

        interest = currentDebt - loan.principal;
        return interest;
    }
}
