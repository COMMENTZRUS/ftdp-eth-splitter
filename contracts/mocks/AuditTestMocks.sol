// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IFtdpSplitter} from "../IFtdpSplitter.sol";

/// @notice Test mock ERC-20 invoking a callback BEFORE debiting sender balance, simulating
///         pre-debit transfer hooks to verify cross-function ReentrancyGuard protection.
contract MockPreDebitHookERC20 is ERC20 {
    address public hookTarget;
    bool public inHook;
    bool public reentrancyBlocked;
    bool public attempted;

    constructor() ERC20("Hook Token", "HOOK") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setHookTarget(address target_) external {
        hookTarget = target_;
    }

    function transfer(address to, uint256 value) public override returns (bool) {
        if (!inHook && msg.sender == hookTarget && hookTarget != address(0)) {
            inHook = true;
            attempted = true;
            try IFtdpSplitter(hookTarget).saveRPS() {
                reentrancyBlocked = false;
            } catch {
                reentrancyBlocked = true;
            }
            inHook = false;
        }
        return super.transfer(to, value);
    }
}

/// @notice Test mock ERC-20 whose balance can be burned from any holder to simulate negative rebasing.
contract MockRebasingERC20 is ERC20 {
    constructor() ERC20("Rebase Token", "REB") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function slash(address from, uint256 amount) external {
        _burn(from, amount);
    }
}

/// @notice Test mock upstream with malformed/reverting upstreamSplitter() return values.
contract MockBadCycleUpstream {
    enum Mode {
        REVERT_WITH_DATA,
        DIRTY_UPPER_BITS,
        SHORT_RETURN
    }

    Mode public mode;

    constructor(Mode mode_) {
        mode = mode_;
    }

    function upstreamSplitter() external view returns (bytes32) {
        if (mode == Mode.REVERT_WITH_DATA) {
            revert("boom");
        }
        if (mode == Mode.DIRTY_UPPER_BITS) {
            return bytes32(uint256(1) << 200);
        }
        assembly {
            return(0, 4)
        }
    }
}
