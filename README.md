# FTDP ETH MultiSplitter (`@ftdp/eth-splitter`)

Standalone, audited Constant-Time MultiSplitter EVM smart contracts used by the Fair Trade Data Protocol (`COMMENTZRUS/fair-trade-data-protocol`).

## Contracts (`contracts/`)
- `contracts/splitter/AbstractSplitter.sol` — `O(1)` `1e27`-scaled RPS multi-token splitter with ceiling accrual accounting, `ReentrancyGuard`, zero-share unallocated parking, and `_recoverFrozenTokens()`.
- `contracts/splitter/AutoPullSplitter.sol` — Recursive upstream pull-on-demand cascading splitter.
- `contracts/splitter/AdminControlledSplitter.sol` — EIP-1167 cloneable admin-weighted splitter with EIP-712 meta-transactions (`setSharesMultiMeta`) and `releaseUnallocated()`.
- `contracts/splitter/ERC20SharesSplitter.sol` — Token-weighted splitter with `initWithAdmin()` / `transferAdmin()` for EIP-1167 clones.
- `contracts/splitter/SplitterShare.sol`, `DynamicSplitterShare.sol`, `VotesSplitterShare.sol` — ERC-20 share tokens with hook-checkpointed transfers and OpenZeppelin `ERC20Votes` governance.
- `contracts/splitter/Beneficiary.sol`, `Errors.sol`, and `contracts/interfaces/*`.

## Usage as an Imported Package
```solidity
import "@ftdp/eth-splitter/contracts/splitter/AdminControlledSplitter.sol";
import "@ftdp/eth-splitter/contracts/splitter/ERC20SharesSplitter.sol";
import "@ftdp/eth-splitter/contracts/splitter/DynamicSplitterShare.sol";
import "@ftdp/eth-splitter/contracts/splitter/VotesSplitterShare.sol";
import "@ftdp/eth-splitter/contracts/interfaces/InitializableSplitter.sol";
import "@ftdp/eth-splitter/contracts/interfaces/InitializableShare.sol";
```

## Build & Test
```bash
npm install
npm run test:evm
npx hardhat test
```
