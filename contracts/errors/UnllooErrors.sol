// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @title UnllooErrors
 * @notice Shared error definitions for Unlloo contract and libraries
 * @dev Prevents duplicate error definitions
 */
library UnllooErrors {
    error LoanNotFound(uint256 loanId);
    error LoanAlreadyInStatus(uint256 loanId, uint8 status);
    error CalculationOverflow();
}
