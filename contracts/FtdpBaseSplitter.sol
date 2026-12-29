// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {Nonces} from "@openzeppelin/contracts/utils/Nonces.sol";
import {IFtdpSplitter} from "./IFtdpSplitter.sol";

/**
 * @title FtdpBaseSplitter
 * @notice Clean-room MIT Constant-Time Splitting (CTS) accounting engine for FTDP Data Unions
 *         and downstream ecosystem contracts.
 *
 * Security invariants enforced:
 *  1. Multi-token saveRPS() never exits early on a token with zero new receipts (`continue`, never `return`).
 *  2. 1e30 fixed-point RPS scaling via OpenZeppelin Math.mulDiv prevents overflow and dust griefing
 *     across 6-decimal USDC and 18-decimal ERC20 shares.
 *  3. `received > recorded` guards protect against fee-on-transfer / rebasing underflows.
 *  4. Funds arriving when `totalShares() == 0` are parked in `unallocatedBalance[token]` until released
 *     or swept, preventing the first shareholder added from capturing 100% of prior balances.
 *  5. Withdrawals use SafeERC20 and low-level `.call{value: amount}("")` under ReentrancyGuard.
 *  6. Configurable EIP-712 domain supports gasless `setBeneficiaryMeta` and subclass meta-transactions.
 */
abstract contract FtdpBaseSplitter is IFtdpSplitter, EIP712, Nonces, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @notice Bitmask flag: require `msg.sender == shareholder` to trigger withdrawals.
    uint256 public constant CONFIG_REQUIRE_SELF_WITHDRAW = 1;

    /// @notice High-precision fixed-point scale (1e30) to prevent truncation on 6-decimal tokens like USDC.
    uint256 public constant RPS_SCALE = 1e30;

    /// @notice Maximum number of supported tokens per splitter to bound saveRPS() gas.
    uint256 public constant MAX_SUPPORTED_TOKENS = 32;

    /// @notice Maximum upstream traversal depth checked for cycles when configuring upstreamSplitter.
    uint256 public constant MAX_UPSTREAM_DEPTH = 16;

    /// @notice Gas stipend cap for cycle-check staticcalls against candidate upstream splitters.
    uint256 public constant UPSTREAM_STATICCALL_GAS = 50_000;

    /// @notice Per-token gas cap for upstream allotment queries to prevent exponential gas decay.
    uint256 public constant UPSTREAM_QUERY_GAS = 150_000;

    /// @notice Per-token gas cap for upstream withdrawAll pulls to prevent OOG griefing across tokens.
    uint256 public constant UPSTREAM_PULL_GAS = 500_000;

    /// @notice EIP-712 typehash for gasless beneficiary redirection.
    /// @dev Field order is `(user, beneficiary, deadline, nonce)`. Note that
    ///      `FtdpAdminSplitter.SET_SHARES_MULTI_TYPEHASH` uses `(updates, nonce, deadline)`.
    bytes32 public constant SET_BENEFICIARY_TYPEHASH =
        keccak256("SetBeneficiary(address user,address beneficiary,uint256 deadline,uint256 nonce)");

    error AlreadyInitialized();
    error NotInitialized();
    error ZeroAddress();
    error ShortStringTooLong();
    error TooManyTokens();
    error InvalidUpstream(address upstream);
    error InvalidBeneficiary();
    error InvalidShareholder();
    error TokenNotSupported(address token);
    error TokenAlreadySupported(address token);
    error SharesAlreadyIssued();
    error NoTokensSpecified();
    error WithdrawProhibited();
    error InsufficientAllotment(uint256 requested, uint256 available);
    error InsufficientUnallocated(uint256 requested, uint256 available);
    error NoActiveShares();
    error EthTransferFailed(address to, uint256 amount);
    error TokenIsSupported(address token);
    error SignatureExpired(uint256 deadline, uint256 currentTime);
    error InvalidSignature();

    event TokenAdded(address indexed token);
    event RevenueAccounted(address indexed token, uint256 accountedAmount, uint256 newRPS);
    event UnallocatedParked(address indexed token, uint256 amount);
    event UnallocatedReleasedToPool(address indexed token, uint256 amount);
    event UnallocatedSwept(address indexed token, address indexed recipient, uint256 amount);
    event Withdrawal(address indexed shareholder, address indexed token, address indexed to, uint256 amount);
    event BeneficiaryUpdated(address indexed shareholder, address indexed beneficiary);
    event UpstreamSplitterUpdated(address indexed upstreamSplitter);
    event UpstreamPullFailed(address indexed upstream, address indexed token);

    struct BalanceInfo {
        uint256 accrual;
        uint256 withdrawn;
        uint256 rpsAtLastShareChange;
    }

    // Per-token global accounting state
    mapping(address => uint256) internal _lastRecordedRPS;
    mapping(address => uint256) internal _lastRecordedTotalReceipts;
    mapping(address => uint256) public override totalWithdrawn;
    /// @notice Funds that arrived while totalShares() == 0.
    mapping(address => uint256) public override unallocatedBalance;

    // (shareholder => token => BalanceInfo)
    mapping(address => mapping(address => BalanceInfo)) public balanceInfo;

    // Supported tokens list (address(0) represents native ETH)
    address[] public supportedTokens;
    mapping(address => bool) private _supportedTokensMap;

    // Optional per-shareholder beneficiary redirect (defaults to shareholder if unset)
    mapping(address => address) private _beneficiaries;

    // Optional upstream splitter for chained auto-pull budgets
    IFtdpSplitter public upstreamSplitter;

    // Bitmask configuration options
    uint256 public configOptions;

    // Explicit initialization flag (prevents uninitialized clone misuse)
    bool public initialized;

    constructor(string memory eip712Name_, string memory eip712Version_)
        EIP712(
            bytes(eip712Name_).length > 0 ? eip712Name_ : "FTDPDataUnion",
            bytes(eip712Version_).length > 0 ? eip712Version_ : "1"
        )
    {
        if (bytes(eip712Name_).length >= 32 || bytes(eip712Version_).length >= 32) {
            revert ShortStringTooLong();
        }
    }

    function totalShares() public view virtual override returns (uint256);
    function shares(address shareholder) public view virtual override returns (uint256);

    receive() external payable virtual {
        if (!tokenSupported(address(0))) revert TokenNotSupported(address(0));
    }

    function domainSeparatorV4() external view returns (bytes32) {
        return _domainSeparatorV4();
    }

    // solhint-disable-next-line func-name-mixedcase
    function DOMAIN_SEPARATOR() external view returns (bytes32) {
        return _domainSeparatorV4();
    }

    function supportedTokensLength() external view returns (uint256) {
        return supportedTokens.length;
    }

    function supportedTokensAll() external view override returns (address[] memory) {
        return supportedTokens;
    }

    function tokenSupported(address token) public view override returns (bool) {
        return _supportedTokensMap[token];
    }

    function unallocated(address token) external view returns (uint256) {
        return unallocatedBalance[token];
    }

    function beneficiaryOf(address shareholder) public view override returns (address) {
        address b = _beneficiaries[shareholder];
        return b == address(0) ? shareholder : b;
    }

    function beneficiary(address user) public view returns (address) {
        return beneficiaryOf(user);
    }

    function setBeneficiary(address newBeneficiary) external {
        if (!initialized) revert NotInitialized();
        _setBeneficiary(msg.sender, newBeneficiary);
    }

    /**
     * @notice Gasless EIP-712 meta-transaction allowing an EOA or ERC-1271 wallet (e.g. Safe)
     *         to redirect withdrawals.
     */
    function setBeneficiaryMeta(
        address user,
        address beneficiary_,
        uint256 deadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external {
        _setBeneficiaryMeta(user, beneficiary_, deadline, abi.encodePacked(r, s, v));
    }

    /**
     * @notice Bytes-signature overload supporting arbitrary-length ERC-1271 smart-wallet signatures.
     */
    function setBeneficiaryMetaBytes(
        address user,
        address beneficiary_,
        uint256 deadline,
        bytes calldata signature
    ) external {
        _setBeneficiaryMeta(user, beneficiary_, deadline, signature);
    }

    function _setBeneficiaryMeta(
        address user,
        address beneficiary_,
        uint256 deadline,
        bytes memory signature
    ) internal {
        if (!initialized) revert NotInitialized();
        if (user == address(0)) revert ZeroAddress();
        if (block.timestamp >= deadline) revert SignatureExpired(deadline, block.timestamp);
        uint256 currentNonce = _useNonce(user);
        bytes32 structHash = keccak256(
            abi.encode(SET_BENEFICIARY_TYPEHASH, user, beneficiary_, deadline, currentNonce)
        );
        if (!SignatureChecker.isValidSignatureNow(user, _hashTypedDataV4(structHash), signature)) {
            revert InvalidSignature();
        }
        _setBeneficiary(user, beneficiary_);
    }

    function _setBeneficiary(address user, address newBeneficiary) internal {
        if (newBeneficiary == address(this)) revert InvalidBeneficiary();
        _beneficiaries[user] = newBeneficiary;
        emit BeneficiaryUpdated(user, newBeneficiary == address(0) ? user : newBeneficiary);
    }

    function _directTotalReceived(address token) internal view returns (uint256) {
        uint256 bal = token == address(0) ? address(this).balance : IERC20(token).balanceOf(address(this));
        return bal + totalWithdrawn[token];
    }

    function _totalReceived(address token, bool ignoreUpstream) internal view returns (uint256) {
        uint256 direct = _directTotalReceived(token);
        if (ignoreUpstream) return direct;
        IFtdpSplitter upstream = upstreamSplitter;
        if (address(upstream) == address(0)) return direct;
        try upstream.availableAllotment(address(this), token) returns (uint256 pending) {
            return direct + pending;
        } catch {
            return direct;
        }
    }

    function totalReceived(address token) public view virtual override returns (uint256) {
        return _totalReceived(token, false);
    }

    function _unaccountedTokens(address token, bool ignoreUpstream) internal view returns (uint256) {
        uint256 received = _totalReceived(token, ignoreUpstream);
        uint256 recorded = _lastRecordedTotalReceipts[token];
        return received > recorded ? received - recorded : 0;
    }

    function _unaccountedTokens(address token) internal view returns (uint256) {
        return _unaccountedTokens(token, false);
    }

    function _receiptsPerShare(address token, bool ignoreUpstream) internal view returns (uint256) {
        uint256 ts = totalShares();
        if (ts == 0) return _lastRecordedRPS[token];
        uint256 unaccounted = _unaccountedTokens(token, ignoreUpstream);
        if (unaccounted == 0) return _lastRecordedRPS[token];
        return _lastRecordedRPS[token] + Math.mulDiv(unaccounted, RPS_SCALE, ts);
    }

    function receiptsPerShare(address token) public view virtual override returns (uint256) {
        return _receiptsPerShare(token, false);
    }

    function _unrecordedAllotment(address shareholder, address token, bool ignoreUpstream) internal view returns (uint256) {
        uint256 holderShares = shares(shareholder);
        if (holderShares == 0 || totalShares() == 0) return 0;
        BalanceInfo storage bal = balanceInfo[shareholder][token];
        uint256 currentRPS = _receiptsPerShare(token, ignoreUpstream);
        if (currentRPS <= bal.rpsAtLastShareChange) return 0;
        return Math.mulDiv(holderShares, currentRPS - bal.rpsAtLastShareChange, RPS_SCALE);
    }

    function _unrecordedAllotment(address shareholder, address token) internal view returns (uint256) {
        return _unrecordedAllotment(shareholder, token, false);
    }

    function _totalAllotment(address shareholder, address token, bool ignoreUpstream) internal view returns (uint256) {
        if (!tokenSupported(token)) return 0;
        BalanceInfo storage bal = balanceInfo[shareholder][token];
        return bal.accrual + _unrecordedAllotment(shareholder, token, ignoreUpstream);
    }

    function totalAllotment(address shareholder, address token) public view override returns (uint256) {
        return _totalAllotment(shareholder, token, false);
    }

    function withdrawn(address shareholder, address token) public view override returns (uint256) {
        if (!tokenSupported(token)) return 0;
        return balanceInfo[shareholder][token].withdrawn;
    }

    function _availableAllotment(address shareholder, address token, bool ignoreUpstream) internal view returns (uint256) {
        uint256 tot = _totalAllotment(shareholder, token, ignoreUpstream);
        uint256 w = withdrawn(shareholder, token);
        return tot > w ? tot - w : 0;
    }

    function availableAllotment(address shareholder, address token) public view override returns (uint256) {
        return _availableAllotment(shareholder, token, false);
    }

    /// @dev Only non-reverting ERC-20 tokens without pre-debit transfer hooks should be added;
    ///      there is no token-removal path and a reverting `balanceOf` permanently halts accounting.
    function _addSupportedToken(address token) internal {
        if (totalShares() != 0) revert SharesAlreadyIssued();
        if (_supportedTokensMap[token]) revert TokenAlreadySupported(token);
        if (supportedTokens.length >= MAX_SUPPORTED_TOKENS) revert TooManyTokens();
        supportedTokens.push(token);
        _supportedTokensMap[token] = true;
        emit TokenAdded(token);
    }

    function _setUpstreamSplitter(address newUpstream) internal {
        if (newUpstream == address(0)) {
            if (address(upstreamSplitter) != address(0)) {
                try this.saveRPS{gas: gasleft() / 2}() {} catch {}
            }
            upstreamSplitter = IFtdpSplitter(address(0));
            emit UpstreamSplitterUpdated(address(0));
            return;
        }
        if (newUpstream == address(this) || newUpstream.code.length == 0) {
            revert InvalidUpstream(newUpstream);
        }

        // Prevent cycles and unbounded upstream chains.
        address cursor = newUpstream;
        for (uint256 hops = 0; hops < MAX_UPSTREAM_DEPTH; hops++) {
            if (cursor == address(this)) revert InvalidUpstream(newUpstream);
            if (cursor == address(0)) break;
            if (hops == MAX_UPSTREAM_DEPTH - 1) revert InvalidUpstream(newUpstream);
            // Require gas headroom so EIP-150 (63/64) cannot silently starve the cycle check.
            if (gasleft() < UPSTREAM_STATICCALL_GAS + 10_000) revert InvalidUpstream(newUpstream);
            uint256 gasBefore = gasleft();
            (bool ok, bytes memory ret) =
                cursor.staticcall{gas: UPSTREAM_STATICCALL_GAS}(abi.encodeWithSignature("upstreamSplitter()"));
            uint256 gasUsed = gasBefore - gasleft();
            if (!ok) {
                // Allow minimal non-IFtdpSplitter upstreams that do not implement upstreamSplitter()
                // (empty revert data, low gas), while rejecting reverting/OOG upstreamSplitter() calls.
                if (ret.length > 0 || gasUsed >= UPSTREAM_STATICCALL_GAS - 2_000) {
                    revert InvalidUpstream(newUpstream);
                }
                break;
            }
            if (ret.length != 32) revert InvalidUpstream(newUpstream);
            bytes32 raw = abi.decode(ret, (bytes32));
            if ((uint256(raw) >> 160) != 0) revert InvalidUpstream(newUpstream);
            cursor = address(uint160(uint256(raw)));
        }

        this.saveRPS();
        upstreamSplitter = IFtdpSplitter(newUpstream);
        emit UpstreamSplitterUpdated(newUpstream);
    }

    function _pullUpstreamToken(IFtdpSplitter upstream, address token) internal {
        uint256 queryGas = gasleft() / 2;
        if (queryGas > UPSTREAM_QUERY_GAS) queryGas = UPSTREAM_QUERY_GAS;
        try upstream.availableAllotment{gas: queryGas}(address(this), token) returns (uint256 pending) {
            if (pending > 0) {
                uint256 pullGas = gasleft() / 2;
                if (pullGas > UPSTREAM_PULL_GAS) pullGas = UPSTREAM_PULL_GAS;
                try upstream.withdrawAll{gas: pullGas}(address(this), token) {} catch {
                    emit UpstreamPullFailed(address(upstream), token);
                }
            }
        } catch {
            emit UpstreamPullFailed(address(upstream), token);
        }
    }

    function _checkpointToken(address token, uint256 ts) internal {
        uint256 direct = _directTotalReceived(token);
        uint256 recorded = _lastRecordedTotalReceipts[token];
        uint256 unaccounted = direct > recorded ? direct - recorded : 0;
        if (unaccounted == 0) return;

        if (ts == 0) {
            unallocatedBalance[token] += unaccounted;
            _lastRecordedTotalReceipts[token] += unaccounted;
            emit UnallocatedParked(token, unaccounted);
            return;
        }

        uint256 deltaRPS = Math.mulDiv(unaccounted, RPS_SCALE, ts);
        if (deltaRPS == 0) return;

        uint256 accounted = Math.mulDiv(deltaRPS, ts, RPS_SCALE, Math.Rounding.Ceil);
        if (accounted > unaccounted) accounted = unaccounted;
        _lastRecordedTotalReceipts[token] += accounted;
        _lastRecordedRPS[token] += deltaRPS;

        emit RevenueAccounted(token, accounted, _lastRecordedRPS[token]);
    }

    /**
     * @notice Pulls any pending upstream allotment and checkpoints RPS across ALL supported tokens.
     * @dev Uses `continue` on zero unaccounted tokens, isolates per-token upstream pull failures via
     *      try/catch, and guards against `received <= recorded`. Uses `Math.Rounding.Ceil` on
     *      `accounted` to prevent phantom RPS double-accounting and preserve solvency: sub-unit
     *      remainders carry forward only when `deltaRPS == 0`, while `< 1` wei per checkpoint with
     *      `deltaRPS > 0` (and `< 1` wei per shareholder upon flooring) remains locked as solvency
     *      dust because `unallocatedBalance` tracks only `totalShares() == 0` funds.
     */
    function saveRPS() public virtual override nonReentrant {
        _saveRPS();
    }

    function _saveRPS() internal {
        uint256 len = supportedTokens.length;

        IFtdpSplitter upstream = upstreamSplitter;
        if (address(upstream) != address(0)) {
            for (uint256 i = 0; i < len; i++) {
                _pullUpstreamToken(upstream, supportedTokens[i]);
            }
        }

        // Read totalShares() after upstream pulls in case a hook/callback altered share supply.
        uint256 ts = totalShares();
        for (uint256 i = 0; i < len; i++) {
            _checkpointToken(supportedTokens[i], ts);
        }
    }

    /**
     * @notice Pulls pending upstream allotment and checkpoints RPS for a single supported token.
     */
    function saveRPSForToken(address token) public virtual nonReentrant {
        if (!tokenSupported(token)) revert TokenNotSupported(token);
        IFtdpSplitter upstream = upstreamSplitter;
        if (address(upstream) != address(0)) {
            _pullUpstreamToken(upstream, token);
        }
        _checkpointToken(token, totalShares());
    }

    function _releaseUnallocatedToPool(address token, uint256 amount) internal {
        if (!tokenSupported(token)) revert TokenNotSupported(token);
        if (totalShares() == 0) revert NoActiveShares();
        uint256 available = unallocatedBalance[token];
        if (amount == 0 || amount > available) revert InsufficientUnallocated(amount, available);

        unallocatedBalance[token] = available - amount;
        _lastRecordedTotalReceipts[token] -= amount;
        emit UnallocatedReleasedToPool(token, amount);
        _saveRPS();
    }

    function _releaseUnallocatedToken(address token) internal {
        if (!tokenSupported(token)) revert TokenNotSupported(token);
        if (totalShares() == 0) revert NoActiveShares();
        _saveRPS();
        uint256 parked = unallocatedBalance[token];
        if (parked == 0) return;
        unallocatedBalance[token] = 0;
        _lastRecordedTotalReceipts[token] -= parked;
        emit UnallocatedReleasedToPool(token, parked);
        _saveRPS();
    }

    function _releaseAllUnallocated() internal {
        if (totalShares() == 0) revert NoActiveShares();
        _saveRPS();
        uint256 len = supportedTokens.length;
        for (uint256 i = 0; i < len; i++) {
            address token = supportedTokens[i];
            uint256 parked = unallocatedBalance[token];
            if (parked == 0) continue;
            unallocatedBalance[token] = 0;
            _lastRecordedTotalReceipts[token] -= parked;
            emit UnallocatedReleasedToPool(token, parked);
        }
        _saveRPS();
    }

    function _sweepUnallocated(address token, address recipient, uint256 amount) internal {
        if (!tokenSupported(token)) revert TokenNotSupported(token);
        if (recipient == address(0)) revert ZeroAddress();
        if (recipient == address(this)) revert InvalidBeneficiary();
        uint256 available = unallocatedBalance[token];
        if (amount == 0 || amount > available) revert InsufficientUnallocated(amount, available);

        unallocatedBalance[token] = available - amount;
        // Preserve _directTotalReceived = bal + totalWithdrawn invariant when sweeping parked funds out.
        totalWithdrawn[token] += amount;
        emit UnallocatedSwept(token, recipient, amount);

        if (token == address(0)) {
            (bool ok, ) = payable(recipient).call{value: amount}("");
            if (!ok) revert EthTransferFailed(recipient, amount);
        } else {
            IERC20(token).safeTransfer(recipient, amount);
        }
    }

    function _saveAccrual(address shareholder) internal {
        uint256 len = supportedTokens.length;
        for (uint256 i = 0; i < len; i++) {
            address token = supportedTokens[i];
            BalanceInfo storage bal = balanceInfo[shareholder][token];
            // Strictly checkpoint realized direct receipts already pulled by saveRPS()
            // so a reverting or under-transferring upstream can never crystallize phantom accruals.
            bal.accrual += _unrecordedAllotment(shareholder, token, true);
            bal.rpsAtLastShareChange = _receiptsPerShare(token, true);
        }
    }

    /**
     * @notice Pulls upstream revenue via `_saveRPS()` and checkpoints a shareholder's unrecorded
     *         accrual across ALL supported tokens so `rpsAtLastShareChange` is always backed by
     *         realized receipts.
     * @dev Must be called before modifying a shareholder's share count.
     */
    function saveAccrual(address shareholder) public virtual override nonReentrant {
        _saveRPS();
        _saveAccrual(shareholder);
    }

    /**
     * @notice Single-pass accrual checkpoint without pulling upstream splitters.
     * @dev Checkpoints already-realized direct token balances and updates the shareholder's
     *      `BalanceInfo`, avoiding duplicate upstream pull loops when invoked after `saveRPS()`
     *      inside share-token `_update` hooks.
     */
    function saveAccrualOnly(address shareholder) public virtual override nonReentrant {
        uint256 ts = totalShares();
        uint256 len = supportedTokens.length;
        for (uint256 i = 0; i < len; i++) {
            _checkpointToken(supportedTokens[i], ts);
        }
        _saveAccrual(shareholder);
    }

    function pullFromUpstream(address token) public nonReentrant {
        IFtdpSplitter upstream = upstreamSplitter;
        if (address(upstream) == address(0)) return;
        upstream.withdrawAll(address(this), token);
    }

    function _withdrawInternal(
        address shareholder,
        address token,
        address to,
        uint256 amount,
        bool ignoreUpstream
    ) internal {
        if (!tokenSupported(token)) revert TokenNotSupported(token);
        if (to == address(this)) revert InvalidBeneficiary();
        if (amount == 0) return;

        if (!ignoreUpstream) {
            IFtdpSplitter upstream = upstreamSplitter;
            if (address(upstream) != address(0)) {
                uint256 directBal = token == address(0)
                    ? address(this).balance
                    : IERC20(token).balanceOf(address(this));
                uint256 directAvail = _availableAllotment(shareholder, token, true);
                uint256 parkedBefore = unallocatedBalance[token];
                if (directBal < parkedBefore || directBal - parkedBefore < amount || amount > directAvail) {
                    upstream.withdrawAll(address(this), token);
                }
            }
        }

        uint256 available = _availableAllotment(shareholder, token, true);
        uint256 directBalAfter = token == address(0)
            ? address(this).balance
            : IERC20(token).balanceOf(address(this));
        uint256 parked = unallocatedBalance[token];
        uint256 spendable = directBalAfter > parked ? directBalAfter - parked : 0;
        uint256 effectiveAvail = available < spendable ? available : spendable;
        if (amount > effectiveAvail) revert InsufficientAllotment(amount, effectiveAvail);

        BalanceInfo storage bal = balanceInfo[shareholder][token];
        bal.withdrawn += amount;
        totalWithdrawn[token] += amount;

        emit Withdrawal(shareholder, token, to, amount);

        if (token == address(0)) {
            (bool ok, ) = payable(to).call{value: amount}("");
            if (!ok) revert EthTransferFailed(to, amount);
        } else {
            IERC20(token).safeTransfer(to, amount);
        }
    }

    function _withdrawInternal(address shareholder, address token, address to, uint256 amount) internal {
        _withdrawInternal(shareholder, token, to, amount, false);
    }

    function withdraw(address shareholder, address token, uint256 amount) public virtual override nonReentrant {
        if ((configOptions & CONFIG_REQUIRE_SELF_WITHDRAW) != 0 && msg.sender != shareholder) {
            revert WithdrawProhibited();
        }
        _withdrawInternal(shareholder, token, beneficiaryOf(shareholder), amount, false);
    }

    function withdrawAll(address shareholder, address token) public virtual override nonReentrant returns (uint256) {
        if ((configOptions & CONFIG_REQUIRE_SELF_WITHDRAW) != 0 && msg.sender != shareholder) {
            revert WithdrawProhibited();
        }
        IFtdpSplitter upstream = upstreamSplitter;
        if (address(upstream) != address(0)) {
            if (upstream.availableAllotment(address(this), token) > 0) {
                upstream.withdrawAll(address(this), token);
            }
        }
        uint256 amount = _availableAllotment(shareholder, token, true);
        uint256 directBal = token == address(0)
            ? address(this).balance
            : IERC20(token).balanceOf(address(this));
        uint256 parked = unallocatedBalance[token];
        uint256 spendable = directBal > parked ? directBal - parked : 0;
        if (amount > spendable) {
            amount = spendable;
        }
        _withdrawInternal(shareholder, token, beneficiaryOf(shareholder), amount, true);
        return amount;
    }

    /**
     * @notice Emergency escape hatch allowing withdrawal of direct balances if an upstream splitter malfunctions.
     * @dev Computes direct-only allotment via `ignoreUpstream = true` without mutating `upstreamSplitter` storage.
     */
    function withdrawAllIgnoreUpstream(address shareholder, address token) external nonReentrant returns (uint256) {
        if ((configOptions & CONFIG_REQUIRE_SELF_WITHDRAW) != 0 && msg.sender != shareholder) {
            revert WithdrawProhibited();
        }
        uint256 amount = _availableAllotment(shareholder, token, true);
        uint256 directBal = token == address(0)
            ? address(this).balance
            : IERC20(token).balanceOf(address(this));
        uint256 parked = unallocatedBalance[token];
        uint256 spendable = directBal > parked ? directBal - parked : 0;
        if (amount > spendable) {
            amount = spendable;
        }
        _withdrawInternal(shareholder, token, beneficiaryOf(shareholder), amount, true);
        return amount;
    }

    function _recoverNonSplitToken(address token, address recipient, uint256 amount) internal {
        if (recipient == address(0)) revert ZeroAddress();
        if (recipient == address(this)) revert InvalidBeneficiary();
        if (tokenSupported(token)) revert TokenIsSupported(token);
        if (token == address(0)) {
            (bool ok, ) = payable(recipient).call{value: amount}("");
            if (!ok) revert EthTransferFailed(recipient, amount);
        } else {
            IERC20(token).safeTransfer(recipient, amount);
        }
    }
}
