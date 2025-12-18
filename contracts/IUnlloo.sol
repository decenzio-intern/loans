// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IUnlloo {
    enum LoanStatus {
        Pending,
        Approved,
        Active,
        UnpaidDebt,
        Rejected,
        Repaid
    }

    struct Loan {
        uint256 loanId;
        address borrower;
        LoanStatus status;
        uint16 walletReputation;
        uint256 loanAmount;
        uint256 loanDurationBlocks;
        uint256 chainId;
        uint256 requestBlock;
        uint256 approvalBlock;
        address token;
        uint256 principal;
        uint256 interest;
        uint256 amountRepaid;
        uint256 startBlock;
        uint256 deadlineBlock;
        uint256 protocolFee;
        uint256 protocolFeePercentageAtBorrow;
    }

    struct LiquidityPool {
        address token;
        uint256 totalLiquidity;
        uint256 borrowedAmount;
    }

    struct LenderPosition {
        address lender;
        address token;
        uint256 depositedAmount;
        uint256 depositBlock;
        uint256 lastWithdrawBlock;
    }

    // ===== Events =====

    event LoanRequestSubmitted(
        uint256 indexed loanId,
        address indexed wallet,
        uint16 walletReputation,
        uint256 loanAmount,
        uint256 loanDurationBlocks,
        uint256 blockNumber
    );

    event LoanRequestApproved(
        uint256 indexed loanId,
        address indexed wallet,
        uint256 approvalBlock
    );

    event LoanRequestRejected(
        uint256 indexed loanId,
        address indexed wallet,
        uint256 rejectionBlock
    );

    event LoanBorrowed(
        uint256 indexed loanId,
        address indexed borrower,
        address token,
        uint256 principal,
        uint256 interest,
        uint256 totalOwed,
        uint256 startBlock
    );

    event LoanRepaid(
        uint256 indexed loanId,
        address indexed borrower,
        address token,
        uint256 repaymentAmount,
        uint256 remainingBalance,
        uint256 blockNumber
    );

    event LoanMovedToUnpaidDebt(
        uint256 indexed loanId,
        address indexed borrower,
        uint256 deadlineBlock,
        uint256 blockNumber
    );

    event LiquidityDeposited(
        address indexed lender,
        address indexed token,
        uint256 amount,
        uint256 blockNumber
    );

    event LiquidityWithdrawn(
        address indexed lender,
        address indexed token,
        uint256 principalAmount,
        uint256 interestAmount,
        uint256 totalAmount,
        uint256 blockNumber
    );

    event ProtocolFeesWithdrawn(
        address indexed admin,
        address token,
        uint256 amount,
        uint256 blockNumber
    );

    event InterestRatesUpdated(
        uint256 newBorrowerRate,
        uint256 newLenderRate,
        uint256 blockNumber
    );

    event PoolAdded(
        address indexed token,
        uint256 blockNumber
    );

    event PoolRemoved(
        address indexed token,
        uint256 blockNumber
    );

    event PoolLoanLimitsUpdated(
        address indexed token,
        uint256 minLoanAmount,
        uint256 maxLoanAmount,
        uint256 blockNumber
    );

    event InterestCalculatorUpdated(
        address indexed newInterestCalculator,
        uint256 blockNumber
    );

    event ETHReceived(
        address indexed sender,
        uint256 amount,
        uint256 blockNumber
    );

    event ETHWithdrawn(
        address indexed admin,
        uint256 amount,
        uint256 blockNumber
    );

    event EmergencyWithdraw(
        address indexed token,
        uint256 amount,
        uint256 blockNumber
    );

    event MinReputationUpdated(
        uint16 oldMinReputation,
        uint16 newMinReputation,
        uint256 blockNumber
    );

    event ProtocolFeePercentageUpdated(
        uint256 oldFeePercentage,
        uint256 newFeePercentage,
        uint256 blockNumber
    );

    event CooldownBlocksUpdated(
        uint256 oldCooldownBlocks,
        uint256 newCooldownBlocks,
        uint256 blockNumber
    );

    event BlockTimeUpdated(
        uint256 oldBlockTime,
        uint256 newBlockTime,
        uint256 blockNumber
    );

    // ===== Core User Actions =====

    function submitLoanRequest(
        uint16 walletReputation,
        address token,
        uint256 loanAmount,
        uint256 loanDurationBlocks
    ) external returns (uint256 loanId);

    function approveLoanRequest(uint256 loanId) external;

    function rejectLoanRequest(uint256 loanId) external;

    function borrow(uint256 loanId, uint256 tokenAmount) external;

    function getMaxBorrowableAmount(uint256 loanId) external view returns (uint256 maxTokenAmount);

    function repay(uint256 loanId, uint256 amount) external;

    function depositLiquidity(address token, uint256 amount) external;

    function withdrawLiquidity(address token, uint256 amount) external;

    function getLenderPosition(address lender, address token)
        external
        view
        returns (
            uint256 depositedAmount,
            uint256 accruedInterest,
            uint256 totalWithdrawable
        );

    // ===== Loan Views =====

    function getLoan(uint256 loanId) external view returns (Loan memory loan);

    function getAccruedInterest(uint256 loanId) external view returns (uint256 accruedInterest);

    function getTotalOwed(uint256 loanId) external view returns (uint256 totalOwed);

    function getRemainingBalance(uint256 loanId) external view returns (uint256 remainingBalance);

    function getCurrentBorrowIndex() external view returns (uint256 currentIndex);

    function getLoansByBorrower(address borrower) external view returns (uint256[] memory);

    function getLoansByStatus(LoanStatus status, uint256 offset, uint256 limit)
        external
        view
        returns (uint256[] memory loanIds);

    function getLiquidityPool(address token) external view returns (LiquidityPool memory pool);

    function getActiveLenderCount(address token) external view returns (uint256 count);

    function hasUnpaidDebt(address user) external view returns (bool hasDebt);

    function getActiveLoanByBorrower(address borrower) external view returns (uint256 loanId);

    function getProtocolFees(address token) external view returns (uint256 balance);

    function canSubmitRequest(address user) external view returns (bool);

    function getCooldownEndBlock(address user) external view returns (uint256 cooldownEndBlock);

    // ===== Admin Actions =====

    function pause() external;

    function unpause() external;

    function withdrawETH(uint256 amount) external;

    function updateMinReputation(uint16 newMinReputation) external;

    function updateInterestRates(uint256 newBorrowerRate, uint256 newLenderRate) external;

    function updateProtocolFeePercentage(uint256 newFeePercentage) external;

    function updateCooldownBlocks(uint256 newCooldownBlocks) external;

    function addLiquidityPool(address token, uint256 minLoanAmount, uint256 maxLoanAmount) external;

    function removeLiquidityPool(address token) external;

    function updatePoolLoanLimits(address token, uint256 minLoanAmount, uint256 maxLoanAmount) external;

    function getPoolLoanLimits(address token) external view returns (uint256 minLoanAmount, uint256 maxLoanAmount);

    function withdrawProtocolFees(address token, uint256 amount) external;

    function renounceOwnership() external;

    function transferOwnership(address newOwner) external;

    // ===== Public Getters (storage layout) =====

    function loanCounter() external view returns (uint256);

    function loans(uint256) external view returns (
        uint256 loanId,
        address borrower,
        LoanStatus status,
        uint16 walletReputation,
        uint256 loanAmount,
        uint256 loanDurationBlocks,
        uint256 chainId,
        uint256 requestBlock,
        uint256 approvalBlock,
        address token,
        uint256 principal,
        uint256 interest,
        uint256 amountRepaid,
        uint256 startBlock,
        uint256 deadlineBlock,
        uint256 protocolFee,
        uint256 protocolFeePercentageAtBorrow
    );

    function borrowerLoans(address) external view returns (uint256[] memory);

    function loansByStatus(LoanStatus) external view returns (uint256[] memory);

    function pools(address) external view returns (
        address token,
        uint256 totalLiquidity,
        uint256 borrowedAmount
    );

    function lenderPositions(address, address) external view returns (
        address lender,
        address token,
        uint256 depositedAmount,
        uint256 depositBlock,
        uint256 lastWithdrawBlock
    );

    function lastRequestBlock(address) external view returns (uint256);

    function protocolFees(address) external view returns (uint256);

    function minReputation() external view returns (uint16);

    function borrowerRateBps() external view returns (uint256);

    function lenderRateBps() external view returns (uint256);

    function protocolFeePercentageBps() external view returns (uint256);

    function cooldownBlocks() external view returns (uint256);

    function defaultToken() external view returns (address);

    function owner() external view returns (address);

    // ===== Constants / Immutables Getters =====

    function BLOCK_TIME_SECONDS() external view returns (uint256);

    function minLoanAmountPerPool(address) external view returns (uint256);

    function maxLoanAmountPerPool(address) external view returns (uint256);

    function MIN_LOAN_DURATION_BLOCKS() external view returns (uint256);

    function MAX_LOAN_DURATION_BLOCKS() external view returns (uint256);

    function MAX_BLOCKS_FOR_INTEREST() external view returns (uint256);

    function MAX_PENDING_LOANS_PER_USER() external view returns (uint256);

    function APPROVED_LOAN_EXPIRY_BLOCKS() external view returns (uint256);

    // ===== Index-based interest getters =====

    function borrowIndex() external view returns (uint256);

    function lastUpdateBlock() external view returns (uint256);

    function loanBorrowIndexAtStart(uint256) external view returns (uint256);

    /// @notice Total interest paid in the current index “epoch” for this loan
    function loanInterestPaid(uint256) external view returns (uint256);

    /// @notice Principal amount at the time of borrowing (used for fee calculations)
    function loanInitialPrincipal(uint256) external view returns (uint256);
}
