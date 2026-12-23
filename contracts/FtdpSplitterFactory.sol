// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {FtdpAdminSplitter} from "./FtdpAdminSplitter.sol";
import {FtdpERC20Splitter} from "./FtdpERC20Splitter.sol";

/**
 * @title FtdpSplitterFactory
 * @notice Clean-room MIT EIP-1167 minimal proxy factory for deploying deterministic CREATE2
 *         `FtdpAdminSplitter` and `FtdpERC20Splitter` instances.
 */
contract FtdpSplitterFactory {
    address public immutable adminSplitterImplementation;
    address public immutable erc20SplitterImplementation;

    error ZeroImplementation();
    error UninitializedImplementation();

    event AdminSplitterDeployed(
        address indexed splitter,
        address indexed owner,
        bytes32 indexed salt,
        address upstreamSplitter
    );
    event ERC20SplitterDeployed(
        address indexed splitter,
        address indexed admin,
        address indexed sharesToken,
        bytes32 salt,
        address upstreamSplitter
    );

    constructor(address adminImpl_, address erc20Impl_) {
        if (adminImpl_ == address(0) || erc20Impl_ == address(0)) revert ZeroImplementation();
        if (!FtdpAdminSplitter(payable(adminImpl_)).initialized()) revert UninitializedImplementation();
        if (!FtdpERC20Splitter(payable(erc20Impl_)).initialized()) revert UninitializedImplementation();
        adminSplitterImplementation = adminImpl_;
        erc20SplitterImplementation = erc20Impl_;
    }

    function predictAdminSplitterAddress(address deployer, bytes32 salt) external view returns (address) {
        bytes32 scopedSalt = keccak256(abi.encodePacked(deployer, salt));
        return Clones.predictDeterministicAddress(adminSplitterImplementation, scopedSalt, address(this));
    }

    function predictERC20SplitterAddress(address deployer, bytes32 salt) external view returns (address) {
        bytes32 scopedSalt = keccak256(abi.encodePacked(deployer, salt));
        return Clones.predictDeterministicAddress(erc20SplitterImplementation, scopedSalt, address(this));
    }

    function deployAdminSplitter(
        bytes32 salt,
        address owner_,
        address[] calldata tokens,
        address upstreamSplitter_,
        uint256 configOptions_,
        FtdpAdminSplitter.HolderAndShares[] calldata initialShares
    ) external returns (address splitterAddr) {
        bytes32 scopedSalt = keccak256(abi.encodePacked(msg.sender, salt));
        splitterAddr = Clones.cloneDeterministic(adminSplitterImplementation, scopedSalt);
        FtdpAdminSplitter(payable(splitterAddr)).initWithShares(
            owner_,
            tokens,
            upstreamSplitter_,
            configOptions_,
            initialShares
        );

        emit AdminSplitterDeployed(splitterAddr, owner_, salt, upstreamSplitter_);
    }

    function deployERC20Splitter(
        bytes32 salt,
        address admin_,
        address sharesToken_,
        address[] calldata tokens,
        address upstreamSplitter_,
        uint256 configOptions_
    ) external returns (address splitterAddr) {
        bytes32 scopedSalt = keccak256(abi.encodePacked(msg.sender, salt));
        splitterAddr = Clones.cloneDeterministic(erc20SplitterImplementation, scopedSalt);
        FtdpERC20Splitter(payable(splitterAddr)).init(
            admin_,
            sharesToken_,
            tokens,
            upstreamSplitter_,
            configOptions_
        );
        emit ERC20SplitterDeployed(splitterAddr, admin_, sharesToken_, salt, upstreamSplitter_);
    }
}
