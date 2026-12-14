import { expect } from "chai";
import { ethers } from "hardhat";
import { parseEther, parseUnits, ZeroAddress } from "ethers";

describe("@ftdp/eth-splitter Hardhat Suite", function () {
  it("AdminControlledSplitter: multi-token 1e27 RPS + zero-share holding & releaseUnallocated", async function () {
    const [owner, admin, alice, bob] = await ethers.getSigners();
    const MockERC20 = await ethers.getContractFactory("MockERC20");
    const usdc = await MockERC20.deploy("USD Coin", "USDC", 6);
    const usdcAddr = await usdc.getAddress();

    const Splitter = await ethers.getContractFactory("AdminControlledSplitter");
    const splitter = await Splitter.deploy(ZeroAddress);
    await splitter.init(admin.address, [ZeroAddress, usdcAddr], ZeroAddress, 0);

    await usdc.mint(await splitter.getAddress(), parseUnits("1000", 6));
    await splitter.connect(admin).setSharesMulti([
      { shareholder: alice.address, shares: 750 },
      { shareholder: bob.address, shares: 250 },
    ]);

    expect(await splitter.availableAllotment(alice.address, usdcAddr)).to.equal(0n);
    await expect(splitter.connect(alice).releaseUnallocated()).to.be.revertedWithCustomError(splitter, "NotOwner");
    await splitter.connect(admin).releaseUnallocated();

    expect(await splitter.availableAllotment(alice.address, usdcAddr)).to.equal(parseUnits("750", 6));
    expect(await splitter.availableAllotment(bob.address, usdcAddr)).to.equal(parseUnits("250", 6));

    await splitter.connect(alice).withdrawAll(alice.address, usdcAddr);
    await splitter.connect(bob).withdrawAll(bob.address, usdcAddr);
    expect(await usdc.balanceOf(alice.address)).to.equal(parseUnits("750", 6));
    expect(await usdc.balanceOf(bob.address)).to.equal(parseUnits("250", 6));
  });

  it("ERC20SharesSplitter: initWithAdmin enables releaseUnallocated & recoverFrozenTokens", async function () {
    const [owner, admin, alice, bob] = await ethers.getSigners();
    const MockERC20 = await ethers.getContractFactory("MockERC20");
    const usdc = await MockERC20.deploy("USD Coin", "USDC", 6);
    const bonus = await MockERC20.deploy("Bonus", "BON", 18);
    const usdcAddr = await usdc.getAddress();
    const bonusAddr = await bonus.getAddress();

    const Splitter = await ethers.getContractFactory("ERC20SharesSplitter");
    const Share = await ethers.getContractFactory("DynamicSplitterShare");
    const splitter = await Splitter.deploy();
    const share = await Share.deploy();

    await splitter.initWithAdmin(await share.getAddress(), admin.address, [usdcAddr], ZeroAddress, 0);
    await share.init(await splitter.getAddress(), "Union Share", "USH", 0, alice.address, admin.address);

    await usdc.mint(await splitter.getAddress(), parseUnits("400", 6));
    await bonus.mint(await splitter.getAddress(), parseEther("25"));

    await share.connect(admin).mint(alice.address, parseEther("100"));
    await share.connect(admin).mint(bob.address, parseEther("100"));

    await expect(splitter.connect(alice).releaseUnallocated()).to.be.revertedWithCustomError(splitter, "NotOwner");
    await splitter.connect(admin).releaseUnallocated();
    expect(await splitter.availableAllotment(alice.address, usdcAddr)).to.equal(parseUnits("200", 6));
    expect(await splitter.availableAllotment(bob.address, usdcAddr)).to.equal(parseUnits("200", 6));

    await expect(
      splitter.connect(alice).recoverFrozenTokens(bonusAddr, alice.address, parseEther("25"))
    ).to.be.revertedWithCustomError(splitter, "NotOwner");
    await splitter.connect(admin).recoverFrozenTokens(bonusAddr, admin.address, parseEther("25"));
    expect(await bonus.balanceOf(admin.address)).to.equal(parseEther("25"));
  });
});
