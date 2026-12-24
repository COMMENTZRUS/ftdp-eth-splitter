// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {FtdpBaseSplitter} from "./FtdpBaseSplitter.sol";

/**
 * @title FtdpAdminSplitter
 * @notice Clean-room MIT admin-controlled constant-time splitter for FTDP Data Unions,
 *         Comment Protocol prize pools, and ecosystem collaborator payouts.
 *         Safe for both standalone deployment and EIP-1167 minimal proxy clones.
 */
contract FtdpAdminSplitter is FtdpBaseSplitter {
    struct HolderAndShares {
        address shareholder;
        uint256 shares;
    }

    bytes32 public constant HOLDER_AND_SHARES_TYPEHASH =
        keccak256("HolderAndShares(address shareholder,uint256 shares)");

    // Field order MUST match abi.encode in setSharesMultiMeta: (updates, nonce, deadline)
    bytes32 public constant SET_SHARES_MULTI_TYPEHASH =
        keccak256(
            "SetSharesMulti(HolderAndShares[] updates,uint256 nonce,uint256 deadline)HolderAndShares(address shareholder,uint256 shares)"
        );

    error NotOwner();
    error NotPendingOwner();

    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferCancelled(address indexed currentOwner, address indexed cancelledPendingOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event SharesUpdated(address indexed shareholder, uint256 oldShares, uint256 newShares, uint256 newTotalShares);

    address public owner;
    address public pendingOwner;
    mapping(address => uint256) private _shares;
    uint256 private _totalShares;
    /// @notice Count of shareholders whose current share balance is strictly greater than zero.
    uint256 public activeShareholders;

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /**
     * @param lockImplementation If true, marks this instance initialized so an EIP-1167 implementation
     *        contract cannot be hijacked directly while clones start with `initialized == false`.
     * @param eip712Name_ Configurable EIP-712 domain name (defaults to `"FTDPDataUnion"` if empty).
     */
    constructor(bool lockImplementation, string memory eip712Name_)
        FtdpBaseSplitter(eip712Name_, "1")
    {
        if (lockImplementation) {
            initialized = true;
        }
    }

    /**
     * @notice Initializes a standalone deployment or EIP-1167 clone.
     */
    function init(
        address owner_,
        address[] calldata tokens,
        address upstreamSplitter_,
        uint256 configOptions_
    ) external {
        _initCore(owner_, tokens, upstreamSplitter_, configOptions_);
    }

    /**
     * @notice Atomically initializes the splitter and seeds initial shares in one transaction.
     */
    function initWithShares(
        address owner_,
        address[] calldata tokens,
        address upstreamSplitter_,
        uint256 configOptions_,
        HolderAndShares[] calldata initialShares
    ) external {
        _initCore(owner_, tokens, upstreamSplitter_, configOptions_);
        if (initialShares.length > 0) {
            _setSharesMulti(initialShares);
        }
    }

    function _initCore(
        address owner_,
        address[] calldata tokens,
        address upstreamSplitter_,
        uint256 configOptions_
    ) internal {
        if (initialized) revert AlreadyInitialized();
        if (owner_ == address(0)) revert ZeroAddress();
        if (tokens.length == 0) revert NoTokensSpecified();
        if (tokens.length > MAX_SUPPORTED_TOKENS) revert TooManyTokens();

        initialized = true;
        owner = owner_;
        emit OwnershipTransferred(address(0), owner_);

        configOptions = configOptions_;
        for (uint256 i = 0; i < tokens.length; i++) {
            _addSupportedToken(tokens[i]);
        }

        if (upstreamSplitter_ != address(0)) {
            _setUpstreamSplitter(upstreamSplitter_);
        }
    }

    function totalShares() public view override returns (uint256) {
        return _totalShares;
    }

    function shares(address shareholder) public view override returns (uint256) {
        return _shares[shareholder];
    }

    function _applyShareDelta(address shareholder, uint256 newShares) internal {
        uint256 oldShares = _shares[shareholder];
        if (newShares == oldShares) return;

        if (oldShares == 0 && newShares > 0) {
            activeShareholders += 1;
        } else if (oldShares > 0 && newShares == 0) {
            activeShareholders -= 1;
        }

        if (newShares > oldShares) {
            _totalShares += newShares - oldShares;
        } else {
            _totalShares -= oldShares - newShares;
        }

        _shares[shareholder] = newShares;
        emit SharesUpdated(shareholder, oldShares, newShares, _totalShares);
    }

    function _setShares(address shareholder, uint256 newShares) internal {
        if (shareholder == address(0)) revert ZeroAddress();
        if (shareholder == address(this)) revert InvalidShareholder();
        _saveRPS();
        _saveAccrual(shareholder);
        _applyShareDelta(shareholder, newShares);
    }

    /**
     * @notice Batched share update calling `_saveRPS()` strictly once, checkpointing all affected
     *         shareholder accruals before mutating shares, and maintaining `activeShareholders`.
     */
    function _setSharesMulti(HolderAndShares[] calldata updates) internal {
        uint256 len = updates.length;
        if (len == 0) return;

        _saveRPS();
        for (uint256 i = 0; i < len; i++) {
            address sh = updates[i].shareholder;
            if (sh == address(0)) revert ZeroAddress();
            if (sh == address(this)) revert InvalidShareholder();
            _saveAccrual(sh);
        }
        for (uint256 i = 0; i < len; i++) {
            _applyShareDelta(updates[i].shareholder, updates[i].shares);
        }
    }

    function setShares(address shareholder, uint256 newShares) external onlyOwner nonReentrant {
        _setShares(shareholder, newShares);
    }

    function setSharesMulti(HolderAndShares[] calldata updates) external onlyOwner nonReentrant {
        _setSharesMulti(updates);
    }

    function increaseShares(address shareholder, uint256 amount) external onlyOwner nonReentrant {
        _setShares(shareholder, _shares[shareholder] + amount);
    }

    function decreaseShares(address shareholder, uint256 amount) external onlyOwner nonReentrant {
        _setShares(shareholder, _shares[shareholder] - amount);
    }

    function _encodeUpdates(HolderAndShares[] calldata updates) internal pure returns (bytes32) {
        uint256 len = updates.length;
        bytes32[] memory hashes = new bytes32[](len);
        for (uint256 i = 0; i < len; i++) {
            hashes[i] = keccak256(
                abi.encode(HOLDER_AND_SHARES_TYPEHASH, updates[i].shareholder, updates[i].shares)
            );
        }
        return keccak256(abi.encodePacked(hashes));
    }

    /**
     * @notice Relayed EIP-712 meta-transaction allowing any relayer to submit owner-signed
     *         (EOA or ERC-1271 smart wallet) share updates.
     */
    function setSharesMultiMeta(
        HolderAndShares[] calldata updates,
        uint256 deadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external nonReentrant {
        _setSharesMultiMeta(updates, deadline, abi.encodePacked(r, s, v));
    }

    /**
     * @notice Bytes-signature overload supporting arbitrary-length ERC-1271 smart-wallet signatures.
     */
    function setSharesMultiMetaBytes(
        HolderAndShares[] calldata updates,
        uint256 deadline,
        bytes calldata signature
    ) external nonReentrant {
        _setSharesMultiMeta(updates, deadline, signature);
    }

    function _setSharesMultiMeta(
        HolderAndShares[] calldata updates,
        uint256 deadline,
        bytes memory signature
    ) internal {
        if (!initialized) revert NotInitialized();
        if (block.timestamp >= deadline) revert SignatureExpired(deadline, block.timestamp);

        uint256 currentNonce = _useNonce(owner);
        bytes32 structHash = keccak256(
            abi.encode(SET_SHARES_MULTI_TYPEHASH, _encodeUpdates(updates), currentNonce, deadline)
        );
        if (!SignatureChecker.isValidSignatureNow(owner, _hashTypedDataV4(structHash), signature)) {
            revert InvalidSignature();
        }

        _setSharesMulti(updates);
    }

    function setUpstreamSplitter(address newUpstream) external onlyOwner {
        _setUpstreamSplitter(newUpstream);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    function cancelOwnershipTransfer() external onlyOwner {
        address cancelled = pendingOwner;
        pendingOwner = address(0);
        emit OwnershipTransferCancelled(owner, cancelled);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotPendingOwner();
        address oldOwner = owner;
        owner = pendingOwner;
        pendingOwner = address(0);
        emit OwnershipTransferred(oldOwner, owner);
    }

    function recoverNonSplitToken(address token, address recipient, uint256 amount) external onlyOwner nonReentrant {
        _recoverNonSplitToken(token, recipient, amount);
    }

    function releaseUnallocatedToPool(address token, uint256 amount) external onlyOwner nonReentrant {
        _releaseUnallocatedToPool(token, amount);
    }

    function releaseUnallocated(address token) external onlyOwner nonReentrant {
        _releaseUnallocatedToken(token);
    }

    function releaseUnallocated() external onlyOwner nonReentrant {
        _releaseAllUnallocated();
    }

    function sweepUnallocated(address token, address recipient, uint256 amount) external onlyOwner nonReentrant {
        _sweepUnallocated(token, recipient, amount);
    }
}
