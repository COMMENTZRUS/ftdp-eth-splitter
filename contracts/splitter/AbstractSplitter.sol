// SPDX-License-Identifier: MIT
// Adapted & hardened from Constant-Time Splitter (Copyright 2022-2025 Dingbat Soy LLC) — see LICENSE-NOTICE.md
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
import "../interfaces/IShared.sol";
import "../interfaces/ISplitter.sol";
import "./Beneficiary.sol";
import "./Errors.sol";

// Bitmask configuration options
uint256 constant CONFIG_REQUIRE_SELF_WITHDRAW = 1;

/// @title AbstractSplitter
/// @notice Constant-Time Splitting (CTS) accounting engine for multi-token FTDP Data Unions.
/// @dev Hardened vs upstream:
///  - Fixed `saveRPS()` early-return bug (`continue` instead of `return`) so all supported tokens account properly.
///  - Upgraded RPS fixed-point scale to `1e27` with `Math.mulDiv` & ceiling-accounted receipts (FTDP-H3).
///  - Parks receipts arriving when `totalShares == 0` into `unallocated[token]` until released (FTDP-M1).
///  - Uses `SafeERC20`, low-level ETH `.call`, and `ReentrancyGuard`.
abstract contract AbstractSplitter is IShared, Beneficiary, ISplitter, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant RPS_SCALE = 1e27;

    event NewAmountAccounted(address indexed token, uint256 amount);
    event FundsParkedUnallocated(address indexed token, uint256 amount);
    event UnallocatedReleased(address indexed token, uint256 amount);
    event Withdrawal(
        address indexed shareholder,
        address indexed token,
        address indexed to,
        uint256 amount
    );
    event AddSupportedToken(address indexed token);

    // All quantities in BalanceInfo increase monotonically
    struct BalanceInfo {
        uint256 accrual;
        uint256 withdrawn;
        uint256 RPS_atLastShareChange;
    }

    function totalShares() public view virtual override returns (uint256);

    function shares(address shareholder) public view virtual override returns (uint256);

    // Fixed-point Receipts Per Share (scaled by RPS_SCALE = 1e27)
    mapping(address => uint256) internal lastRecordedRPS;

    // Total lifetime token receipts already folded into lastRecordedRPS (or parked in unallocated)
    mapping(address => uint256) internal lastRecordedTotalReceipts;

    // Receipts parked while totalShares() == 0 so the first added member cannot capture 100%
    mapping(address => uint256) public unallocated;

    mapping(address => uint256) public override totalWithdrawn;
    // (shareholder => (token => BalanceInfo))
    mapping(address => mapping(address => BalanceInfo)) public balanceInfo;

    address[] public supportedTokens;
    mapping(address => bool) private supportedTokensMap;
    uint256 public configOptions;

    function supportedTokensLength() public view returns (uint256) {
        return supportedTokens.length;
    }

    function supportedTokensAll() public view override returns (address[] memory) {
        return supportedTokens;
    }

    receive() external payable virtual {
        if (!tokenSupported(address(0))) revert TokenNotSupportedBySplitter(address(0));
    }

    fallback() external payable virtual {
        revert("noFallback");
    }

    /// @notice Lifetime tokens received by this splitter = current balance + total withdrawn.
    function totalReceived(address tokenAddress) public view virtual override returns (uint256) {
        uint256 bal = tokenAddress == address(0)
            ? address(this).balance
            : IERC20(tokenAddress).balanceOf(address(this));
        return bal + totalWithdrawn[tokenAddress];
    }

    function _unaccountedTokens(address tokenAddress) internal view returns (uint256) {
        uint256 received = totalReceived(tokenAddress);
        uint256 recorded = lastRecordedTotalReceipts[tokenAddress];
        return received > recorded ? received - recorded : 0;
    }

    /// @notice Current global Receipts Per Share (1e27 fixed point).
    function receiptsPerShare(address tokenAddress) public view virtual returns (uint256) {
        uint256 ts = totalShares();
        if (ts == 0) return lastRecordedRPS[tokenAddress];
        uint256 unaccountedRPS = Math.mulDiv(_unaccountedTokens(tokenAddress), RPS_SCALE, ts);
        return lastRecordedRPS[tokenAddress] + unaccountedRPS;
    }

    function _unrecordedAllotment(
        address shareholder,
        address tokenAddress
    ) internal view returns (uint256) {
        if (totalShares() == 0) return 0;
        BalanceInfo storage bal = balanceInfo[shareholder][tokenAddress];
        return Math.mulDiv(shares(shareholder), receiptsPerShare(tokenAddress) - bal.RPS_atLastShareChange, RPS_SCALE);
    }

    function totalAllotment(
        address shareholder,
        address tokenAddress
    ) public view override returns (uint256) {
        if (!tokenSupported(tokenAddress)) return 0;
        BalanceInfo storage bal = balanceInfo[shareholder][tokenAddress];
        return bal.accrual + _unrecordedAllotment(shareholder, tokenAddress);
    }

    function withdrawn(
        address shareholder,
        address tokenAddress
    ) public view virtual override returns (uint256) {
        if (!tokenSupported(tokenAddress)) return 0;
        return balanceInfo[shareholder][tokenAddress].withdrawn;
    }

    function availableAllotment(
        address shareholder,
        address tokenAddress
    ) public view override returns (uint256) {
        return totalAllotment(shareholder, tokenAddress) - withdrawn(shareholder, tokenAddress);
    }

    function tokenSupported(address token) public view virtual override returns (bool) {
        return supportedTokensMap[token];
    }

    /// @dev Supported tokens must be registered before any shares exist.
    function _addSupportedToken(address token) internal {
        if (totalShares() != 0) revert AlreadyInitialized();
        if (tokenSupported(token)) revert TokenAlreadySupported(token);
        supportedTokens.push(token);
        supportedTokensMap[token] = true;
        emit AddSupportedToken(token);
    }

    function _withdraw(
        address shareholder,
        address tokenAddress,
        address to,
        uint256 amount
    ) internal virtual {
        if (amount == 0) return;
        uint256 availableForWithdraw = availableAllotment(shareholder, tokenAddress);
        if (availableForWithdraw < amount) {
            revert InsufficientFunds(amount, availableForWithdraw);
        }
        BalanceInfo storage bal = balanceInfo[shareholder][tokenAddress];
        bal.withdrawn += amount;
        totalWithdrawn[tokenAddress] += amount;
        emit Withdrawal(shareholder, tokenAddress, to, amount);

        if (tokenAddress == address(0)) {
            (bool ok, ) = payable(to).call{value: amount}("");
            if (!ok) revert TransferFailed(address(0), to, amount);
        } else {
            IERC20(tokenAddress).safeTransfer(to, amount);
        }
    }

    function _executeWithdraw(address shareholder, address tokenAddress, uint256 amount) internal {
        if ((configOptions & CONFIG_REQUIRE_SELF_WITHDRAW) != 0 && msg.sender != shareholder) {
            revert WithdrawProhibited();
        }
        address to = beneficiary(shareholder);
        _withdraw(shareholder, tokenAddress, to, amount);
    }

    /// @notice Anyone can pull accrued tokens from an upstream splitter into this splitter.
    function pullAllFromUpstream(ISplitter upstreamSplitter, address tokenAddress) public {
        upstreamSplitter.withdrawAll(address(this), tokenAddress);
    }

    /// @notice Fold unaccounted token receipts into `lastRecordedRPS`. MUST be called before `totalShares()` changes.
    /// @dev When `totalShares() == 0`, receipts are parked in `unallocated[token]` until released by `releaseUnallocated()`.
    ///      When `totalShares() > 0`, ceiling-accounted receipts ensure sub-unit remainders carry forward without trapping funds.
    function saveRPS() public virtual override {
        uint256 ts = totalShares();
        uint256 len = supportedTokens.length;
        if (ts == 0) {
            for (uint256 i = 0; i < len; i++) {
                address token = supportedTokens[i];
                uint256 unaccountedTokens = _unaccountedTokens(token);
                if (unaccountedTokens == 0) continue;
                unallocated[token] += unaccountedTokens;
                lastRecordedTotalReceipts[token] += unaccountedTokens;
                emit FundsParkedUnallocated(token, unaccountedTokens);
            }
            return;
        }
        for (uint256 i = 0; i < len; i++) {
            address token = supportedTokens[i];
            uint256 unaccountedTokens = _unaccountedTokens(token);
            if (unaccountedTokens == 0) continue;
            uint256 deltaRPS = Math.mulDiv(unaccountedTokens, RPS_SCALE, ts);
            if (deltaRPS == 0) continue;
            uint256 accountedTokens = Math.mulDiv(deltaRPS, ts, RPS_SCALE, Math.Rounding.Ceil);
            lastRecordedTotalReceipts[token] += accountedTokens;
            emit NewAmountAccounted(token, accountedTokens);
            lastRecordedRPS[token] += deltaRPS;
        }
    }

    /// @dev Moves all parked `unallocated[token]` balances back into distributable RPS across current shareholders.
    function _releaseUnallocated() internal {
        if (totalShares() == 0) revert NoSharesToDistribute();
        saveRPS();
        uint256 len = supportedTokens.length;
        for (uint256 i = 0; i < len; i++) {
            address token = supportedTokens[i];
            uint256 parked = unallocated[token];
            if (parked == 0) continue;
            unallocated[token] = 0;
            lastRecordedTotalReceipts[token] -= parked;
            emit UnallocatedReleased(token, parked);
        }
        saveRPS();
    }

    /// @notice Checkpoint `shareholder`'s unrecorded allotment into `accrual`. MUST be called before shares change.
    function saveAccrual(address shareholder) public virtual override {
        uint256 len = supportedTokens.length;
        for (uint256 i = 0; i < len; i++) {
            address token = supportedTokens[i];
            BalanceInfo storage bal = balanceInfo[shareholder][token];
            bal.accrual += _unrecordedAllotment(shareholder, token);
            bal.RPS_atLastShareChange = receiptsPerShare(token);
        }
    }

    function withdraw(
        address shareholder,
        address tokenAddress,
        uint256 amount
    ) public virtual override nonReentrant {
        _executeWithdraw(shareholder, tokenAddress, amount);
    }

    function withdrawAll(
        address shareholder,
        address tokenAddress
    ) public virtual override nonReentrant returns (uint256) {
        uint256 amount = availableAllotment(shareholder, tokenAddress);
        _executeWithdraw(shareholder, tokenAddress, amount);
        return amount;
    }

    function _recoverFrozenTokens(
        address token,
        address recipient,
        uint256 amount
    ) internal {
        if (recipient == address(0)) revert InvalidAddress();
        if (tokenSupported(token)) revert SupportedTokenNotAvailableForRecover(token);
        if (token == address(0)) {
            (bool ok, ) = payable(recipient).call{value: amount}("");
            if (!ok) revert TransferFailed(address(0), recipient, amount);
        } else {
            IERC20(token).safeTransfer(recipient, amount);
        }
    }
}
