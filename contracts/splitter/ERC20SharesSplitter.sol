// SPDX-License-Identifier: MIT
// Adapted & hardened from Constant-Time Splitter (Copyright 2022-2025 Dingbat Soy LLC) — see LICENSE-NOTICE.md
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "./AutoPullSplitter.sol";
import "../interfaces/InitializableSplitter.sol";
import "./Errors.sol";

/// @title ERC20SharesSplitter
/// @notice Tokenized / DAO-governed Data Union splitter whose shares are tracked by an ERC-20 `SplitterShare`.
/// @dev Hardened vs upstream:
///  - Fixed `init()` checking `upstreamSplitter_` parameter instead of uninitialized storage var.
///  - Sets `initializer` admin on EIP-1167 clones via `initWithAdmin()` / `init()` so `releaseUnallocated()`
///    and `recoverFrozenTokens()` remain callable by the union admin (and blocked for non-admins).
contract ERC20SharesSplitter is AutoPullSplitter, InitializableSplitter {
    address public sharesToken;
    address public initializer;

    event InitializerUpdated(address indexed newInitializer);

    constructor() {
        initializer = msg.sender;
    }

    function init(
        address sharesToken_,
        address[] calldata tokens,
        address upstreamSplitter_,
        uint256 configOptions_
    ) public override {
        _init(sharesToken_, msg.sender, tokens, upstreamSplitter_, configOptions_);
    }

    /// @notice Factory-compatible initializer that binds `admin_` as the clone's `initializer` admin.
    function initWithAdmin(
        address sharesToken_,
        address admin_,
        address[] calldata tokens,
        address upstreamSplitter_,
        uint256 configOptions_
    ) external {
        _init(sharesToken_, admin_, tokens, upstreamSplitter_, configOptions_);
    }

    function _init(
        address sharesToken_,
        address admin_,
        address[] calldata tokens,
        address upstreamSplitter_,
        uint256 configOptions_
    ) internal {
        if (sharesToken != address(0)) revert AlreadyInitialized();
        if (sharesToken_ == address(0) || admin_ == address(0)) revert InvalidAddress();
        if (tokens.length == 0) revert EmptyTokenList();
        if (initializer != address(0) && msg.sender != initializer) revert NotInitializer();
        initializer = admin_;
        emit InitializerUpdated(admin_);
        sharesToken = sharesToken_;
        if (upstreamSplitter_ != address(0)) {
            _setUpstreamSplitter(ISplitter(upstreamSplitter_));
        }
        configOptions = configOptions_;
        for (uint256 i = 0; i < tokens.length; i++) {
            _addSupportedToken(tokens[i]);
        }
    }

    function transferAdmin(address newAdmin) external {
        if (initializer == address(0) || msg.sender != initializer) revert NotOwner();
        if (newAdmin == address(0)) revert InvalidAddress();
        initializer = newAdmin;
        emit InitializerUpdated(newAdmin);
    }

    function shares(address shareholder) public view override returns (uint256) {
        return IERC20(sharesToken).balanceOf(shareholder);
    }

    function totalShares() public view override returns (uint256) {
        return IERC20(sharesToken).totalSupply();
    }

    /// @notice Release funds parked while totalShares == 0 into distributable RPS across current share holders.
    function releaseUnallocated() external {
        if (initializer == address(0) || msg.sender != initializer) revert NotOwner();
        _releaseUnallocated();
    }

    function recoverFrozenTokens(
        address token,
        address recipient,
        uint256 amount
    ) public {
        if (initializer == address(0) || msg.sender != initializer) revert NotOwner();
        _recoverFrozenTokens(token, recipient, amount);
    }
}
