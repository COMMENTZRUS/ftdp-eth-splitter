// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IFtdpSplitter} from "../../contracts/IFtdpSplitter.sol";
import {FtdpBaseSplitter} from "../../contracts/FtdpBaseSplitter.sol";
import {FtdpAdminSplitter} from "../../contracts/FtdpAdminSplitter.sol";
import {FtdpERC20Splitter, FtdpShareToken} from "../../contracts/FtdpERC20Splitter.sol";
import {VotesSplitterShare} from "../../contracts/VotesSplitterShare.sol";
import {FtdpSplitterFactory} from "../../contracts/FtdpSplitterFactory.sol";
import {MockERC20} from "../../contracts/mocks/MockERC20.sol";
import {MockFeeOnTransferERC20} from "../../contracts/mocks/MockFeeOnTransferERC20.sol";
import {ReentrantReceiver} from "../../contracts/mocks/ReentrantReceiver.sol";

interface Vm {
    function addr(uint256 privateKey) external pure returns (address);
    function sign(uint256 privateKey, bytes32 digest) external pure returns (uint8 v, bytes32 r, bytes32 s);
    function prank(address msgSender) external;
    function deal(address who, uint256 newBalance) external;
    function warp(uint256 newTimestamp) external;
    function expectRevert(bytes4 revertData) external;
    function expectRevert(bytes calldata revertData) external;
    function expectRevert() external;
}

contract MockSmartWallet {
    uint256 public totalEthReceived;
    event Received(address sender, uint256 amount);

    receive() external payable {
        totalEthReceived += msg.value;
        emit Received(msg.sender, msg.value);
    }
}

contract FtdpSplitterTest {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    uint256 private constant OWNER_PK = 0xA11CE;
    uint256 private constant ALICE_PK = 0xB0B;

    address private owner;
    address private alice;
    address private bob = address(0x2002);
    address private charlie = address(0x3003);
    address private relayer = address(0x4004);
    address private treasury = address(0x5005);

    MockERC20 private usdc;
    MockERC20 private bonus;
    FtdpAdminSplitter private adminImpl;
    FtdpERC20Splitter private erc20Impl;
    FtdpSplitterFactory private factory;

    function setUp() public {
        owner = vm.addr(OWNER_PK);
        alice = vm.addr(ALICE_PK);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        bonus = new MockERC20("Bonus Token", "BON", 18);
        adminImpl = new FtdpAdminSplitter(true, "FTDPDataUnion");
        erc20Impl = new FtdpERC20Splitter(true, "FTDPDataUnion");
        factory = new FtdpSplitterFactory(address(adminImpl), address(erc20Impl));
        vm.warp(1_700_000_000);
    }

    function _eq(uint256 a, uint256 b, string memory msg_) internal pure {
        require(a == b, msg_);
    }

    function _eqAddr(address a, address b, string memory msg_) internal pure {
        require(a == b, msg_);
    }

    function _eqBytes32(bytes32 a, bytes32 b, string memory msg_) internal pure {
        require(a == b, msg_);
    }

    function _emptyShares() internal pure returns (FtdpAdminSplitter.HolderAndShares[] memory) {
        return new FtdpAdminSplitter.HolderAndShares[](0);
    }

    function _digest(bytes32 domainSeparator, bytes32 structHash) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked("\x19\x01", domainSeparator, structHash));
    }

    function testMultiTokenSaveRpsContinuesPastZeroEth() public {
        address[] memory tokens = new address[](2);
        tokens[0] = address(0);
        tokens[1] = address(usdc);

        FtdpAdminSplitter.HolderAndShares[] memory initShares = new FtdpAdminSplitter.HolderAndShares[](2);
        initShares[0] = FtdpAdminSplitter.HolderAndShares({shareholder: alice, shares: 100});
        initShares[1] = FtdpAdminSplitter.HolderAndShares({shareholder: bob, shares: 100});

        bytes32 salt = keccak256("multi-token-1");
        address splitterAddr = factory.deployAdminSplitter(salt, owner, tokens, address(0), 0, initShares);
        FtdpAdminSplitter splitter = FtdpAdminSplitter(payable(splitterAddr));

        usdc.mint(splitterAddr, 100_000_000);
        vm.prank(owner);
        splitter.setShares(bob, 0);

        _eq(splitter.availableAllotment(bob, address(usdc)), 50_000_000, "bob must get 50 USDC");
        _eq(splitter.availableAllotment(alice, address(usdc)), 50_000_000, "alice must get 50 USDC");
        _eq(splitter.activeShareholders(), 1, "activeShareholders after bob removed");

        usdc.mint(splitterAddr, 40_000_000);
        vm.prank(owner);
        splitter.setShares(charlie, 100);
        _eq(splitter.activeShareholders(), 2, "activeShareholders after charlie added");
        _eq(splitter.availableAllotment(charlie, address(usdc)), 0, "charlie late joiner gets 0");
        _eq(splitter.availableAllotment(alice, address(usdc)), 90_000_000, "alice gets 90 USDC");

        vm.prank(bob);
        splitter.withdrawAll(bob, address(usdc));
        vm.prank(alice);
        splitter.withdrawAll(alice, address(usdc));
        _eq(usdc.balanceOf(bob), 50_000_000, "bob withdrawn");
        _eq(usdc.balanceOf(alice), 90_000_000, "alice withdrawn");
    }

    function testActiveShareholdersCounterWithDuplicatesAndBatches() public {
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);
        address splitterAddr = factory.deployAdminSplitter(keccak256("active-cnt"), owner, tokens, address(0), 0, _emptyShares());
        FtdpAdminSplitter splitter = FtdpAdminSplitter(payable(splitterAddr));

        FtdpAdminSplitter.HolderAndShares[] memory batch1 = new FtdpAdminSplitter.HolderAndShares[](4);
        batch1[0] = FtdpAdminSplitter.HolderAndShares({shareholder: alice, shares: 50});
        batch1[1] = FtdpAdminSplitter.HolderAndShares({shareholder: bob, shares: 50});
        batch1[2] = FtdpAdminSplitter.HolderAndShares({shareholder: alice, shares: 75}); // update duplicate
        batch1[3] = FtdpAdminSplitter.HolderAndShares({shareholder: charlie, shares: 0}); // zero stays inactive

        vm.prank(owner);
        splitter.setSharesMulti(batch1);
        _eq(splitter.activeShareholders(), 2, "2 active after batch1");
        _eq(splitter.totalShares(), 125, "125 total shares");

        FtdpAdminSplitter.HolderAndShares[] memory batch2 = new FtdpAdminSplitter.HolderAndShares[](2);
        batch2[0] = FtdpAdminSplitter.HolderAndShares({shareholder: bob, shares: 0});
        batch2[1] = FtdpAdminSplitter.HolderAndShares({shareholder: charlie, shares: 25});
        vm.prank(owner);
        splitter.setSharesMulti(batch2);
        _eq(splitter.activeShareholders(), 2, "2 active after swap");
        _eq(splitter.totalShares(), 100, "100 total shares");
    }

    function testConfigurableEip712DomainAndMetaTx() public {
        FtdpAdminSplitter custom = new FtdpAdminSplitter(false, "CommentProtocolPrizePool");
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);
        custom.init(owner, tokens, address(0), 0);

        // Domain separator must differ from FTDPDataUnion default
        FtdpAdminSplitter def = new FtdpAdminSplitter(false, "");
        def.init(owner, tokens, address(0), 0);
        require(custom.domainSeparatorV4() != def.domainSeparatorV4(), "domains must differ");

        // Test setSharesMultiMeta on custom domain
        FtdpAdminSplitter.HolderAndShares[] memory updates = new FtdpAdminSplitter.HolderAndShares[](2);
        updates[0] = FtdpAdminSplitter.HolderAndShares({shareholder: alice, shares: 700});
        updates[1] = FtdpAdminSplitter.HolderAndShares({shareholder: bob, shares: 300});

        bytes32[] memory elemHashes = new bytes32[](2);
        for (uint256 i = 0; i < 2; i++) {
            elemHashes[i] = keccak256(
                abi.encode(custom.HOLDER_AND_SHARES_TYPEHASH(), updates[i].shareholder, updates[i].shares)
            );
        }
        uint256 nonce = custom.nonces(owner);
        uint256 deadline = block.timestamp + 3600;
        bytes32 structHash = keccak256(
            abi.encode(custom.SET_SHARES_MULTI_TYPEHASH(), keccak256(abi.encodePacked(elemHashes)), nonce, deadline)
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(OWNER_PK, _digest(custom.domainSeparatorV4(), structHash));

        vm.prank(relayer);
        custom.setSharesMultiMeta(updates, deadline, v, r, s);
        _eq(custom.shares(alice), 700, "alice meta shares");
        _eq(custom.shares(bob), 300, "bob meta shares");
        _eq(custom.activeShareholders(), 2, "activeShareholders meta");

        // Replay must revert
        vm.prank(relayer);
        vm.expectRevert(FtdpBaseErrorsSelector.InvalidSignature);
        custom.setSharesMultiMeta(updates, deadline, v, r, s);
    }

    function testSetBeneficiaryMetaAndPayoutRedirect() public {
        FtdpAdminSplitter custom = new FtdpAdminSplitter(false, "CommentProtocolPrizePool");
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);
        custom.init(owner, tokens, address(0), 0);

        vm.prank(owner);
        custom.setShares(alice, 700);
        vm.prank(owner);
        custom.setShares(bob, 300);

        uint256 deadline = block.timestamp + 3600;
        bytes32 benHash = keccak256(
            abi.encode(custom.SET_BENEFICIARY_TYPEHASH(), alice, treasury, deadline, custom.nonces(alice))
        );
        (uint8 bv, bytes32 br, bytes32 bs) = vm.sign(ALICE_PK, _digest(custom.domainSeparatorV4(), benHash));
        vm.prank(relayer);
        custom.setBeneficiaryMeta(alice, treasury, deadline, bv, br, bs);
        _eqAddr(custom.beneficiaryOf(alice), treasury, "alice beneficiary redirected");
        _eqAddr(custom.beneficiary(alice), treasury, "beneficiary() alias");

        usdc.mint(address(custom), 1_000_000);
        vm.prank(relayer);
        custom.withdrawAll(alice, address(usdc));
        _eq(usdc.balanceOf(treasury), 700_000, "treasury received alice share");
    }

    function testDustGriefingAndUnallocatedReleaseAndSweep() public {
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);
        address splitterAddr = factory.deployAdminSplitter(keccak256("unalloc"), owner, tokens, address(0), 0, _emptyShares());
        FtdpAdminSplitter splitter = FtdpAdminSplitter(payable(splitterAddr));

        usdc.mint(splitterAddr, 1_000_000_000);
        vm.prank(owner);
        splitter.setShares(alice, 500);
        vm.prank(owner);
        splitter.setShares(bob, 500);
        _eq(splitter.unallocatedBalance(address(usdc)), 1_000_000_000, "parked");
        _eq(splitter.unallocated(address(usdc)), 1_000_000_000, "unallocated alias");
        _eq(splitter.availableAllotment(alice, address(usdc)), 0, "alice gets 0 before release");

        // Sweep 200 USDC to treasury, release remaining 800 USDC (400 each)
        vm.prank(owner);
        splitter.sweepUnallocated(address(usdc), treasury, 200_000_000);
        _eq(usdc.balanceOf(treasury), 200_000_000, "swept 200");
        vm.prank(owner);
        splitter.releaseUnallocated(address(usdc));
        _eq(splitter.availableAllotment(alice, address(usdc)), 400_000_000, "alice 400");
        _eq(splitter.availableAllotment(bob, address(usdc)), 400_000_000, "bob 400");

        // Dust resistance with 1M 18-decimal shares on FtdpERC20Splitter + FtdpShareToken
        bytes32 ercSalt = keccak256("dust-1m");
        address ercAddr = factory.predictERC20SplitterAddress(address(this), ercSalt);
        FtdpShareToken share = new FtdpShareToken(false);
        share.init(ercAddr, "Million Share", "MSH", 0, alice, owner);
        factory.deployERC20Splitter(ercSalt, owner, address(share), tokens, address(0), 0);
        FtdpERC20Splitter erc = FtdpERC20Splitter(payable(ercAddr));

        vm.prank(owner);
        share.mint(alice, 500_000 ether);
        vm.prank(owner);
        share.mint(bob, 500_000 ether);
        for (uint256 i = 0; i < 10; i++) {
            usdc.mint(ercAddr, 1);
            vm.prank(relayer);
            erc.saveRPS();
        }
        _eq(erc.availableAllotment(alice, address(usdc)), 5, "alice 5 micro-units");
        _eq(erc.availableAllotment(bob, address(usdc)), 5, "bob 5 micro-units");
    }

    function testVotesSplitterShareAndTwoStepAdminAndLock() public {
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);

        // Locked implementation rejects init
        vm.expectRevert(FtdpBaseErrorsSelector.AlreadyInitialized);
        adminImpl.init(alice, tokens, address(0), 0);

        bytes32 salt = keccak256("votes-dao");
        address ercAddr = factory.predictERC20SplitterAddress(address(this), salt);
        VotesSplitterShare votes = new VotesSplitterShare(false);
        votes.init(ercAddr, "FTDP News DAO", "FNEWS", 0, alice, owner);
        factory.deployERC20Splitter(salt, owner, address(votes), tokens, address(0), 0);
        FtdpERC20Splitter erc = FtdpERC20Splitter(payable(ercAddr));

        vm.prank(owner);
        votes.mint(alice, 100 ether);

        vm.prank(alice);
        votes.delegate(alice);
        _eq(votes.getVotes(alice), 100 ether, "alice voting power");

        usdc.mint(ercAddr, 100_000_000);
        vm.prank(owner);
        votes.mint(bob, 100 ether);
        usdc.mint(ercAddr, 100_000_000);

        _eq(erc.availableAllotment(alice, address(usdc)), 150_000_000, "alice 150 USDC");
        _eq(erc.availableAllotment(bob, address(usdc)), 50_000_000, "bob 50 USDC");

        // 2-step admin transfer
        vm.prank(owner);
        erc.transferAdmin(charlie);
        _eqAddr(erc.admin(), owner, "admin unchanged before accept");
        vm.prank(bob);
        vm.expectRevert(FtdpBaseErrorsSelector.NotPendingAdmin);
        erc.acceptAdmin();
        vm.prank(charlie);
        erc.acceptAdmin();
        _eqAddr(erc.admin(), charlie, "charlie accepted admin");
    }

    function testFeeOnTransferReceivedGuardAndReentrancyAndSmartWallet() public {
        MockFeeOnTransferERC20 fot = new MockFeeOnTransferERC20("FeeToken", "FEE", 18);
        address[] memory tokens = new address[](2);
        tokens[0] = address(0);
        tokens[1] = address(fot);

        FtdpAdminSplitter.HolderAndShares[] memory initShares = new FtdpAdminSplitter.HolderAndShares[](1);
        initShares[0] = FtdpAdminSplitter.HolderAndShares({shareholder: alice, shares: 100});
        address sAddr = factory.deployAdminSplitter(keccak256("fot-1"), owner, tokens, address(0), 0, initShares);
        FtdpAdminSplitter s = FtdpAdminSplitter(payable(sAddr));

        fot.mint(owner, 1_000 ether);
        vm.prank(owner);
        fot.transfer(sAddr, 1_000 ether);
        // Only net balance (980 ether, 2% fee burned) is accounted, never reverting
        _eq(s.availableAllotment(alice, address(fot)), 980 ether, "net FOT received");

        // Smart wallet + reentrancy guard on ETH
        MockSmartWallet sw = new MockSmartWallet();
        address[] memory ethOnly = new address[](1);
        ethOnly[0] = address(0);
        address eAddr = factory.deployAdminSplitter(keccak256("eth-reentry"), owner, ethOnly, address(0), 0, _emptyShares());
        FtdpAdminSplitter es = FtdpAdminSplitter(payable(eAddr));
        ReentrantReceiver attacker = new ReentrantReceiver(eAddr);
        vm.prank(owner);
        es.setShares(address(sw), 50);
        vm.prank(owner);
        es.setShares(address(attacker), 50);

        vm.deal(owner, 10 ether);
        vm.prank(owner);
        (bool sent, ) = eAddr.call{value: 2 ether}("");
        require(sent, "eth funding failed");

        vm.prank(relayer);
        es.withdrawAll(address(sw), address(0));
        _eq(sw.totalEthReceived(), 1 ether, "smart wallet got 1 ether");

        attacker.attack();
        require(attacker.attempted(), "reentrancy attempted");
        require(!attacker.reentrancySucceeded(), "reentrancy blocked");
        _eq(address(attacker).balance, 1 ether, "attacker got exactly 1 ether");
    }

    function testCascadingUpstreamAutoPullAndIgnoreUpstream() public {
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);

        bytes32 rootSalt = keccak256("root-pull");
        bytes32 subSalt = keccak256("sub-pull");
        address rootAddr = factory.predictAdminSplitterAddress(address(this), rootSalt);
        address subAddr = factory.predictAdminSplitterAddress(address(this), subSalt);

        FtdpAdminSplitter.HolderAndShares[] memory rootShares = new FtdpAdminSplitter.HolderAndShares[](2);
        rootShares[0] = FtdpAdminSplitter.HolderAndShares({shareholder: treasury, shares: 8000});
        rootShares[1] = FtdpAdminSplitter.HolderAndShares({shareholder: subAddr, shares: 2000});
        factory.deployAdminSplitter(rootSalt, owner, tokens, address(0), 0, rootShares);

        FtdpAdminSplitter.HolderAndShares[] memory subShares = new FtdpAdminSplitter.HolderAndShares[](2);
        subShares[0] = FtdpAdminSplitter.HolderAndShares({shareholder: alice, shares: 6000});
        subShares[1] = FtdpAdminSplitter.HolderAndShares({shareholder: bob, shares: 4000});
        factory.deployAdminSplitter(subSalt, owner, tokens, rootAddr, 0, subShares);

        FtdpAdminSplitter sub = FtdpAdminSplitter(payable(subAddr));
        usdc.mint(rootAddr, 1_000_000_000);
        usdc.mint(subAddr, 100_000_000);

        // Emergency direct-only withdrawal ignores upstream
        vm.prank(alice);
        sub.withdrawAllIgnoreUpstream(alice, address(usdc));
        _eq(usdc.balanceOf(alice), 60_000_000, "alice direct 60");

        // Regular withdrawal auto-pulls upstream 200 USDC
        vm.prank(alice);
        sub.withdrawAll(alice, address(usdc));
        _eq(usdc.balanceOf(alice), 180_000_000, "alice total 180");
        vm.prank(bob);
        sub.withdrawAll(bob, address(usdc));
        _eq(usdc.balanceOf(bob), 120_000_000, "bob total 120");
    }

    function testM4SaveAccrualDoesNotBrickWithdrawAllIgnoreUpstream() public {
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);

        bytes32 rootSalt = keccak256("m4-root");
        bytes32 subSalt = keccak256("m4-sub");
        address rootAddr = factory.predictAdminSplitterAddress(address(this), rootSalt);
        address subAddr = factory.predictAdminSplitterAddress(address(this), subSalt);

        FtdpAdminSplitter.HolderAndShares[] memory rootShares = new FtdpAdminSplitter.HolderAndShares[](1);
        rootShares[0] = FtdpAdminSplitter.HolderAndShares({shareholder: subAddr, shares: 10_000});
        factory.deployAdminSplitter(rootSalt, owner, tokens, address(0), 0, rootShares);

        FtdpAdminSplitter.HolderAndShares[] memory subShares = new FtdpAdminSplitter.HolderAndShares[](2);
        subShares[0] = FtdpAdminSplitter.HolderAndShares({shareholder: alice, shares: 6000});
        subShares[1] = FtdpAdminSplitter.HolderAndShares({shareholder: bob, shares: 4000});
        factory.deployAdminSplitter(subSalt, owner, tokens, rootAddr, 0, subShares);

        FtdpAdminSplitter sub = FtdpAdminSplitter(payable(subAddr));
        // Upstream holds 500 USDC and sub holds 100 USDC directly
        usdc.mint(rootAddr, 500_000_000);
        usdc.mint(subAddr, 100_000_000);

        // Anyone calls public saveAccrual(alice) while upstream holds funds:
        // must pull upstream first via saveRPS() so withdrawAllIgnoreUpstream NEVER underflows
        vm.prank(bob);
        sub.saveAccrual(alice);

        // Mint additional direct funds and ensure withdrawAllIgnoreUpstream succeeds with zero underflow
        // and preserves upstreamSplitter unchanged
        usdc.mint(subAddr, 100_000_000);
        vm.prank(alice);
        sub.withdrawAllIgnoreUpstream(alice, address(usdc));
        _eq(usdc.balanceOf(alice), 420_000_000, "alice received 60% of 700 USDC");
        require(address(sub.upstreamSplitter()) == rootAddr, "upstreamSplitter preserved");
    }

    function testH1H2M2L13L14HardeningInvariants() public {
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);

        // H-2: deployer-scoped CREATE2
        bytes32 salt = keccak256("scoped");
        require(
            factory.predictAdminSplitterAddress(address(this), salt) != factory.predictAdminSplitterAddress(alice, salt),
            "CREATE2 salt must bind deployer"
        );

        // H-1: reject EOA and 2-node cycles, allow disconnecting to address(0)
        FtdpAdminSplitter a = new FtdpAdminSplitter(false, "FTDPDataUnion");
        a.init(owner, tokens, address(0), 0);
        FtdpAdminSplitter b = new FtdpAdminSplitter(false, "FTDPDataUnion");
        b.init(owner, tokens, address(a), 0);

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(FtdpBaseSplitter.InvalidUpstream.selector, alice));
        a.setUpstreamSplitter(alice);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(FtdpBaseSplitter.InvalidUpstream.selector, address(b)));
        a.setUpstreamSplitter(address(b));
        vm.prank(owner);
        b.setUpstreamSplitter(address(0));
        _eqAddr(address(b.upstreamSplitter()), address(0), "disconnected");

        // M-2: reject >= 32 byte EIP-712 domain name
        vm.expectRevert(FtdpBaseSplitter.ShortStringTooLong.selector);
        new FtdpAdminSplitter(false, "ThisEip712DomainNameIsDefinitelyTooLongForShortStrings");

        // L-14: reject uninitialized implementation
        FtdpAdminSplitter badImpl = new FtdpAdminSplitter(false, "FTDPDataUnion");
        vm.expectRevert(FtdpSplitterFactory.UninitializedImplementation.selector);
        new FtdpSplitterFactory(address(badImpl), address(erc20Impl));

        // L-13: 2-step minter
        VotesSplitterShare share = new VotesSplitterShare(false);
        share.init(address(a), "Vote", "VT", 0, alice, owner);
        vm.prank(owner);
        share.proposeMinter(bob);
        vm.prank(alice);
        vm.expectRevert(VotesSplitterShare.NotPendingMinter.selector);
        share.acceptMinter();
        vm.prank(bob);
        share.acceptMinter();
        _eqAddr(share.minter(), bob, "bob accepted minter");
    }

    function testV203H3RevertingUpstreamCannotInflateAccrualAndM5ProtectsUnallocated() public {
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);

        // H-3: Reverting upstream reports 1000 USDC availableAllotment() but reverts on withdrawAll()
        RevertingMockUpstream badUpstream = new RevertingMockUpstream(1_000_000_000);
        FtdpAdminSplitter sub = new FtdpAdminSplitter(false, "FTDPDataUnion");
        sub.init(owner, tokens, address(badUpstream), 0);

        // Park 100 USDC unallocated before shares exist (tests M-5 unallocated protection)
        usdc.mint(address(sub), 100_000_000);
        sub.saveRPS();
        _eq(sub.unallocated(address(usdc)), 100_000_000, "100 USDC parked unallocated");

        FtdpAdminSplitter.HolderAndShares[] memory hs = new FtdpAdminSplitter.HolderAndShares[](2);
        hs[0] = FtdpAdminSplitter.HolderAndShares({shareholder: alice, shares: 5000});
        hs[1] = FtdpAdminSplitter.HolderAndShares({shareholder: bob, shares: 5000});
        vm.prank(owner);
        sub.setSharesMulti(hs);

        // Direct deposit of 200 USDC (100 Alice, 100 Bob)
        usdc.mint(address(sub), 200_000_000);

        // Calling public saveAccrual(alice) while badUpstream reports 1000 USDC MUST NOT crystallize phantom accrual
        sub.saveAccrual(alice);
        vm.prank(alice);
        uint256 paidAlice = sub.withdrawAllIgnoreUpstream(alice, address(usdc));
        _eq(paidAlice, 100_000_000, "alice gets ONLY her 100 USDC direct share");
        _eq(usdc.balanceOf(alice), 100_000_000, "alice balance 100 USDC");

        // Bob's 100 USDC direct share and 100 USDC unallocated remain completely intact!
        vm.prank(bob);
        uint256 paidBob = sub.withdrawAllIgnoreUpstream(bob, address(usdc));
        _eq(paidBob, 100_000_000, "bob gets full 100 USDC direct share");
        _eq(sub.unallocated(address(usdc)), 100_000_000, "unallocated untouched");
        _eq(usdc.balanceOf(address(sub)), 100_000_000, "exact parked balance remains");

        // Low #8: setBeneficiary(address(sub)) reverts with InvalidBeneficiary
        vm.prank(alice);
        vm.expectRevert(FtdpBaseSplitter.InvalidBeneficiary.selector);
        sub.setBeneficiary(address(sub));
    }

    function testV204UnderTransferringUpstreamGasCapAndRenounceOnlySetMinter() public {
        MockERC20 token2 = new MockERC20("Token Two", "TK2", 6);
        address[] memory tokens = new address[](2);
        tokens[0] = address(usdc);
        tokens[1] = address(token2);

        // (a) Under-transferring upstream reports 1000 USDC pending, delivers only 100 USDC
        UnderTransferringMockUpstream shortUpstream = new UnderTransferringMockUpstream(address(usdc), 0, 100_000_000);
        FtdpAdminSplitter sub = new FtdpAdminSplitter(false, "FTDPDataUnion");
        sub.init(owner, tokens, address(shortUpstream), 0);

        FtdpAdminSplitter.HolderAndShares[] memory hs = new FtdpAdminSplitter.HolderAndShares[](2);
        hs[0] = FtdpAdminSplitter.HolderAndShares({shareholder: alice, shares: 5000});
        hs[1] = FtdpAdminSplitter.HolderAndShares({shareholder: bob, shares: 5000});
        vm.prank(owner);
        sub.setSharesMulti(hs);

        // Now upstream claims 1000 USDC pending, but will only transfer 100 USDC on withdrawAll
        shortUpstream.setFakePending(1_000_000_000);

        // Direct 200 USDC (100 Alice, 100 Bob)
        usdc.mint(address(sub), 200_000_000);

        // Alice calling withdraw(alice, usdc, 600) MUST revert because realized share is 150 (100 direct + 50 delivered)
        vm.prank(alice);
        vm.expectRevert();
        sub.withdraw(alice, address(usdc), 600_000_000);

        // Alice calling withdrawAll receives ONLY 150 USDC, leaving Bob's full 150 USDC intact!
        vm.prank(alice);
        uint256 paidAlice = sub.withdrawAll(alice, address(usdc));
        _eq(paidAlice, 150_000_000, "alice gets realized 150 USDC only");
        _eq(usdc.balanceOf(address(sub)), 150_000_000, "bob's 150 USDC remains intact");

        // (b) Gas-burning upstream on token0 cannot block disconnect or starve token1 checkpoint
        GasBurningMockUpstream burner = new GasBurningMockUpstream(address(usdc));
        FtdpAdminSplitter sub2 = new FtdpAdminSplitter(false, "FTDPDataUnion");
        sub2.init(owner, tokens, address(burner), 0);
        vm.prank(owner);
        sub2.setSharesMulti(hs);
        token2.mint(address(sub2), 100_000_000);
        sub2.saveRPS{gas: 1_000_000}();
        _eq(sub2.availableAllotment(alice, address(token2)), 50_000_000, "token2 still checkpointed despite burner");
        vm.prank(owner);
        sub2.setUpstreamSplitter{gas: 1_000_000}(address(0));
        _eqAddr(address(sub2.upstreamSplitter()), address(0), "disconnect succeeds despite burner");

        // (c) setMinter(nonZero) reverts UseProposeMinter while setMinter(address(0)) renounces
        FtdpShareToken share = new FtdpShareToken(false);
        share.init(address(sub), "Share", "SH", 0, alice, owner);
        vm.prank(owner);
        vm.expectRevert(FtdpShareToken.UseProposeMinter.selector);
        share.setMinter(bob);
        vm.prank(owner);
        share.setMinter(address(0));
        _eqAddr(share.minter(), address(0), "renounced minter");

        VotesSplitterShare vshare = new VotesSplitterShare(false);
        vshare.init(address(sub), "VShare", "VS", 0, alice, owner);
        vm.prank(owner);
        vm.expectRevert(VotesSplitterShare.UseProposeMinter.selector);
        vshare.setMinter(bob);
        vm.prank(owner);
        vshare.setMinter(address(0));
        _eqAddr(vshare.minter(), address(0), "renounced votes minter");
    }
}

contract RevertingMockUpstream {
    uint256 public fakePending;

    constructor(uint256 fakePending_) {
        fakePending = fakePending_;
    }

    function availableAllotment(address, address) external view returns (uint256) {
        return fakePending;
    }

    function withdrawAll(address, address) external pure returns (uint256) {
        revert("upstream broken");
    }
}

contract UnderTransferringMockUpstream {
    address public token;
    uint256 public fakePending;
    uint256 public deliverAmount;
    bool public delivered;

    constructor(address token_, uint256 fakePending_, uint256 deliverAmount_) {
        token = token_;
        fakePending = fakePending_;
        deliverAmount = deliverAmount_;
    }

    function setFakePending(uint256 fakePending_) external {
        fakePending = fakePending_;
    }

    function availableAllotment(address, address t) external view returns (uint256) {
        return t == token ? fakePending : 0;
    }

    function withdrawAll(address to, address t) external returns (uint256) {
        if (t == token && !delivered) {
            delivered = true;
            MockERC20(token).mint(to, deliverAmount);
            return deliverAmount;
        }
        return 0;
    }
}

contract GasBurningMockUpstream {
    address public badToken;

    constructor(address badToken_) {
        badToken = badToken_;
    }

    function availableAllotment(address, address t) external view returns (uint256) {
        return t == badToken ? 1 : 0;
    }

    function withdrawAll(address, address t) external view returns (uint256) {
        if (t == badToken) {
            while (true) {}
        }
        return 0;
    }
}

library FtdpBaseErrorsSelector {
    bytes4 internal constant AlreadyInitialized = bytes4(keccak256("AlreadyInitialized()"));
    bytes4 internal constant InvalidSignature = bytes4(keccak256("InvalidSignature()"));
    bytes4 internal constant NotPendingAdmin = bytes4(keccak256("NotPendingAdmin()"));
}
