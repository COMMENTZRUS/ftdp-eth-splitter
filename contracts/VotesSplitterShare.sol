// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Votes} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Votes.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {IFtdpSplitter} from "./IFtdpSplitter.sol";

/**
 * @title VotesSplitterShare
 * @notice Clean-room MIT clone-safe ERC20Votes share token wired to `FtdpERC20Splitter`
 *         and compatible with OpenZeppelin v5 `Governor` (`DataUnionGovernor`).
 */
contract VotesSplitterShare is ERC20Votes {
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
     * @dev EIP-712 voting/delegation domain is statically initialized to `"FTDPVotesShare"` (version `"1"`)
     *      for clone compatibility and exposed dynamically via `eip712Domain()`.
     */
    constructor(bool lockImplementation)
        ERC20("FTDP Votes Share", "FTDV")
        EIP712("FTDPVotesShare", "1")
    {
        if (lockImplementation) {
            initialized = true;
        }
    }

    function name() public view virtual override returns (string memory) {
        return bytes(_tokenName).length > 0 ? _tokenName : "FTDP Votes Share";
    }

    function symbol() public view virtual override returns (string memory) {
        return bytes(_tokenSymbol).length > 0 ? _tokenSymbol : "FTDV";
    }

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
     * @notice Mints new voting share tokens (only callable by `minter`).
     * @dev Governance warning: retaining an EOA `minter` allows minting voting power prior to a
     *      proposal snapshot. Renounce via `setMinter(address(0))` or transfer to a timelocked DAO.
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
