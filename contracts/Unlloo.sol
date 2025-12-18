// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "./utils/ReentrancyGuardUpgradeable.sol";

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import "./InterestCalculator.sol";
import "./IUnlloo.sol";
import "./libraries/UnllooStatusArray.sol";
import "./libraries/UnllooInterestLib.sol";
import "./errors/UnllooErrors.sol";

/**
 * @title Unlloo
 * @notice Decentralized lending protocol with reputation-based loan requests
 * @dev Upgradeable contract using proxy pattern
 *
 * Production changes:
 * - Fixes critical repay accounting bug (no double-subtraction of repaid amounts)
 * - Adds fair lender yield distribution via supply index (interest paid only)
 * - Protocol fees are segregated; do not block LP principal withdrawals
 * - Interest continues accruing after due date
 * - Owner-only expiry for Approved requests
 * - Optional public "mark overdue" for correct status transitions
 * - Strict ERC20 transfers (reverts on fee-on-transfer style behavior)
 */
contract Unlloo is
    IUnlloo,
    Initializable,
    OwnableUpgradeable,
    ReentrancyGuardUpgradeable,
    PausableUpgradeable
{
    using SafeERC20 for IERC20;

    // ============ Constants ============
    uint256 public constant MAX_BLOCKS_FOR_INTEREST = 10_000_000;
    uint256 public constant MAX_PENDING_LOANS_PER_USER = 1;

    uint256 public constant MAX_BORROWER_RATE = 5000; // 50%
    uint256 public constant MAX_LENDER_RATE = 3000;   // 30%
    uint256 public constant MIN_BORROWER_RATE = 500;  // 5%
    uint256 public constant MIN_LENDER_RATE = 300;    // 3%
    uint256 public constant MAX_PROTOCOL_FEE_PERCENTAGE = 5000; // 50%

    uint256 private constant INDEX_SCALE = 1e18;

    // ============ State Variables ============
    uint256 public override loanCounter;
    mapping(uint256 => Loan) public override loans;
    mapping(address => uint256[]) private _borrowerLoans;

    mapping(LoanStatus => uint256[]) private _loansByStatus;
    mapping(LoanStatus => mapping(uint256 => uint256)) private _loanStatusIndex;

    mapping(address => LiquidityPool) public override pools;
    mapping(address => mapping(address => LenderPosition)) public override lenderPositions;
    mapping(address => uint256) public override lastRequestBlock;
    mapping(address => uint256) public override protocolFees;

    mapping(address => uint256) public activeLenderCount;

    mapping(address => uint256) public override minLoanAmountPerPool;
    mapping(address => uint256) public override maxLoanAmountPerPool;

    uint16 public override minReputation;
    uint256 public override borrowerRateBps;
    uint256 public override lenderRateBps;
    uint256 public override protocolFeePercentageBps;
    uint256 public override cooldownBlocks;

    uint256 public override BLOCK_TIME_SECONDS;
    uint256 public override MIN_LOAN_DURATION_BLOCKS;
    uint256 public override MAX_LOAN_DURATION_BLOCKS;
    uint256 public override APPROVED_LOAN_EXPIRY_BLOCKS;

    address public override defaultToken;
    InterestCalculator public interestCalculator;

    // ============ Borrow Index State ============
    uint256 public override borrowIndex;
    uint256 public override lastUpdateBlock;
    mapping(uint256 => uint256) public override loanBorrowIndexAtStart;
    mapping(uint256 => uint256) public override loanInterestPaid;
    mapping(uint256 => uint256) public override loanInitialPrincipal;

    /// @notice One active loan per borrower; 0 if none
    mapping(address => uint256) private _activeLoanByBorrower;

    /// @notice Number of loans in UnpaidDebt status per borrower
    mapping(address => uint256) public unpaidDebtLoanCount;
    /// @notice Number of open requests (Pending or Approved) per borrower
    mapping(address => uint256) public openRequestCount;

    // ============ Lender Yield (Supply Index) ============
    mapping(address => uint256) public poolSupplyIndex; // token => index (1e18)
    mapping(address => uint256) public poolUndistributedInterest; // rounding dust bucket
    mapping(address => mapping(address => uint256)) public lenderSupplyIndex; // lender => token => index snapshot
    mapping(address => mapping(address => uint256)) public lenderAccruedInterest; // lender => token => accrued

    // ============ Per-pool active loan counters (avoid O(n) scans) ============
    mapping(address => uint256) public activeLoansPerPool;
    mapping(address => uint256) public unpaidDebtLoansPerPool;

    // ============ Custom Errors ============
    error NotBorrower(address caller, address borrower);
    error InvalidLoanStatus(LoanStatus current, LoanStatus required);
    error InvalidAmount(uint256 amount, uint256 min, uint256 max);
    error InvalidDuration(uint256 duration, uint256 min, uint256 max);
    error InsufficientLiquidity(uint256 requested, uint256 available);
    error CooldownNotExpired(address user, uint256 cooldownEndBlock);
    error HasUnpaidDebt(address user);
    error HasActiveLoan(address user);
    error ExceedsMaxPendingLoans(address user);
    error InvalidReputation(uint16 reputation, uint16 min);
    error InvalidPool(address token);
    error PoolExists(address token);
    error PoolNotEmpty(address token);
    error ActiveLoansUsingPool(address token);
    error InvalidRate(uint256 rate, uint256 min, uint256 max);
    error BorrowerRateBelowLenderRate(uint256 borrowerRate, uint256 lenderRate);
    error ApprovedLoanExpired(uint256 loanId, uint256 approvalBlock, uint256 expiryBlock);
    error OwnershipCannotBeRenounced();
    error InsufficientAllowance(uint256 required, uint256 actual);
    error InvalidOwner(address owner);
    error InvalidDefaultToken(address token);
    error InvalidBlockTime(uint256 blockTime);
    error InvalidInterestCalculator(address calculator);
    error InvalidPoolLoanLimits(uint256 minAmount, uint256 maxAmount);
    error UnsupportedTokenTransfer(address token); // fee-on-transfer / non-standard balance behavior
    error NotEnoughCash(uint256 requested, uint256 available);

    uint256[36] private __gap;

    // ============ Modifiers ============
    modifier loanExists(uint256 loanId) {
        if (loans[loanId].borrower == address(0)) revert UnllooErrors.LoanNotFound(loanId);
        _;
    }

    modifier onlyBorrower(uint256 loanId) {
        if (msg.sender != loans[loanId].borrower) revert NotBorrower(msg.sender, loans[loanId].borrower);
        _;
    }

    modifier validPool(address token) {
        if (token == address(0) || pools[token].token == address(0)) revert InvalidPool(token);
        _;
    }

    // ============ Initializer ============
    function initialize(
        address _defaultToken,
        uint256 _blockTimeSeconds,
        address initialOwner,
        address _interestCalculator,
        uint256 _defaultMinLoanAmount,
        uint256 _defaultMaxLoanAmount
    ) public initializer {
        if (initialOwner == address(0)) revert InvalidOwner(initialOwner);
        if (_defaultToken == address(0)) revert InvalidDefaultToken(address(0));
        if (_interestCalculator == address(0)) revert InvalidInterestCalculator(address(0));
        if (_blockTimeSeconds == 0 || _blockTimeSeconds > 86400) revert InvalidBlockTime(_blockTimeSeconds);

        if (_defaultMinLoanAmount == 0 || _defaultMaxLoanAmount == 0) {
            revert InvalidPoolLoanLimits(_defaultMinLoanAmount, _defaultMaxLoanAmount);
        }
        if (_defaultMinLoanAmount >= _defaultMaxLoanAmount) {
            revert InvalidPoolLoanLimits(_defaultMinLoanAmount, _defaultMaxLoanAmount);
        }

        __Ownable_init(initialOwner);
        __Pausable_init();
        __ReentrancyGuard_init();

        defaultToken = _defaultToken;
        BLOCK_TIME_SECONDS = _blockTimeSeconds;
        interestCalculator = InterestCalculator(_interestCalculator);

        _validateTokenDecimals(_defaultToken);

        pools[_defaultToken] = LiquidityPool({ token: _defaultToken, totalLiquidity: 0, borrowedAmount: 0 });
        minLoanAmountPerPool[_defaultToken] = _defaultMinLoanAmount;
        maxLoanAmountPerPool[_defaultToken] = _defaultMaxLoanAmount;

        // supply index starts at 1e18
        poolSupplyIndex[_defaultToken] = INDEX_SCALE;

        minReputation = 200;
        borrowerRateBps = 1200;
        lenderRateBps = 900;
        protocolFeePercentageBps = 2500;

        if (borrowerRateBps < MIN_BORROWER_RATE || borrowerRateBps > MAX_BORROWER_RATE) {
            revert InvalidRate(borrowerRateBps, MIN_BORROWER_RATE, MAX_BORROWER_RATE);
        }
        if (lenderRateBps < MIN_LENDER_RATE || lenderRateBps > MAX_LENDER_RATE) {
            revert InvalidRate(lenderRateBps, MIN_LENDER_RATE, MAX_LENDER_RATE);
        }
        if (borrowerRateBps < lenderRateBps) {
            revert BorrowerRateBelowLenderRate(borrowerRateBps, lenderRateBps);
        }
        if (protocolFeePercentageBps > MAX_PROTOCOL_FEE_PERCENTAGE) {
            revert InvalidRate(protocolFeePercentageBps, 0, MAX_PROTOCOL_FEE_PERCENTAGE);
        }

        uint256 blocksPerDay = (24 * 60 * 60) / BLOCK_TIME_SECONDS;
        if (blocksPerDay == 0) revert InvalidBlockTime(_blockTimeSeconds);
        uint256 blocksPerMonth = blocksPerDay * 30;

        MIN_LOAN_DURATION_BLOCKS = blocksPerDay;
        MAX_LOAN_DURATION_BLOCKS = blocksPerMonth * 2;
        APPROVED_LOAN_EXPIRY_BLOCKS = blocksPerDay * 30;
        cooldownBlocks = blocksPerDay;

        borrowIndex = INDEX_SCALE;
        lastUpdateBlock = block.number;
    }

    // ============ Loan Request Functions ============
    function submitLoanRequest(
        uint16 walletReputation,
        address token,
        uint256 loanAmount,
        uint256 loanDurationBlocks
    ) external override whenNotPaused nonReentrant returns (uint256 loanId) {
        if (walletReputation < minReputation || walletReputation > 1000) {
            revert InvalidReputation(walletReputation, minReputation);
        }
        if (token == address(0) || pools[token].token == address(0)) revert InvalidPool(token);

        (uint256 minLoanAmountToken, uint256 maxLoanAmountToken) = _getLoanLimits(token);

        if (loanAmount < minLoanAmountToken || loanAmount > maxLoanAmountToken) {
            revert InvalidAmount(loanAmount, minLoanAmountToken, maxLoanAmountToken);
        }
        if (loanDurationBlocks < MIN_LOAN_DURATION_BLOCKS || loanDurationBlocks > MAX_LOAN_DURATION_BLOCKS) {
            revert InvalidDuration(loanDurationBlocks, MIN_LOAN_DURATION_BLOCKS, MAX_LOAN_DURATION_BLOCKS);
        }
        if (hasUnpaidDebt(msg.sender)) revert HasUnpaidDebt(msg.sender);
        if (openRequestCount[msg.sender] >= MAX_PENDING_LOANS_PER_USER) revert ExceedsMaxPendingLoans(msg.sender);
        if (_activeLoanByBorrower[msg.sender] != 0) revert HasActiveLoan(msg.sender);

        if (lastRequestBlock[msg.sender] > 0) {
            uint256 cooldownEnd = lastRequestBlock[msg.sender] + cooldownBlocks;
            if (block.number < cooldownEnd) revert CooldownNotExpired(msg.sender, cooldownEnd);
        }

        loanId = ++loanCounter;

        loans[loanId] = Loan({
            loanId: loanId,
            borrower: msg.sender,
            status: LoanStatus.Pending,
            walletReputation: walletReputation,
            loanAmount: loanAmount,
            loanDurationBlocks: loanDurationBlocks,
            chainId: block.chainid,
            requestBlock: block.number,
            approvalBlock: 0,
            token: token,
            principal: 0,
            interest: 0,
            amountRepaid: 0, // informational only; not used for debt math
            startBlock: 0,
            deadlineBlock: 0,
            protocolFee: 0,
            protocolFeePercentageAtBorrow: 0
        });

        _borrowerLoans[msg.sender].push(loanId);
        UnllooStatusArray.add(_loansByStatus[LoanStatus.Pending], _loanStatusIndex[LoanStatus.Pending], loanId, LoanStatus.Pending);

        openRequestCount[msg.sender] += 1;
        lastRequestBlock[msg.sender] = block.number;

        emit LoanRequestSubmitted(loanId, msg.sender, walletReputation, loanAmount, loanDurationBlocks, block.number);
    }

    function approveLoanRequest(uint256 loanId)
        external
        override
        onlyOwner
        nonReentrant
        loanExists(loanId)
    {
        Loan storage loan = loans[loanId];

        if (loan.status != LoanStatus.Pending) revert InvalidLoanStatus(loan.status, LoanStatus.Pending);
        if (hasUnpaidDebt(loan.borrower)) revert HasUnpaidDebt(loan.borrower);
        if (_activeLoanByBorrower[loan.borrower] != 0) revert HasActiveLoan(loan.borrower);

        loan.status = LoanStatus.Approved;
        loan.approvalBlock = block.number;

        UnllooStatusArray.remove(_loansByStatus[LoanStatus.Pending], _loanStatusIndex[LoanStatus.Pending], loanId, LoanStatus.Pending);
        UnllooStatusArray.add(_loansByStatus[LoanStatus.Approved], _loanStatusIndex[LoanStatus.Approved], loanId, LoanStatus.Approved);

        emit LoanRequestApproved(loanId, loan.borrower, block.number);
    }

    function rejectLoanRequest(uint256 loanId)
        external
        override
        onlyOwner
        nonReentrant
        loanExists(loanId)
    {
        Loan storage loan = loans[loanId];
        if (loan.status != LoanStatus.Pending) revert InvalidLoanStatus(loan.status, LoanStatus.Pending);

        loan.status = LoanStatus.Rejected;

        UnllooStatusArray.remove(_loansByStatus[LoanStatus.Pending], _loanStatusIndex[LoanStatus.Pending], loanId, LoanStatus.Pending);
        UnllooStatusArray.add(_loansByStatus[LoanStatus.Rejected], _loanStatusIndex[LoanStatus.Rejected], loanId, LoanStatus.Rejected);

        if (openRequestCount[loan.borrower] > 0) openRequestCount[loan.borrower] -= 1;

        emit LoanRequestRejected(loanId, loan.borrower, block.number);
    }

    /**
     * @notice Owner-only expiry for Approved requests (prevents permanent openRequestCount lock)
     */
    function expireApprovedLoan(uint256 loanId)
        external
        onlyOwner
        nonReentrant
        loanExists(loanId)
    {
        Loan storage loan = loans[loanId];
        if (loan.status != LoanStatus.Approved) revert InvalidLoanStatus(loan.status, LoanStatus.Approved);

        uint256 expiryBlock = loan.approvalBlock + APPROVED_LOAN_EXPIRY_BLOCKS;
        if (block.number <= expiryBlock) {
            revert ApprovedLoanExpired(loanId, loan.approvalBlock, expiryBlock);
        }

        loan.status = LoanStatus.Rejected;

        UnllooStatusArray.remove(_loansByStatus[LoanStatus.Approved], _loanStatusIndex[LoanStatus.Approved], loanId, LoanStatus.Approved);
        UnllooStatusArray.add(_loansByStatus[LoanStatus.Rejected], _loanStatusIndex[LoanStatus.Rejected], loanId, LoanStatus.Rejected);

        if (openRequestCount[loan.borrower] > 0) openRequestCount[loan.borrower] -= 1;

        emit LoanRequestRejected(loanId, loan.borrower, block.number);
    }

    // ============ Borrowing Functions ============
    function borrow(
        uint256 loanId,
        uint256 tokenAmount
    ) external override whenNotPaused nonReentrant loanExists(loanId) onlyBorrower(loanId) {
        Loan storage loan = loans[loanId];

        if (loan.status != LoanStatus.Approved) revert InvalidLoanStatus(loan.status, LoanStatus.Approved);
        if (tokenAmount == 0) revert InvalidAmount(tokenAmount, 1, type(uint256).max);

        uint256 expiryBlock = loan.approvalBlock + APPROVED_LOAN_EXPIRY_BLOCKS;
        if (block.number > expiryBlock) revert ApprovedLoanExpired(loanId, loan.approvalBlock, expiryBlock);

        if (_activeLoanByBorrower[msg.sender] != 0) revert HasActiveLoan(msg.sender);

        address token = loan.token;
        if (token == address(0) || pools[token].token == address(0)) revert InvalidPool(token);

        uint256 maxTokenAmount = getMaxBorrowableAmount(loanId);
        if (tokenAmount > maxTokenAmount) revert InvalidAmount(tokenAmount, 1, maxTokenAmount);

        LiquidityPool storage pool = pools[token];

        if (pool.borrowedAmount > pool.totalLiquidity) revert InsufficientLiquidity(tokenAmount, 0);
        uint256 freeLiquidity = pool.totalLiquidity - pool.borrowedAmount;
        if (tokenAmount > freeLiquidity) revert InsufficientLiquidity(tokenAmount, freeLiquidity);

        if (loan.loanDurationBlocks > MAX_BLOCKS_FOR_INTEREST) {
            revert InvalidDuration(loan.loanDurationBlocks, 1, MAX_BLOCKS_FOR_INTEREST);
        }

        _accrueBorrowIndex();

        loanBorrowIndexAtStart[loanId] = borrowIndex;
        loanInterestPaid[loanId] = 0;
        loanInitialPrincipal[loanId] = tokenAmount;

        loan.status = LoanStatus.Active;
        loan.principal = tokenAmount;
        loan.interest = 0;
        loan.amountRepaid = 0;
        loan.startBlock = block.number;
        loan.deadlineBlock = block.number + loan.loanDurationBlocks;
        loan.protocolFee = 0;
        loan.protocolFeePercentageAtBorrow = protocolFeePercentageBps;

        UnllooStatusArray.remove(_loansByStatus[LoanStatus.Approved], _loanStatusIndex[LoanStatus.Approved], loanId, LoanStatus.Approved);
        UnllooStatusArray.add(_loansByStatus[LoanStatus.Active], _loanStatusIndex[LoanStatus.Active], loanId, LoanStatus.Active);

        _activeLoanByBorrower[loan.borrower] = loanId;

        if (openRequestCount[loan.borrower] > 0) openRequestCount[loan.borrower] -= 1;

        pool.borrowedAmount += tokenAmount;
        activeLoansPerPool[token] += 1;

        _safeTransferExact(token, msg.sender, tokenAmount);

        uint256 expectedInterest = interestCalculator.calculateInterest(
            tokenAmount,
            loan.loanDurationBlocks,
            borrowerRateBps,
            BLOCK_TIME_SECONDS,
            MAX_BLOCKS_FOR_INTEREST
        );
        uint256 expectedTotalOwed = tokenAmount + expectedInterest;

        emit LoanBorrowed(loanId, msg.sender, token, tokenAmount, expectedInterest, expectedTotalOwed, block.number);
    }

    function getMaxBorrowableAmount(uint256 loanId)
        public
        view
        override
        loanExists(loanId)
        returns (uint256 maxTokenAmount)
    {
        Loan memory loan = loans[loanId];
        if (loan.status != LoanStatus.Approved && loan.status != LoanStatus.Pending) return 0;
        return loan.loanAmount;
    }

    // ============ Repayment / Overdue ============
    /**
     * @notice Anyone can mark an overdue Active loan as UnpaidDebt (keeps status arrays & counters correct).
     */
    function markLoanOverdue(uint256 loanId)
        external
        nonReentrant
        loanExists(loanId)
    {
        Loan storage loan = loans[loanId];
        if (loan.status != LoanStatus.Active) revert InvalidLoanStatus(loan.status, LoanStatus.Active);
        if (loan.startBlock == 0 || loan.loanDurationBlocks == 0) revert InvalidLoanStatus(loan.status, LoanStatus.Active);

        uint256 deadline = loan.deadlineBlock != 0 ? loan.deadlineBlock : (loan.startBlock + loan.loanDurationBlocks);
        if (block.number < deadline) revert InvalidDuration(block.number, deadline, type(uint256).max);

        _transitionToUnpaidDebt(loanId, loan, deadline);
    }

    function repay(
        uint256 loanId,
        uint256 amount
    ) external override nonReentrant loanExists(loanId) onlyBorrower(loanId) {
        Loan storage loan = loans[loanId];

        if (loan.status != LoanStatus.Active && loan.status != LoanStatus.UnpaidDebt) {
            revert InvalidLoanStatus(loan.status, LoanStatus.Active);
        }
        if (amount == 0) revert InvalidAmount(amount, 1, type(uint256).max);
        if (loan.token == address(0) || pools[loan.token].token == address(0)) revert InvalidPool(loan.token);
        if (loan.startBlock == 0) revert InvalidLoanStatus(loan.status, LoanStatus.Active);

        _accrueBorrowIndex();

        // If overdue, transition to UnpaidDebt in storage (interest continues regardless, but state should be correct)
        if (loan.status == LoanStatus.Active) {
            uint256 deadline = loan.deadlineBlock != 0 ? loan.deadlineBlock : (loan.startBlock + loan.loanDurationBlocks);
            if (block.number >= deadline) {
                _transitionToUnpaidDebt(loanId, loan, deadline);
            }
        }

        // Interest due for current epoch (interest continues after due date by design)
        uint256 accruedInterest = _calculateAccruedInterest(loanId);
        uint256 alreadyPaidInterest = loanInterestPaid[loanId];
        uint256 interestDue = accruedInterest > alreadyPaidInterest ? accruedInterest - alreadyPaidInterest : 0;

        uint256 principalOutstanding = loan.principal;
        uint256 totalDue = principalOutstanding + interestDue;
        if (totalDue == 0) revert InvalidAmount(amount, 1, 0);
        // Allow callers to pass an amount larger than totalDue; we will only pull totalDue.
        // This prevents “1-block drift” from leaving tiny principal dust and breaking full repayment UX.
        uint256 payAmount = amount;
        if (payAmount > totalDue) payAmount = totalDue;

        // Pull funds (strict: disallow fee-on-transfer behavior)
        _safeTransferFromExact(loan.token, msg.sender, address(this), payAmount);

        // Split payment: interest first, then principal
        uint256 interestPayment = payAmount > interestDue ? interestDue : payAmount;
        uint256 principalPayment = payAmount - interestPayment;

        // Protocol fee on interest
        uint256 protocolFeeForPayment = 0;
        if (interestPayment > 0 && loan.protocolFeePercentageAtBorrow > 0) {
            protocolFeeForPayment = (interestPayment * loan.protocolFeePercentageAtBorrow) / 10000;
            if (protocolFeeForPayment > 0) {
                protocolFees[loan.token] += protocolFeeForPayment;
                loan.protocolFee += protocolFeeForPayment;
            }
        }

        // Distribute net interest to lenders via supply index
        uint256 lendersInterest = interestPayment - protocolFeeForPayment;
        if (lendersInterest > 0) _distributeInterestToLenders(loan.token, lendersInterest);

        // Record informational repayment (NOT used for debt math)
        loan.amountRepaid += payAmount;

        // Apply interest payment to epoch tracker
        if (interestPayment > 0) {
            loanInterestPaid[loanId] = alreadyPaidInterest + interestPayment;
        }

        // Apply principal payment
        if (principalPayment > 0) {
            if (principalPayment > loan.principal) principalPayment = loan.principal;
            loan.principal -= principalPayment;

            // Update pool borrowedAmount
            LiquidityPool storage pool = pools[loan.token];
            if (principalPayment > pool.borrowedAmount) {
                pool.borrowedAmount = 0;
            } else {
                pool.borrowedAmount -= principalPayment;
            }

            // Reset interest epoch for remaining principal
            loanBorrowIndexAtStart[loanId] = borrowIndex;
            loanInterestPaid[loanId] = 0;
        }

        // NOTE: We intentionally do NOT forgive principal “dust”.
        // Forgiving principal without receiving tokens breaks conservation and can cause LP withdrawals
        // to revert (NotEnoughCash). Borrowers must repay full principal; interest rounding already
        // floors naturally via index math.
        uint256 newAccrued = _calculateAccruedInterest(loanId);
        uint256 newInterestDue = newAccrued > loanInterestPaid[loanId] ? newAccrued - loanInterestPaid[loanId] : 0;
        uint256 newTotalDue = loan.principal + newInterestDue;

        if (loan.principal == 0 && newTotalDue == 0) {
            _finalizeRepaid(loanId, loan);
        }

        emit LoanRepaid(loanId, msg.sender, loan.token, payAmount, newTotalDue, block.number);
    }

    // ============ Liquidity Pool Functions ============
    function depositLiquidity(address token, uint256 amount)
        external
        override
        whenNotPaused
        nonReentrant
        validPool(token)
    {
        if (amount == 0) revert InvalidAmount(amount, 1, type(uint256).max);

        uint256 allowance = IERC20(token).allowance(msg.sender, address(this));
        if (allowance < amount) revert InsufficientAllowance(amount, allowance);

        _distributePendingInterest(token);
        _updateLenderAccrual(msg.sender, token);

        _safeTransferFromExact(token, msg.sender, address(this), amount);

        LenderPosition storage position = lenderPositions[msg.sender][token];
        bool isNewLender = position.lender == address(0);

        if (isNewLender) {
            position.lender = msg.sender;
            position.token = token;
            position.depositBlock = block.number;
            position.lastWithdrawBlock = block.number;
            activeLenderCount[token] += 1;
        }

        position.depositedAmount += amount;
        pools[token].totalLiquidity += amount;

        emit LiquidityDeposited(msg.sender, token, amount, block.number);
    }

    function withdrawLiquidity(address token, uint256 amount)
        external
        override
        whenNotPaused
        nonReentrant
        validPool(token)
    {
        if (amount == 0) revert InvalidAmount(amount, 1, type(uint256).max);

        _distributePendingInterest(token);
        _updateLenderAccrual(msg.sender, token);

        LenderPosition storage position = lenderPositions[msg.sender][token];
        if (position.lender == address(0) || position.depositedAmount == 0) revert InvalidAmount(amount, 1, 0);
        if (amount > position.depositedAmount) revert InvalidAmount(amount, 1, position.depositedAmount);

        LiquidityPool storage pool = pools[token];
        if (pool.borrowedAmount > pool.totalLiquidity) revert InsufficientLiquidity(amount, 0);

        uint256 freeLiquidity = pool.totalLiquidity - pool.borrowedAmount;
        if (amount > freeLiquidity) revert InsufficientLiquidity(amount, freeLiquidity);

        uint256 accrued = lenderAccruedInterest[msg.sender][token];

        uint256 interestToPay;
        if (amount == position.depositedAmount) {
            // Full withdrawal: pay all interest
            interestToPay = accrued;
        } else {
            // Partial: pay pro-rata
            interestToPay = (accrued * amount) / position.depositedAmount;
        }

        // Update storage before external call
        position.depositedAmount -= amount;
        position.lastWithdrawBlock = block.number;
        pool.totalLiquidity -= amount;

        if (interestToPay > 0) {
            lenderAccruedInterest[msg.sender][token] = accrued - interestToPay;
        }

        if (position.depositedAmount == 0) {
            delete lenderPositions[msg.sender][token];
            delete lenderSupplyIndex[msg.sender][token];
            delete lenderAccruedInterest[msg.sender][token];
            activeLenderCount[token] -= 1;
        }

        uint256 totalPayout = amount + interestToPay;

        // Ensure we do not spend reserved protocol fees
        uint256 balance = IERC20(token).balanceOf(address(this));
        if (balance < totalPayout) revert NotEnoughCash(totalPayout, balance);
        if (balance - totalPayout < protocolFees[token]) revert NotEnoughCash(totalPayout, balance - protocolFees[token]);

        _safeTransferExact(token, msg.sender, totalPayout);

        emit LiquidityWithdrawn(msg.sender, token, amount, interestToPay, totalPayout, block.number);
    }

    function getLenderPosition(address lender, address token)
        external
        view
        override
        returns (uint256 depositedAmount, uint256 accruedInterest, uint256 totalWithdrawable)
    {
        LenderPosition memory position = lenderPositions[lender][token];
        if (position.lender == address(0) || position.depositedAmount == 0) return (0, 0, 0);

        depositedAmount = position.depositedAmount;

        uint256 idx = poolSupplyIndex[token];
        uint256 und = poolUndistributedInterest[token];
        uint256 tl = pools[token].totalLiquidity;
        if (und > 0 && tl > 0) {
            idx += (und * INDEX_SCALE) / tl;
        }

        uint256 lenderIdx = lenderSupplyIndex[lender][token];
        uint256 pending = 0;
        if (idx > lenderIdx) {
            pending = (depositedAmount * (idx - lenderIdx)) / INDEX_SCALE;
        }

        accruedInterest = lenderAccruedInterest[lender][token] + pending;
        totalWithdrawable = depositedAmount + accruedInterest;
    }

    // ============ View Functions ============
    function _interestDue(uint256 loanId) internal view returns (uint256) {
        uint256 accrued = _calculateAccruedInterest(loanId);
        uint256 paid = loanInterestPaid[loanId];
        return accrued > paid ? accrued - paid : 0;
    }

    function _totalOwed(uint256 loanId) internal view returns (uint256) {
        return loans[loanId].principal + _interestDue(loanId);
    }

    function getLoan(uint256 loanId)
        external
        view
        override
        returns (Loan memory loan)
    {
        loan = loans[loanId];
        if (loan.borrower == address(0)) return loan;

        if (loan.status == LoanStatus.Active || loan.status == LoanStatus.UnpaidDebt) {
            loan.interest = _interestDue(loanId);

            // For UI: if overdue, reflect UnpaidDebt in the returned object (storage may lag until marked)
            uint256 deadline = loan.deadlineBlock;
            if (deadline == 0) deadline = loan.startBlock + loan.loanDurationBlocks;
            if (deadline != 0 && block.number >= deadline) {
                loan.status = LoanStatus.UnpaidDebt;
                loan.deadlineBlock = deadline;
            }
        }
    }

    function getAccruedInterest(uint256 loanId)
        external
        view
        override
        loanExists(loanId)
        returns (uint256 accruedInterest)
    {
        return _interestDue(loanId);
    }

    function getTotalOwed(uint256 loanId)
        external
        view
        override
        loanExists(loanId)
        returns (uint256 totalOwed)
    {
        return _totalOwed(loanId);
    }

    function getRemainingBalance(uint256 loanId)
        external
        view
        override
        loanExists(loanId)
        returns (uint256 remainingBalance)
    {
        return _totalOwed(loanId);
    }

    function getCurrentBorrowIndex()
        external
        view
        override
        returns (uint256 currentIndex)
    {
        return interestCalculator.getCurrentBorrowIndexView(
            borrowIndex,
            lastUpdateBlock,
            borrowerRateBps,
            BLOCK_TIME_SECONDS,
            MAX_BLOCKS_FOR_INTEREST,
            block.number
        );
    }

    function getLoansByBorrower(address borrower)
        external
        view
        override
        returns (uint256[] memory)
    {
        return _borrowerLoans[borrower];
    }

    function getLoansByStatus(
        LoanStatus status,
        uint256 offset,
        uint256 limit
    ) external view override returns (uint256[] memory loanIds) {
        uint256[] storage statusLoans = _loansByStatus[status];
        uint256 length = statusLoans.length;

        if (offset >= length || limit == 0) return loanIds;

        uint256 end = offset + limit;
        if (end > length) end = length;

        uint256 resultLength = end - offset;
        loanIds = new uint256[](resultLength);

        for (uint256 i = offset; i < end; i++) {
            loanIds[i - offset] = statusLoans[i];
        }
    }

    function getLiquidityPool(address token)
        external
        view
        override
        returns (LiquidityPool memory pool)
    {
        pool = pools[token];
    }

    function getActiveLenderCount(address token)
        external
        view
        override
        returns (uint256 count)
    {
        return activeLenderCount[token];
    }

    function hasUnpaidDebt(address user)
        public
        view
        override
        returns (bool)
    {
        if (unpaidDebtLoanCount[user] != 0) return true;

        uint256 activeId = _activeLoanByBorrower[user];
        if (activeId == 0) return false;

        Loan memory loan = loans[activeId];
        if (loan.status == LoanStatus.UnpaidDebt) return true;
        if (loan.status != LoanStatus.Active) return false;
        if (loan.startBlock == 0 || loan.loanDurationBlocks == 0) return false;

        uint256 deadline = loan.deadlineBlock != 0 ? loan.deadlineBlock : (loan.startBlock + loan.loanDurationBlocks);
        return block.number >= deadline;
    }

    function getActiveLoanByBorrower(address borrower)
        external
        view
        override
        returns (uint256 loanId)
    {
        loanId = _activeLoanByBorrower[borrower];
        if (loanId == 0) return 0;

        Loan memory loan = loans[loanId];
        if (loan.status != LoanStatus.Active) return 0;
        if (loan.startBlock == 0 || loan.loanDurationBlocks == 0) return 0;

        uint256 deadline = loan.deadlineBlock != 0 ? loan.deadlineBlock : (loan.startBlock + loan.loanDurationBlocks);
        if (block.number >= deadline) return 0;

        return loanId;
    }

    function getProtocolFees(address token)
        external
        view
        override
        returns (uint256 balance)
    {
        return protocolFees[token];
    }

    function canSubmitRequest(address user)
        external
        view
        override
        returns (bool)
    {
        if (hasUnpaidDebt(user)) return false;
        if (_activeLoanByBorrower[user] != 0) return false;
        if (openRequestCount[user] >= MAX_PENDING_LOANS_PER_USER) return false;

        uint256 lastRequest = lastRequestBlock[user];
        if (lastRequest == 0) return true;

        return block.number >= lastRequest + cooldownBlocks;
    }

    function getCooldownEndBlock(address user)
        external
        view
        override
        returns (uint256 cooldownEndBlock)
    {
        if (user == address(0)) return type(uint256).max;

        uint256 lastRequest = lastRequestBlock[user];
        if (lastRequest == 0) return 0;

        return lastRequest + cooldownBlocks;
    }

    function borrowerLoans(address borrower)
        external
        view
        override
        returns (uint256[] memory)
    {
        return _borrowerLoans[borrower];
    }

    function loansByStatus(LoanStatus status)
        external
        view
        override
        returns (uint256[] memory)
    {
        return _loansByStatus[status];
    }

    // ============ Admin Functions ============
    function pause() external override onlyOwner { _pause(); }
    function unpause() external override onlyOwner { _unpause(); }

    /**
     * @dev Safer emergency withdraw: only allows withdrawing tokens NOT configured as a pool token.
     *      For pool tokens, use withdrawProtocolFees().
     */
    function emergencyWithdraw(address token, uint256 amount)
        external
        onlyOwner
        whenPaused
        nonReentrant
    {
        _validateNonZeroAddress(token);

        // Disallow emergency withdraw for active pools to prevent accidental LP fund theft.
        if (pools[token].token != address(0)) revert InvalidPool(token);

        uint256 balance = IERC20(token).balanceOf(address(this));
        _validateNonZeroAmount(amount, balance);

        _safeTransferExact(token, owner(), amount);
        emit EmergencyWithdraw(token, amount, block.number);
    }

    function withdrawETH(uint256 amount)
        external
        override
        onlyOwner
        nonReentrant
        whenNotPaused
    {
        uint256 fees = protocolFees[address(0)];
        if (amount == 0 || amount > fees) revert InvalidAmount(amount, 1, fees);

        uint256 bal = address(this).balance;
        if (amount > bal) revert InvalidAmount(amount, 1, bal);

        protocolFees[address(0)] = fees - amount;
        address o = owner();
        (bool success, ) = payable(o).call{ value: amount }("");
        if (!success) revert();

        emit ETHWithdrawn(o, amount, block.number);
    }

    function updateMinReputation(uint16 newMinReputation)
        external
        override
        onlyOwner
    {
        if (newMinReputation > 1000) revert InvalidReputation(newMinReputation, 0);
        if (newMinReputation == minReputation) revert InvalidReputation(newMinReputation, minReputation);

        uint16 oldMinReputation = minReputation;
        minReputation = newMinReputation;

        emit MinReputationUpdated(oldMinReputation, newMinReputation, block.number);
    }

    function updateInterestRates(uint256 newBorrowerRate, uint256 newLenderRate)
        external
        override
        onlyOwner
    {
        if (newBorrowerRate < MIN_BORROWER_RATE || newBorrowerRate > MAX_BORROWER_RATE) {
            revert InvalidRate(newBorrowerRate, MIN_BORROWER_RATE, MAX_BORROWER_RATE);
        }
        if (newLenderRate < MIN_LENDER_RATE || newLenderRate > MAX_LENDER_RATE) {
            revert InvalidRate(newLenderRate, MIN_LENDER_RATE, MAX_LENDER_RATE);
        }
        if (newBorrowerRate < newLenderRate) {
            revert BorrowerRateBelowLenderRate(newBorrowerRate, newLenderRate);
        }
        if (newBorrowerRate == borrowerRateBps && newLenderRate == lenderRateBps) {
            revert InvalidRate(newBorrowerRate, borrowerRateBps, lenderRateBps);
        }

        _accrueBorrowIndex();

        borrowerRateBps = newBorrowerRate;
        lenderRateBps = newLenderRate;

        emit InterestRatesUpdated(newBorrowerRate, newLenderRate, block.number);
    }

    function updateProtocolFeePercentage(uint256 newFeePercentage)
        external
        override
        onlyOwner
    {
        if (newFeePercentage > MAX_PROTOCOL_FEE_PERCENTAGE) {
            revert InvalidRate(newFeePercentage, 0, MAX_PROTOCOL_FEE_PERCENTAGE);
        }
        if (newFeePercentage == protocolFeePercentageBps) {
            revert InvalidRate(newFeePercentage, protocolFeePercentageBps, protocolFeePercentageBps);
        }

        uint256 oldFeePercentage = protocolFeePercentageBps;
        protocolFeePercentageBps = newFeePercentage;

        emit ProtocolFeePercentageUpdated(oldFeePercentage, newFeePercentage, block.number);
    }

    function updateCooldownBlocks(uint256 newCooldownBlocks)
        external
        override
        onlyOwner
    {
        uint256 minCooldown = (24 * 60 * 60) / BLOCK_TIME_SECONDS;
        if (minCooldown == 0) revert InvalidBlockTime(BLOCK_TIME_SECONDS);

        uint256 maxCooldown = minCooldown * 30;

        if (newCooldownBlocks < minCooldown || newCooldownBlocks > maxCooldown) {
            revert InvalidDuration(newCooldownBlocks, minCooldown, maxCooldown);
        }
        if (newCooldownBlocks == cooldownBlocks) {
            revert InvalidDuration(newCooldownBlocks, cooldownBlocks, cooldownBlocks);
        }

        uint256 oldCooldownBlocks = cooldownBlocks;
        cooldownBlocks = newCooldownBlocks;

        emit CooldownBlocksUpdated(oldCooldownBlocks, newCooldownBlocks, block.number);
    }

    function updateInterestCalculator(address newInterestCalculator)
        external
        onlyOwner
    {
        if (newInterestCalculator == address(0)) revert InvalidInterestCalculator(address(0));
        if (newInterestCalculator == address(interestCalculator)) revert InvalidInterestCalculator(newInterestCalculator);

        InterestCalculator newCalculator = InterestCalculator(newInterestCalculator);
        try newCalculator.getRatePerBlock(borrowerRateBps, BLOCK_TIME_SECONDS) returns (uint256) {
            // ok
        } catch {
            revert InvalidInterestCalculator(newInterestCalculator);
        }

        interestCalculator = newCalculator;
        emit InterestCalculatorUpdated(newInterestCalculator, block.number);
    }

    function addLiquidityPool(address token, uint256 minLoanAmount, uint256 maxLoanAmount)
        external
        override
        onlyOwner
    {
        if (token == address(0)) revert InvalidPool(address(0));
        if (pools[token].token != address(0)) revert PoolExists(token);

        _validateTokenDecimals(token);

        if (minLoanAmount == 0 || maxLoanAmount == 0) revert InvalidPoolLoanLimits(minLoanAmount, maxLoanAmount);
        if (minLoanAmount >= maxLoanAmount) revert InvalidPoolLoanLimits(minLoanAmount, maxLoanAmount);

        pools[token] = LiquidityPool({ token: token, totalLiquidity: 0, borrowedAmount: 0 });
        minLoanAmountPerPool[token] = minLoanAmount;
        maxLoanAmountPerPool[token] = maxLoanAmount;

        poolSupplyIndex[token] = INDEX_SCALE;

        emit PoolAdded(token, block.number);
    }

    function removeLiquidityPool(address token)
        external
        override
        onlyOwner
    {
        LiquidityPool memory pool = pools[token];
        if (pool.token == address(0)) revert InvalidPool(token);
        if (pool.totalLiquidity > 0) revert PoolNotEmpty(token);

        if (activeLoansPerPool[token] != 0 || unpaidDebtLoansPerPool[token] != 0) {
            revert ActiveLoansUsingPool(token);
        }

        delete pools[token];
        delete minLoanAmountPerPool[token];
        delete maxLoanAmountPerPool[token];
        delete poolSupplyIndex[token];
        delete poolUndistributedInterest[token];

        emit PoolRemoved(token, block.number);
    }

    function updatePoolLoanLimits(address token, uint256 minLoanAmount, uint256 maxLoanAmount)
        external
        override
        onlyOwner
    {
        if (token == address(0) || pools[token].token == address(0)) revert InvalidPool(token);
        if (minLoanAmount == 0 || maxLoanAmount == 0) revert InvalidPoolLoanLimits(minLoanAmount, maxLoanAmount);
        if (minLoanAmount >= maxLoanAmount) revert InvalidPoolLoanLimits(minLoanAmount, maxLoanAmount);

        minLoanAmountPerPool[token] = minLoanAmount;
        maxLoanAmountPerPool[token] = maxLoanAmount;

        emit PoolLoanLimitsUpdated(token, minLoanAmount, maxLoanAmount, block.number);
    }

    function getPoolLoanLimits(address token)
        external
        view
        override
        returns (uint256 minLoanAmount, uint256 maxLoanAmount)
    {
        return (minLoanAmountPerPool[token], maxLoanAmountPerPool[token]);
    }

    function withdrawProtocolFees(address token, uint256 amount)
        external
        override
        onlyOwner
        nonReentrant
        whenNotPaused
    {
        _validateNonZeroAddress(token);
        _validateNonZeroAmount(amount, protocolFees[token]);

        protocolFees[token] -= amount;
        address o = owner();
        _safeTransferExact(token, o, amount);
        emit ProtocolFeesWithdrawn(o, token, amount, block.number);
    }

    // ============ Ownership Overrides ============
    function renounceOwnership()
        public
        view
        override(IUnlloo, OwnableUpgradeable)
        onlyOwner
    {
        revert OwnershipCannotBeRenounced();
    }

    function owner()
        public
        view
        override(IUnlloo, OwnableUpgradeable)
        returns (address)
    {
        return OwnableUpgradeable.owner();
    }

    function transferOwnership(address newOwner)
        public
        override(IUnlloo, OwnableUpgradeable)
        onlyOwner
    {
        if (newOwner == address(0)) revert InvalidOwner(address(0));
        OwnableUpgradeable.transferOwnership(newOwner);
    }

    // ============ Internal: Borrow index accrual ============
    function _accrueBorrowIndex() internal {
        (borrowIndex, lastUpdateBlock) = interestCalculator.updateBorrowIndex(
            borrowIndex,
            lastUpdateBlock,
            borrowerRateBps,
            BLOCK_TIME_SECONDS,
            MAX_BLOCKS_FOR_INTEREST,
            block.number
        );
    }

    // ============ Internal: Interest ============
    function _calculateAccruedInterest(uint256 loanId)
        internal
        view
        returns (uint256 interest)
    {
        Loan memory loan = loans[loanId];
        return UnllooInterestLib.calculateAccruedInterest(
            loan,
            loanBorrowIndexAtStart[loanId],
            borrowIndex,
            lastUpdateBlock,
            borrowerRateBps,
            BLOCK_TIME_SECONDS,
            MAX_BLOCKS_FOR_INTEREST,
            interestCalculator
        );
    }

    // ============ Internal: Lender index ============
    function _distributePendingInterest(address token) internal {
        uint256 pending = poolUndistributedInterest[token];
        if (pending == 0) return;

        uint256 tl = pools[token].totalLiquidity;
        if (tl == 0) return;

        uint256 delta = (pending * INDEX_SCALE) / tl;
        if (delta == 0) return;

        uint256 distributed = (delta * tl) / INDEX_SCALE;
        poolUndistributedInterest[token] = pending - distributed;
        poolSupplyIndex[token] += delta;
    }

    function _updateLenderAccrual(address lender, address token) internal {
        LenderPosition memory pos = lenderPositions[lender][token];
        if (pos.depositedAmount == 0) {
            lenderSupplyIndex[lender][token] = poolSupplyIndex[token];
            return;
        }

        uint256 idx = poolSupplyIndex[token];
        uint256 lenderIdx = lenderSupplyIndex[lender][token];
        if (lenderIdx == 0) lenderIdx = idx;

        if (idx > lenderIdx) {
            uint256 delta = idx - lenderIdx;
            uint256 addAccrued = (pos.depositedAmount * delta) / INDEX_SCALE;
            if (addAccrued > 0) lenderAccruedInterest[lender][token] += addAccrued;
        }

        lenderSupplyIndex[lender][token] = idx;
    }

    function _distributeInterestToLenders(address token, uint256 amount) internal {
        if (amount == 0) return;
        uint256 tl = pools[token].totalLiquidity;
        if (tl == 0) {
            poolUndistributedInterest[token] += amount;
            return;
        }

        uint256 delta = (amount * INDEX_SCALE) / tl;
        if (delta == 0) {
            poolUndistributedInterest[token] += amount;
            return;
        }

        uint256 distributed = (delta * tl) / INDEX_SCALE;
        uint256 leftover = amount - distributed;
        if (leftover > 0) poolUndistributedInterest[token] += leftover;

        poolSupplyIndex[token] += delta;
    }

    // ============ Internal: Status transitions ============
    function _transitionToUnpaidDebt(uint256 loanId, Loan storage loan, uint256 deadline) internal {
        if (loan.status != LoanStatus.Active) return;

        loan.status = LoanStatus.UnpaidDebt;
        loan.deadlineBlock = deadline;

        UnllooStatusArray.remove(_loansByStatus[LoanStatus.Active], _loanStatusIndex[LoanStatus.Active], loanId, LoanStatus.Active);
        UnllooStatusArray.add(_loansByStatus[LoanStatus.UnpaidDebt], _loanStatusIndex[LoanStatus.UnpaidDebt], loanId, LoanStatus.UnpaidDebt);

        unpaidDebtLoanCount[loan.borrower] += 1;

        if (_activeLoanByBorrower[loan.borrower] == loanId) _activeLoanByBorrower[loan.borrower] = 0;

        // per-pool counters
        address token = loan.token;
        if (activeLoansPerPool[token] > 0) activeLoansPerPool[token] -= 1;
        unpaidDebtLoansPerPool[token] += 1;

        emit LoanMovedToUnpaidDebt(loanId, loan.borrower, loan.deadlineBlock, block.number);
    }

    function _finalizeRepaid(uint256 loanId, Loan storage loan) internal {
        LoanStatus beforeStatus = loan.status;
        loan.status = LoanStatus.Repaid;

        if (beforeStatus == LoanStatus.UnpaidDebt && unpaidDebtLoanCount[loan.borrower] > 0) {
            unpaidDebtLoanCount[loan.borrower] -= 1;
        }

        if (_activeLoanByBorrower[loan.borrower] == loanId) {
            _activeLoanByBorrower[loan.borrower] = 0;
        }

        // per-pool counters
        address token = loan.token;
        if (beforeStatus == LoanStatus.Active) {
            if (activeLoansPerPool[token] > 0) activeLoansPerPool[token] -= 1;
        } else if (beforeStatus == LoanStatus.UnpaidDebt) {
            if (unpaidDebtLoansPerPool[token] > 0) unpaidDebtLoansPerPool[token] -= 1;
        }

        UnllooStatusArray.remove(_loansByStatus[beforeStatus], _loanStatusIndex[beforeStatus], loanId, beforeStatus);
        UnllooStatusArray.add(_loansByStatus[LoanStatus.Repaid], _loanStatusIndex[LoanStatus.Repaid], loanId, LoanStatus.Repaid);
    }

    // ============ Internal: Transfer helpers (strict ERC20) ============
    function _safeTransferFromExact(address token, address from, address to, uint256 amount) internal {
        uint256 beforeBal = IERC20(token).balanceOf(to);
        IERC20(token).safeTransferFrom(from, to, amount);
        uint256 afterBal = IERC20(token).balanceOf(to);
        if (afterBal - beforeBal != amount) revert UnsupportedTokenTransfer(token);
    }

    function _safeTransferExact(address token, address to, uint256 amount) internal {
        uint256 beforeFrom = IERC20(token).balanceOf(address(this));
        uint256 beforeTo = IERC20(token).balanceOf(to);
        IERC20(token).safeTransfer(to, amount);
        uint256 afterFrom = IERC20(token).balanceOf(address(this));
        uint256 afterTo = IERC20(token).balanceOf(to);
        if (beforeFrom - afterFrom != amount) revert UnsupportedTokenTransfer(token);
        if (afterTo - beforeTo != amount) revert UnsupportedTokenTransfer(token);
    }

    // ============ Internal Helper Functions ============
    function _getLoanLimits(address token)
        internal
        view
        returns (uint256 minLoanAmountToken, uint256 maxLoanAmountToken)
    {
        minLoanAmountToken = minLoanAmountPerPool[token];
        maxLoanAmountToken = maxLoanAmountPerPool[token];
        if (minLoanAmountToken == 0 || maxLoanAmountToken == 0) {
            revert InvalidPoolLoanLimits(minLoanAmountToken, maxLoanAmountToken);
        }
    }

    function _validateNonZeroAddress(address addr) internal pure {
        if (addr == address(0)) revert InvalidPool(address(0));
    }

    function _validateNonZeroAmount(uint256 amount, uint256 maxAmount) internal pure {
        if (amount == 0 || amount > maxAmount) revert InvalidAmount(amount, 1, maxAmount);
    }

    function _validateTokenDecimals(address token) internal view {
        uint8 tokenDecimals;
        try IERC20Metadata(token).decimals() returns (uint8 decimals) {
            tokenDecimals = decimals;
        } catch {
            revert InvalidPool(token);
        }
        if (tokenDecimals < 6 || tokenDecimals > 18) revert InvalidPool(token);
    }

    // ============ Receive Function ============
    receive() external payable whenNotPaused nonReentrant {
        if (msg.value == 0) revert InvalidAmount(0, 1, type(uint256).max);

        protocolFees[address(0)] += msg.value;
        emit ETHReceived(msg.sender, msg.value, block.number);
    }
}
