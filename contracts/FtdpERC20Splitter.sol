// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {FtdpBaseSplitter} from "./FtdpBaseSplitter.sol";
import {IFtdpSplitter} from "./IFtdpSplitter.sol";

/**
 * @title FtdpERC20Splitter
 * @notice Clean-room MIT constant-time splitter whose shares are backed by an ERC-20 share token
 *         (`FtdpShareToken` or `VotesSplitterShare`). Safe for standalone or EIP-1167 clones.
 */
contract FtdpERC20Splitter is FtdpBaseSplitter {
    error NotAdmin();
    error NotPendingAdmin();

    event AdminTransferStarted(address indexed previousAdmin, address indexed newAdmin);
    event AdminTransferCancelled(address indexed currentAdmin, address indexed cancelledPendingAdmin);
    event AdminTransferred(address indexed previousAdmin, address indexed newAdmin);

    address public admin;
    address public pendingAdmin;
    address public sharesToken;

    modifier onlyAdmin() {
        if (msg.sender != admin) revert NotAdmin();
        _;
    }

    constructor(bool lockImplementation, string memory eip712Name_)
        FtdpBaseSplitter(eip712Name_, "1")
    {
        if (lockImplementation) {
            initialized = true;
        }
    }

    /**
     * @notice Initializes a standalone or EIP-1167 clone `FtdpERC20Splitter`.
     * @dev Only non-reverting ERC-20 tokens without pre-debit transfer hooks may be included in `tokens`.
     *      There is no token-removal path; a token whose `balanceOf` reverts permanently halts accounting.
     */
    function init(
        address admin_,
        address sharesToken_,
        address[] calldata tokens,
        address upstreamSplitter_,
        uint256 configOptions_
    ) external {
        if (initialized) revert AlreadyInitialized();
        if (admin_ == address(0) || sharesToken_ == address(0)) revert ZeroAddress();
        if (tokens.length == 0) revert NoTokensSpecified();
        if (tokens.length > MAX_SUPPORTED_TOKENS) revert TooManyTokens();

        initialized = true;
        admin = admin_;
        sharesToken = sharesToken_;
        configOptions = configOptions_;
        emit AdminTransferred(address(0), admin_);

        for (uint256 i = 0; i < tokens.length; i++) {
            _addSupportedToken(tokens[i]);
        }

        if (upstreamSplitter_ != address(0)) {
            _setUpstreamSplitter(upstreamSplitter_);
        }
    }

    function totalShares() public view override returns (uint256) {
        return IERC20(sharesToken).totalSupply();
    }

    function shares(address shareholder) public view override returns (uint256) {
        return IERC20(sharesToken).balanceOf(shareholder);
    }

    function setUpstreamSplitter(address newUpstream) external onlyAdmin {
        _setUpstreamSplitter(newUpstream);
    }

    function recoverNonSplitToken(address token, address recipient, uint256 amount) external onlyAdmin nonReentrant {
        _recoverNonSplitToken(token, recipient, amount);
    }

    function releaseUnallocatedToPool(address token, uint256 amount) external onlyAdmin nonReentrant {
        _releaseUnallocatedToPool(token, amount);
    }

    function releaseUnallocated(address token) external onlyAdmin nonReentrant {
        _releaseUnallocatedToken(token);
    }

    function releaseUnallocated() external onlyAdmin nonReentrant {
        _releaseAllUnallocated();
    }

    function sweepUnallocated(address token, address recipient, uint256 amount) external onlyAdmin nonReentrant {
        _sweepUnallocated(token, recipient, amount);
    }

    function transferAdmin(address newAdmin) external onlyAdmin {
        if (newAdmin == address(0)) revert ZeroAddress();
        pendingAdmin = newAdmin;
        emit AdminTransferStarted(admin, newAdmin);
    }

    function cancelAdminTransfer() external onlyAdmin {
        address cancelled = pendingAdmin;
        pendingAdmin = address(0);
        emit AdminTransferCancelled(admin, cancelled);
    }

    function acceptAdmin() external {
        if (msg.sender != pendingAdmin) revert NotPendingAdmin();
        address prev = admin;
        admin = pendingAdmin;
        pendingAdmin = address(0);
        emit AdminTransferred(prev, admin);
    }
}

/**
 * @title FtdpShareToken
 * @notice Clone-safe MIT ERC-20 + EIP-2612 Permit share token wired to an `FtdpERC20Splitter`.
 *         Every mint, burn, and transfer checkpoints RPS and shareholder accruals automatically.
 */
contract FtdpShareToken is ERC20Permit {
    error AlreadyInitialized();
    error ZeroAddress();
    error NotMinter();
    error NotPendingMinter();
    error UseProposeMinter();
    error TransferToSplitter();

    event MinterTransferStarted(address indexed currentMinter, address indexed pendingMinter);
    event MinterTransferCancelled(address indexed currentMinter, address indexed cancelledPendingMinter);
    event MinterUpdated(address indexed newMinter);

    IFtdpSplitter public splitter;
    address public minter;
    address public pendingMinter;
    bool public initialized;

    string private _tokenName;
    string private _tokenSymbol;

    /**
     * @dev EIP-2612 permit domain is statically initialized to `"FTDPUnionShare"` (version `"1"`)
     *      for clone compatibility and exposed dynamically via `eip712Domain()`.
     */
    constructor(bool lockImplementation)
        ERC20("FTDP Union Share", "FTDU")
        ERC20Permit("FTDPUnionShare")
    {
        if (lockImplementation) {
            initialized = true;
        }
    }

    function name() public view virtual override returns (string memory) {
        return bytes(_tokenName).length > 0 ? _tokenName : "FTDP Union Share";
    }

    function symbol() public view virtual override returns (string memory) {
        return bytes(_tokenSymbol).length > 0 ? _tokenSymbol : "FTDU";
    }

    /**
     * @notice Initializes a clone or standalone `FtdpShareToken`.
     */
    function init(
        address splitter_,
        string calldata name_,
        string calldata symbol_,
        uint256 initialSupply,
        address recipient,
        address minter_
    ) external {
        if (initialized) revert AlreadyInitialized();
        if (splitter_ == address(0)) revert ZeroAddress();

        initialized = true;
        splitter = IFtdpSplitter(splitter_);
        _tokenName = name_;
        _tokenSymbol = symbol_;
        minter = minter_;

        if (initialSupply > 0) {
            if (recipient == address(0)) revert ZeroAddress();
            _mint(recipient, initialSupply);
        }
    }

    /**
     * @notice Mints new share tokens (only callable by `minter`).
     * @dev Governance warning: retaining an EOA `minter` allows unilateral share dilution.
     *      Renounce via `setMinter(address(0))` or assign `minter` to a timelocked governance contract.
     */
    function mint(address to, uint256 amount) external {
        if (minter == address(0) || msg.sender != minter) revert NotMinter();
        _mint(to, amount);
    }

    function burn(uint256 amount) external {
        _burn(msg.sender, amount);
    }

    function setMinter(address newMinter) external {
        if (minter == address(0) || msg.sender != minter) revert NotMinter();
        if (newMinter != address(0)) revert UseProposeMinter();
        minter = address(0);
        pendingMinter = address(0);
        emit MinterUpdated(address(0));
    }

    function proposeMinter(address newMinter) external {
        if (minter == address(0) || msg.sender != minter) revert NotMinter();
        if (newMinter == address(0)) revert ZeroAddress();
        pendingMinter = newMinter;
        emit MinterTransferStarted(minter, newMinter);
    }

    function cancelMinterTransfer() external {
        if (minter == address(0) || msg.sender != minter) revert NotMinter();
        address cancelled = pendingMinter;
        pendingMinter = address(0);
        emit MinterTransferCancelled(minter, cancelled);
    }

    function acceptMinter() external {
        if (pendingMinter == address(0) || msg.sender != pendingMinter) revert NotPendingMinter();
        minter = pendingMinter;
        pendingMinter = address(0);
        emit MinterUpdated(minter);
    }

    function _update(address from, address to, uint256 value) internal virtual override {
        if (to == address(splitter)) revert TransferToSplitter();
        splitter.saveRPS();
        if (from != address(0)) {
            splitter.saveAccrualOnly(from);
        }
        if (to != address(0) && to != from) {
            splitter.saveAccrualOnly(to);
        }
        super._update(from, to, value);
    }
}
