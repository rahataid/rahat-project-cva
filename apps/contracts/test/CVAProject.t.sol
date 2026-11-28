// SPDX-License-Identifier: LGPL-3.0
pragma solidity 0.8.20;

import {Test} from "forge-std/Test.sol";
import {ERC2771Forwarder} from "@openzeppelin/contracts/metatx/ERC2771Forwarder.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";

import {CVAProject} from "../src/contracts/projects/CVAProject.sol";
import {ICVAProject} from "../src/contracts/projects/ICVAProject.sol";
import {IRahatProject} from "../src/interfaces/IRahatProject.sol";
import {RahatClaim} from "../src/contracts/RahatClaim.sol";
import {RahatToken} from "../src/contracts/RahatToken.sol";

contract NoReturnERC20CVA {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external {
        allowance[msg.sender][spender] = amount;
    }

    function transfer(address to, uint256 amount) external {
        require(balanceOf[msg.sender] >= amount, "insufficient");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
    }

    function transferFrom(address from, address to, uint256 amount) external {
        require(balanceOf[from] >= amount, "insufficient");
        require(allowance[from][msg.sender] >= amount, "allowance");
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
    }
}

contract ReentrantERC20CVA {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    CVAProject public targetProject;
    address public attacker;
    address public victimBen;
    uint256 public attackAmount;
    bool public attackAttempted;
    bool public attackSucceeded;

    function configureAttack(
        CVAProject _project,
        address _attacker,
        address _ben,
        uint256 _amount
    ) external {
        targetProject = _project;
        attacker = _attacker;
        victimBen = _ben;
        attackAmount = _amount;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        if (address(targetProject) != address(0) && !attackAttempted) {
            attackAttempted = true;
            try targetProject.sendBeneficiaryTokenToVendor(victimBen, attacker, attackAmount) {
                attackSucceeded = true;
            } catch {}
        }
        require(balanceOf[msg.sender] >= amount, "insufficient");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        require(balanceOf[from] >= amount, "insufficient");
        require(allowance[from][msg.sender] >= amount, "allowance");
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

contract CVAProjectTest is Test {
    ERC2771Forwarder internal forwarder;
    RahatClaim internal rahatClaim;
    RahatToken internal rahatToken;
    CVAProject internal cvaProject;

    address internal owner = makeAddr("owner");
    address internal donor = makeAddr("donor");
    address internal otpServer = makeAddr("otpServer");
    address internal treasury = makeAddr("treasury");
    address internal attacker = makeAddr("attacker");
    address internal beneficiary1 = makeAddr("beneficiary1");
    address internal beneficiary2 = makeAddr("beneficiary2");
    address internal vendor1 = makeAddr("vendor1");

    event ClaimAdjusted(address indexed beneficiary, int amount);

    function setUp() public {
        vm.startPrank(owner);
        forwarder = new ERC2771Forwarder("RahatForwarder");
        rahatClaim = new RahatClaim();
        rahatToken = new RahatToken("CVA Token", "CVAT", owner, 18);
        cvaProject = new CVAProject(
            "CVA Relief",
            address(rahatToken),
            address(rahatClaim),
            otpServer,
            address(forwarder)
        );
        rahatToken.mint(donor, 10_000 ether);
        vm.stopPrank();
    }

    function _fundProject(uint256 amount) internal {
        vm.prank(donor);
        rahatToken.approve(address(cvaProject), amount);

        vm.prank(owner);
        cvaProject.acceptToken(donor, amount);
    }

    function test_EndToEndCVAFlowDownwardAdjustmentAndWithdraw() public {
        _fundProject(1000);
        assertEq(rahatToken.balanceOf(address(cvaProject)), 1000);
        assertEq(cvaProject.tokenBudget(address(rahatToken)), 1000);
        assertTrue(cvaProject.isDonor(donor));

        vm.startPrank(owner);
        cvaProject.assignClaims(beneficiary1, 600);
        cvaProject.assignClaims(beneficiary2, 400);
        assertEq(cvaProject.totalClaimsAssgined(), 1000);
        vm.stopPrank();

        // Online OTP claim flow via RahatClaim
        vm.prank(vendor1);
        uint256 claimId = cvaProject.requestTokenFromBeneficiary(beneficiary1, 300);

        string memory otp = "948271";
        bytes32 otpHash = rahatClaim.findHash(otp);
        vm.prank(otpServer);
        rahatClaim.addOtpToClaim(claimId, otpHash, block.timestamp + 1 days);

        vm.prank(vendor1);
        cvaProject.processTokenRequest(beneficiary1, otp);
        assertEq(rahatToken.balanceOf(vendor1), 300);
        assertEq(cvaProject.beneficiaryClaims(beneficiary1), 300);

        // Offline OTP server disbursement
        vm.prank(otpServer);
        cvaProject.sendBeneficiaryTokenToVendor(beneficiary2, vendor1, 150);
        assertEq(rahatToken.balanceOf(vendor1), 450);
        assertEq(cvaProject.beneficiaryClaims(beneficiary2), 250);

        // Downward adjustment must NOT revert (previously panicked with 0x11 and double-counted totalClaimsAssgined)
        vm.startPrank(owner);
        vm.expectEmit(true, false, false, true);
        emit ClaimAdjusted(beneficiary1, -100);
        cvaProject.assignClaims(beneficiary1, 200);
        assertEq(cvaProject.beneficiaryClaims(beneficiary1), 200);
        assertEq(cvaProject.totalClaimsAssgined(), 450);

        // Removing beneficiary2 clears their remaining claim (no Panic 0x11)
        cvaProject.removeBeneficiary(beneficiary2);
        assertFalse(cvaProject.isBeneficiary(beneficiary2));
        assertEq(cvaProject.beneficiaryClaims(beneficiary2), 0);
        assertEq(cvaProject.totalClaimsAssgined(), 200);

        // Withdraw only unallocated surplus (550 balance - 200 reserved = 350) AND verify actual ERC20 transfer
        cvaProject.withdrawToken(address(rahatToken), treasury);
        assertEq(rahatToken.balanceOf(treasury), 350);
        assertEq(rahatToken.balanceOf(address(cvaProject)), 200);
        vm.stopPrank();
    }

    function test_RevertUnauthorizedPrivilegedCalls() public {
        _fundProject(500);
        vm.prank(owner);
        cvaProject.assignClaims(beneficiary1, 200);

        vm.startPrank(attacker);
        vm.expectRevert("Only owner can execute this transaction");
        cvaProject.updateOtpServer(attacker);

        vm.expectRevert("Only owner can execute this transaction");
        cvaProject.withdrawToken(address(rahatToken), attacker);

        vm.expectRevert("Only owner can execute this transaction");
        cvaProject.assignClaims(attacker, 200);

        vm.expectRevert("Only owner can execute this transaction");
        cvaProject.addBeneficiary(attacker);

        vm.expectRevert("Only owner can execute this transaction");
        cvaProject.removeBeneficiary(beneficiary1);

        vm.expectRevert("Only owner can execute this transaction");
        cvaProject.acceptToken(donor, 100);

        vm.expectRevert("unauthorized");
        cvaProject.sendBeneficiaryTokenToVendor(beneficiary1, attacker, 50);

        vm.expectRevert("invalid otp-server");
        cvaProject.requestTokenFromBeneficiary(beneficiary1, 50, address(0));
        vm.stopPrank();
    }

    function test_SupportsInterfacesAndSafeERC20NoReturn() public {
        assertTrue(cvaProject.supportsInterface(type(IRahatProject).interfaceId));
        assertTrue(cvaProject.supportsInterface(type(ICVAProject).interfaceId));
        assertTrue(cvaProject.supportsInterface(type(IERC165).interfaceId));

        NoReturnERC20CVA usdtLike = new NoReturnERC20CVA();
        vm.startPrank(owner);
        CVAProject noReturnProject = new CVAProject(
            "USDT Project",
            address(usdtLike),
            address(rahatClaim),
            otpServer,
            address(forwarder)
        );
        usdtLike.mint(donor, 1000);
        vm.stopPrank();

        vm.prank(donor);
        usdtLike.approve(address(noReturnProject), 1000);

        vm.startPrank(owner);
        noReturnProject.acceptToken(donor, 1000);
        noReturnProject.assignClaims(beneficiary1, 400);
        vm.stopPrank();

        vm.prank(otpServer);
        noReturnProject.sendBeneficiaryTokenToVendor(beneficiary1, vendor1, 150);
        assertEq(usdtLike.balanceOf(vendor1), 150);

        // Reserved left = 250, balance = 850 -> surplus = 600 transferred cleanly via SafeERC20
        vm.prank(owner);
        noReturnProject.withdrawToken(address(usdtLike), treasury);
        assertEq(usdtLike.balanceOf(treasury), 600);
        assertEq(usdtLike.balanceOf(address(noReturnProject)), 250);
    }

    function test_ReentrancyBlockedDuringVendorTransfer() public {
        ReentrantERC20CVA malToken = new ReentrantERC20CVA();

        vm.startPrank(owner);
        CVAProject malProject = new CVAProject(
            "Reentrant CVA",
            address(malToken),
            address(rahatClaim),
            otpServer,
            address(forwarder)
        );
        malToken.mint(donor, 500);
        vm.stopPrank();

        vm.prank(donor);
        malToken.approve(address(malProject), 500);

        vm.startPrank(owner);
        malProject.acceptToken(donor, 500);
        malProject.assignClaims(beneficiary1, 200);
        malToken.configureAttack(malProject, attacker, beneficiary1, 200);
        vm.stopPrank();

        vm.prank(otpServer);
        malProject.sendBeneficiaryTokenToVendor(beneficiary1, vendor1, 200);
        assertTrue(malToken.attackAttempted());
        assertFalse(malToken.attackSucceeded());
        assertEq(malToken.balanceOf(vendor1), 200);
        assertEq(malToken.balanceOf(attacker), 0);
        assertEq(malProject.beneficiaryClaims(beneficiary1), 0);
    }

    function testFuzz_AdjustDownRemoveAndWithdrawSurplus(
        uint64 initial1,
        uint64 initial2,
        uint64 reduced1
    ) public {
        vm.assume(initial1 > 1 && initial2 > 0);
        vm.assume(reduced1 > 0 && reduced1 < initial1);

        uint256 total = uint256(initial1) + uint256(initial2);
        vm.prank(owner);
        rahatToken.mint(donor, total);
        _fundProject(total);

        vm.startPrank(owner);
        cvaProject.assignClaims(beneficiary1, initial1);
        cvaProject.assignClaims(beneficiary2, initial2);

        cvaProject.assignClaims(beneficiary1, reduced1);
        cvaProject.removeBeneficiary(beneficiary2);
        assertEq(cvaProject.totalClaimsAssgined(), reduced1);

        uint256 preTreasury = rahatToken.balanceOf(treasury);
        cvaProject.withdrawToken(address(rahatToken), treasury);
        assertEq(rahatToken.balanceOf(treasury) - preTreasury, total - uint256(reduced1));
        assertEq(rahatToken.balanceOf(address(cvaProject)), reduced1);
        vm.stopPrank();
    }

    function testFuzz_UnauthorizedAccessRejected(address caller) public {
        vm.assume(caller != address(0) && caller != owner && caller != otpServer);

        vm.startPrank(caller);
        vm.expectRevert("Only owner can execute this transaction");
        cvaProject.updateOtpServer(caller);

        vm.expectRevert("Only owner can execute this transaction");
        cvaProject.withdrawToken(address(rahatToken), caller);

        vm.expectRevert("Only owner can execute this transaction");
        cvaProject.assignClaims(caller, 10);

        vm.expectRevert("Only owner can execute this transaction");
        cvaProject.removeBeneficiary(beneficiary1);

        vm.expectRevert("Only owner can execute this transaction");
        cvaProject.acceptToken(donor, 10);

        vm.expectRevert("unauthorized");
        cvaProject.sendBeneficiaryTokenToVendor(beneficiary1, caller, 10);
        vm.stopPrank();
    }
}
