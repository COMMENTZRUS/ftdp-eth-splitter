// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @title IFtdpSplitter
 * @notice Clean-room constant-time multi-token revenue splitter interface for FTDP Data Unions
 *         and ecosystem apps (Comment Protocol, Panorama, Streamy).
 */
interface IFtdpSplitter {
    function totalShares() external view returns (uint256);
    function shares(address shareholder) external view returns (uint256);
    function tokenSupported(address token) external view returns (bool);
    function supportedTokensAll() external view returns (address[] memory);

    function totalReceived(address token) external view returns (uint256);
    function totalWithdrawn(address token) external view returns (uint256);
    function receiptsPerShare(address token) external view returns (uint256);
    function totalAllotment(address shareholder, address token) external view returns (uint256);
    function withdrawn(address shareholder, address token) external view returns (uint256);
    function availableAllotment(address shareholder, address token) external view returns (uint256);
    function unallocatedBalance(address token) external view returns (uint256);
    function beneficiaryOf(address shareholder) external view returns (address);

    function saveRPS() external;
    function saveAccrual(address shareholder) external;
    function saveAccrualOnly(address shareholder) external;
    function withdraw(address shareholder, address token, uint256 amount) external;
    function withdrawAll(address shareholder, address token) external returns (uint256);
}
