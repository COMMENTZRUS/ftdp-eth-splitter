import { expect } from "chai";
import { ethers } from "hardhat";
import { parseEther, parseUnits, ZeroAddress } from "ethers";

describe("@ftdp/eth-splitter Hardhat Suite (Clean-Room MIT v2.0.0)", function () {
  it("FtdpAdminSplitter: multi-token 1e30 RPS, activeShareholders, zero-share holding, sweep & releaseUnallocated", async function () {
    const [owner, admin, alice, bob, treasury] = await ethers.getSigners();
    const MockERC20 = await ethers.getContractFactory("MockERC20");
    const usdc = await MockERC20.deploy("USD Coin", "USDC", 6);
    const usdcAddr = await usdc.getAddress();

    const Splitter = await ethers.getContractFactory("FtdpAdminSplitter");
    const splitter = await Splitter.deploy(false, "FTDPDataUnion");
    await splitter.init(admin.address, [ZeroAddress, usdcAddr], ZeroAddress, 0);

    await usdc.mint(await splitter.getAddress(), parseUnits("1000", 6));
    await splitter.connect(admin).setSharesMulti([
      { shareholder: alice.address, shares: 750 },
      { shareholder: bob.address, shares: 250 },
    ]);

    expect(await splitter.activeShareholders()).to.equal(2n);
    expect(await splitter.availableAllotment(alice.address, usdcAddr)).to.equal(0n);
    await expect(splitter.connect(alice)["releaseUnallocated()"]()).to.be.revertedWithCustomError(splitter, "NotOwner");

    await splitter.connect(admin).sweepUnallocated(usdcAddr, treasury.address, parseUnits("200", 6));
    expect(await usdc.balanceOf(treasury.address)).to.equal(parseUnits("200", 6));

    await splitter.connect(admin)["releaseUnallocated(address)"](usdcAddr);
    expect(await splitter.availableAllotment(alice.address, usdcAddr)).to.equal(parseUnits("600", 6));
    expect(await splitter.availableAllotment(bob.address, usdcAddr)).to.equal(parseUnits("200", 6));

    await splitter.connect(alice).withdrawAll(alice.address, usdcAddr);
    await splitter.connect(bob).withdrawAll(bob.address, usdcAddr);
    expect(await usdc.balanceOf(alice.address)).to.equal(parseUnits("600", 6));
    expect(await usdc.balanceOf(bob.address)).to.equal(parseUnits("200", 6));
  });

  it("FtdpAdminSplitter: configurable EIP-712 domain + setSharesMultiMeta & setBeneficiaryMeta", async function () {
    const [, admin, alice, bob, relayer, coldWallet] = await ethers.getSigners();
    const MockERC20 = await ethers.getContractFactory("MockERC20");
    const usdc = await MockERC20.deploy("USD Coin", "USDC", 6);
    const usdcAddr = await usdc.getAddress();

    const Splitter = await ethers.getContractFactory("FtdpAdminSplitter");
    const splitter = await Splitter.deploy(false, "CommentProtocolPrizePool");
    await splitter.init(admin.address, [usdcAddr], ZeroAddress, 0);
    const splitterAddr = await splitter.getAddress();

    const net = await ethers.provider.getNetwork();
    const block = await ethers.provider.getBlock("latest");
    const deadline = BigInt((block?.timestamp || 0) + 3600);
    const updates = [
      { shareholder: alice.address, shares: 700n },
      { shareholder: bob.address, shares: 300n },
    ];
    const domain = {
      name: "CommentProtocolPrizePool",
      version: "1",
      chainId: net.chainId,
      verifyingContract: splitterAddr,
    };
    const sigHex = await admin.signTypedData(
      domain,
      {
        HolderAndShares: [
          { name: "shareholder", type: "address" },
          { name: "shares", type: "uint256" },
        ],
        SetSharesMulti: [
          { name: "updates", type: "HolderAndShares[]" },
          { name: "nonce", type: "uint256" },
          { name: "deadline", type: "uint256" },
        ],
      },
      { updates, nonce: await splitter.nonces(admin.address), deadline }
    );
    const sig = ethers.Signature.from(sigHex);
    await splitter.connect(relayer).setSharesMultiMeta(updates, deadline, sig.v, sig.r, sig.s);
    expect(await splitter.activeShareholders()).to.equal(2n);

    const benSigHex = await alice.signTypedData(
      domain,
      {
        SetBeneficiary: [
          { name: "user", type: "address" },
          { name: "beneficiary", type: "address" },
          { name: "deadline", type: "uint256" },
          { name: "nonce", type: "uint256" },
        ],
      },
      {
        user: alice.address,
        beneficiary: coldWallet.address,
        deadline,
        nonce: await splitter.nonces(alice.address),
      }
    );
    const benSig = ethers.Signature.from(benSigHex);
    await splitter
      .connect(relayer)
      .setBeneficiaryMeta(alice.address, coldWallet.address, deadline, benSig.v, benSig.r, benSig.s);

    await usdc.mint(splitterAddr, parseUnits("100", 6));
    await splitter.connect(relayer).withdrawAll(alice.address, usdcAddr);
    expect(await usdc.balanceOf(coldWallet.address)).to.equal(parseUnits("70", 6));
  });

  it("FtdpERC20Splitter + VotesSplitterShare + FtdpSplitterFactory: CREATE2, governance votes, 2-step admin & recoverNonSplitToken", async function () {
    const [owner, admin, alice, bob, nextAdmin] = await ethers.getSigners();
    const MockERC20 = await ethers.getContractFactory("MockERC20");
    const usdc = await MockERC20.deploy("USD Coin", "USDC", 6);
    const bonus = await MockERC20.deploy("Bonus", "BON", 18);
    const usdcAddr = await usdc.getAddress();
    const bonusAddr = await bonus.getAddress();

    const AdminImpl = await ethers.getContractFactory("FtdpAdminSplitter");
    const ErcImpl = await ethers.getContractFactory("FtdpERC20Splitter");
    const Factory = await ethers.getContractFactory("FtdpSplitterFactory");
    const Votes = await ethers.getContractFactory("VotesSplitterShare");

    const adminImpl = await AdminImpl.deploy(true, "FTDPDataUnion");
    const ercImpl = await ErcImpl.deploy(true, "FTDPDataUnion");
    const factory = await Factory.deploy(await adminImpl.getAddress(), await ercImpl.getAddress());

    const salt = ethers.keccak256(ethers.toUtf8Bytes("erc20-votes-test"));
    const predicted = await factory.predictERC20SplitterAddress(owner.address, salt);
    expect(await factory.predictERC20SplitterAddress(alice.address, salt)).to.not.equal(predicted);
    const share = await Votes.deploy(false);
    await share.init(predicted, "Union Votes Share", "UVS", 0, alice.address, admin.address);
    await factory.deployERC20Splitter(salt, admin.address, await share.getAddress(), [usdcAddr], ZeroAddress, 0);

    const splitter = await ethers.getContractAt("FtdpERC20Splitter", predicted);
    await usdc.mint(predicted, parseUnits("400", 6));
    await bonus.mint(predicted, parseEther("25"));

    await share.connect(admin).mint(alice.address, parseEther("100"));
    await share.connect(admin).mint(bob.address, parseEther("100"));
    await share.connect(alice).delegate(alice.address);
    expect(await share.getVotes(alice.address)).to.equal(parseEther("100"));

    await expect(splitter.connect(alice)["releaseUnallocated()"]()).to.be.revertedWithCustomError(splitter, "NotAdmin");
    await splitter.connect(admin)["releaseUnallocated()"]();
    expect(await splitter.availableAllotment(alice.address, usdcAddr)).to.equal(parseUnits("200", 6));
    expect(await splitter.availableAllotment(bob.address, usdcAddr)).to.equal(parseUnits("200", 6));

    await expect(
      splitter.connect(alice).recoverNonSplitToken(bonusAddr, alice.address, parseEther("25"))
    ).to.be.revertedWithCustomError(splitter, "NotAdmin");
    await splitter.connect(admin).recoverNonSplitToken(bonusAddr, admin.address, parseEther("25"));
    expect(await bonus.balanceOf(admin.address)).to.equal(parseEther("25"));

    await splitter.connect(admin).transferAdmin(nextAdmin.address);
    expect(await splitter.admin()).to.equal(admin.address);
    await splitter.connect(nextAdmin).acceptAdmin();
    expect(await splitter.admin()).to.equal(nextAdmin.address);
  });

  it("H-1/H-2/M-2/L-12/L-13/L-14: upstream cycle/disconnect, scoped CREATE2, short EIP-712, bytes meta-tx, 2-step minter, factory init guard", async function () {
    const [owner, admin, alice, bob, relayer, nextMinter] = await ethers.getSigners();
    const MockERC20 = await ethers.getContractFactory("MockERC20");
    const usdc = await MockERC20.deploy("USD Coin", "USDC", 6);
    const usdcAddr = await usdc.getAddress();

    const AdminSplitter = await ethers.getContractFactory("FtdpAdminSplitter");
    await expect(
      AdminSplitter.deploy(false, "ThisEip712DomainNameIsDefinitelyTooLongForShortStrings")
    ).to.be.revertedWithCustomError(AdminSplitter, "ShortStringTooLong");

    const badImpl = await AdminSplitter.deploy(false, "FTDPDataUnion");
    const goodAdminImpl = await AdminSplitter.deploy(true, "FTDPDataUnion");
    const ErcImpl = await ethers.getContractFactory("FtdpERC20Splitter");
    const goodErcImpl = await ErcImpl.deploy(true, "FTDPDataUnion");
    const Factory = await ethers.getContractFactory("FtdpSplitterFactory");
    await expect(
      Factory.deploy(await badImpl.getAddress(), await goodErcImpl.getAddress())
    ).to.be.revertedWithCustomError(Factory, "UninitializedImplementation");

    const factory = await Factory.deploy(await goodAdminImpl.getAddress(), await goodErcImpl.getAddress());
    const salt = ethers.keccak256(ethers.toUtf8Bytes("scoped-hh"));
    expect(await factory.predictAdminSplitterAddress(owner.address, salt)).to.not.equal(
      await factory.predictAdminSplitterAddress(alice.address, salt)
    );

    const a = await AdminSplitter.deploy(false, "FTDPDataUnion");
    await a.init(admin.address, [usdcAddr], ZeroAddress, 0);
    const b = await AdminSplitter.deploy(false, "FTDPDataUnion");
    await b.init(admin.address, [usdcAddr], await a.getAddress(), 0);
    await expect(a.connect(admin).setUpstreamSplitter(alice.address)).to.be.revertedWithCustomError(a, "InvalidUpstream");
    await expect(a.connect(admin).setUpstreamSplitter(await b.getAddress())).to.be.revertedWithCustomError(a, "InvalidUpstream");
    await b.connect(admin).setUpstreamSplitter(ZeroAddress);
    expect(await b.upstreamSplitter()).to.equal(ZeroAddress);

    await a.connect(admin).setShares(alice.address, 100);
    await usdc.mint(await a.getAddress(), parseUnits("50", 6));
    await a.connect(bob).saveRPSForToken(usdcAddr);
    expect(await a.availableAllotment(alice.address, usdcAddr)).to.equal(parseUnits("50", 6));

    // setBeneficiaryMetaBytes
    const net = await ethers.provider.getNetwork();
    const block = await ethers.provider.getBlock("latest");
    const deadline = BigInt((block?.timestamp || 0) + 3600);
    const benSig = await alice.signTypedData(
      { name: "FTDPDataUnion", version: "1", chainId: net.chainId, verifyingContract: await a.getAddress() },
      {
        SetBeneficiary: [
          { name: "user", type: "address" },
          { name: "beneficiary", type: "address" },
          { name: "deadline", type: "uint256" },
          { name: "nonce", type: "uint256" },
        ],
      },
      { user: alice.address, beneficiary: bob.address, deadline, nonce: await a.nonces(alice.address) }
    );
    await a.connect(relayer).setBeneficiaryMetaBytes(alice.address, bob.address, deadline, benSig);
    expect(await a.beneficiaryOf(alice.address)).to.equal(bob.address);

    // 2-step minter (setMinter(nonZero) rejected; only address(0) renouncement allowed)
    const Share = await ethers.getContractFactory("VotesSplitterShare");
    const share = await Share.deploy(false);
    await share.init(await a.getAddress(), "Vote", "VT", 0, alice.address, admin.address);
    await expect(share.connect(admin).setMinter(nextMinter.address)).to.be.revertedWithCustomError(
      share,
      "UseProposeMinter"
    );
    await share.connect(admin).proposeMinter(nextMinter.address);
    await expect(share.connect(alice).acceptMinter()).to.be.revertedWithCustomError(share, "NotPendingMinter");
    await share.connect(nextMinter).acceptMinter();
    expect(await share.minter()).to.equal(nextMinter.address);
    await share.connect(nextMinter).setMinter(ZeroAddress);
    expect(await share.minter()).to.equal(ZeroAddress);
  });
});
