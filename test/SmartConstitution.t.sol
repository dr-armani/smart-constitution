// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {Test} from "forge-std/Test.sol";
import "../src/SmartConstitution.sol";

/// @dev Registering 1,000,000 voters is impractical in a test, so the referendum tests set the count directly.
contract SmartConstitutionHarness is SmartConstitution {
    constructor(
        address[3] memory _agents,
        string memory _text
    ) SmartConstitution(_agents, _text) {}

    function setReferendumVoterCount(uint32 count) external {
        referendumVoterCount = count;
    }
}

abstract contract BaseTest is Test {
    uint256 constant N_VOTERS = 1200;
    uint256 constant N_CANDIDATES = 200;
    string constant INTERIM = "Interim Constitution";

    SmartConstitutionHarness sc;
    address[3] agents = [address(0xA1), address(0xA2), address(0xA3)];

    function setUp() public virtual {
        vm.warp(1_800_000_000);
        sc = new SmartConstitutionHarness(agents, INTERIM);
    }

    function voter(uint256 k) internal pure returns (address) {
        return address(uint160(0x100000 + k));
    }

    function candidate(uint256 k) internal pure returns (address) {
        return address(uint160(0x200000 + k));
    }

    /// @dev Voters 10b..10b+9. Two voters (one per gender) for each month from 1957 to 2006.
    function voterBatch(
        uint256 b
    )
        internal
        pure
        returns (
            address[10] memory addrs,
            Formation.Demographic[10] memory demos
        )
    {
        for (uint256 i = 0; i < 10; i++) {
            uint256 k = b * 10 + i;
            addrs[i] = voter(k);
            demos[i] = Formation.Demographic({
                birthYear: uint16(1957 + k / 24),
                birthMonth: uint8(((k / 2) % 12) + 1),
                gender: k % 2 == 1
            });
        }
    }

    function addVoterBatch(address agent, uint256 b) internal {
        (
            address[10] memory addrs,
            Formation.Demographic[10] memory demos
        ) = voterBatch(b);
        vm.prank(agent);
        sc.addVoter(addrs, demos);
    }

    function addAllVoters(address agent) internal {
        for (uint256 b = 0; b < N_VOTERS / 10; b++) addVoterBatch(agent, b);
    }

    function registerCandidate(address who) internal {
        vm.deal(who, 1 ether);
        vm.prank(who);
        sc.registerAsCandidate{value: 0.001 ether}("Name", "Bio", "https://x");
    }

    function registerCandidates(uint256 n) internal {
        for (uint256 k = 0; k < n; k++) registerCandidate(candidate(k));
    }

    function fillRegistration() internal {
        registerCandidates(N_CANDIDATES);
        addAllVoters(agents[0]);
        addAllVoters(agents[1]);
    }

    function vote(uint256 voterId, uint256 from, uint256 to) internal {
        uint256[] memory ids = new uint256[](to - from);
        for (uint256 i = 0; i < ids.length; i++) ids[i] = from + i;
        vm.prank(voter(voterId));
        sc.voteCandidates(ids);
    }

    /// @dev Elects candidates 0..99, ranked by index (candidate 0 gets the most votes).
    function electMembers() internal {
        fillRegistration();
        vm.warp(sc.electionEnd() - 1 hours);
        for (uint256 v = 0; v < 100; v++) vote(v, 0, v + 1);
        vm.warp(sc.electionEnd() + 1);
        sc.getElectionResults();
    }

    function memberID(address who) internal view returns (uint8 id) {
        (, , , , , id, , , ) = sc.candidateInfo(who);
    }

    function activeProposal(address who) internal view returns (uint256 id) {
        (, , , , , , , id, ) = sc.candidateInfo(who);
    }

    function assertPhase(Phase expected) internal {
        assertEq(uint256(sc.getCurrentPhase()), uint256(expected));
    }
}

contract FormationTest is BaseTest {
    function test_ContractFitsSizeLimit() public {
        SmartConstitution deployed = new SmartConstitution(agents, INTERIM);
        assertLe(address(deployed).code.length, 24_576);
    }

    function test_NeutralRegistrarsAreAuthorized() public {
        for (uint256 i = 0; i < 3; i++) assertTrue(sc.isAgent(agents[i]));
        addVoterBatch(agents[0], 0);
        assertEq(sc.voteTime(voter(0)), 1);
    }

    function test_OnlyRegistrarsAddVoters() public {
        (
            address[10] memory addrs,
            Formation.Demographic[10] memory demos
        ) = voterBatch(0);
        vm.expectRevert("Not an agent");
        sc.addVoter(addrs, demos);
    }

    function test_RegistrarCannotBeCandidate() public {
        vm.deal(agents[0], 1 ether);
        vm.prank(agents[0]);
        vm.expectRevert("Registrars cannot be candidates");
        sc.registerAsCandidate{value: 0.001 ether}("Name", "Bio", "https://x");
    }

    function test_VoterCountedOnceAfterSecondRegistrar() public {
        addVoterBatch(agents[0], 0);
        assertEq(sc.addedVoterCount(), 0);
        addVoterBatch(agents[1], 0);
        assertEq(sc.addedVoterCount(), 10);
        addVoterBatch(agents[2], 0);
        assertEq(sc.addedVoterCount(), 10);
    }

    function test_AllTwelveHundredVotersCanBeVerified() public {
        fillRegistration();
        assertEq(sc.addedVoterCount(), N_VOTERS);
        for (uint256 k = 0; k < N_VOTERS; k++) {
            assertEq(sc.voteTime(voter(k)), 2);
        }
    }

    function test_OneRegistrarCannotVerifyAnAddressAlone() public {
        addVoterBatch(agents[0], 0);
        (address[10] memory addrs, ) = voterBatch(0);
        (, Formation.Demographic[10] memory otherDemos) = voterBatch(1);
        vm.prank(agents[0]);
        vm.expectRevert("Already registered this address");
        sc.addVoter(addrs, otherDemos);
    }

    function test_RegistrarCannotReuseDemographic() public {
        addVoterBatch(agents[0], 0);
        (, Formation.Demographic[10] memory demos) = voterBatch(0);
        (address[10] memory otherAddrs, ) = voterBatch(1);
        vm.prank(agents[0]);
        vm.expectRevert("Already Verified this Voter");
        sc.addVoter(otherAddrs, demos);
    }

    function test_PhaseTimeline() public {
        fillRegistration();
        uint256 start = sc.startTime();
        assertPhase(Phase.Registration);

        vm.warp(start + 4 weeks - 1);
        assertPhase(Phase.Registration);
        vm.warp(start + 4 weeks);
        assertPhase(Phase.Campaigning);
        vm.warp(start + 6 weeks - 1);
        assertPhase(Phase.Campaigning);

        // The election lasts 24 hours
        vm.warp(start + 6 weeks);
        assertPhase(Phase.Election);
        vm.warp(start + 6 weeks + 1 days - 1);
        assertPhase(Phase.Election);
        vm.warp(start + 6 weeks + 1 days);
        assertPhase(Phase.Governance);
    }

    function test_RegistrationExtendsUntilThresholdsAreMet() public {
        registerCandidates(N_CANDIDATES);
        addAllVoters(agents[0]);

        vm.warp(sc.startTime() + 10 weeks);
        assertPhase(Phase.Registration);
        addAllVoters(agents[1]);

        assertPhase(Phase.Campaigning);
        vm.warp(vm.getBlockTimestamp() + 14 days);
        assertPhase(Phase.Election);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        assertPhase(Phase.Governance);
    }

    function test_NoResultsWhileRegistrationIsExtended() public {
        registerCandidates(N_CANDIDATES);
        vm.warp(sc.startTime() + 10 weeks);
        vm.expectRevert("Call after election");
        sc.getElectionResults();
    }

    function test_VoterVotesOnce() public {
        fillRegistration();
        vm.warp(sc.electionEnd() - 1 hours);
        vote(0, 0, 3);
        uint256[] memory ids = new uint256[](1);
        vm.prank(voter(0));
        vm.expectRevert("Already voted (>1) or not registered (<2)");
        sc.voteCandidates(ids);
    }

    function test_SingleRegistrationCannotVote() public {
        fillRegistration();
        address extra = address(0xBEEF);
        vm.warp(sc.electionEnd() - 1 hours);
        vm.prank(extra);
        vm.expectRevert("Already voted (>1) or not registered (<2)");
        sc.voteCandidates(new uint256[](0));
    }

    function test_TopHundredElectedAndTiesFollowRegistrationOrder() public {
        fillRegistration();
        vm.warp(sc.electionEnd() - 1 hours);
        vote(0, 150, 200); // Candidates 150-199: 2 votes
        vote(1, 150, 200);
        vote(2, 0, 150); // Candidates 0-149: 1 vote
        vm.warp(sc.electionEnd());
        sc.getElectionResults();

        for (uint256 k = 0; k < 50; k++) {
            assertEq(memberID(candidate(150 + k)), k + 1);
            assertEq(memberID(candidate(k)), 51 + k);
            assertEq(memberID(candidate(50 + k)), 0);
            // Losing candidates keep their registration order
            assertEq(sc.candidateList(100 + k), candidate(50 + k));
        }
        assertEq(sc.leaderAddress(), candidate(150));
    }

    /// @dev Worst case for the tally: votes ascend with registration order.
    function test_TallyFitsInOneTransaction() public {
        fillRegistration();
        vm.warp(sc.electionEnd() - 1 hours);
        for (uint256 v = 0; v < N_CANDIDATES; v++) vote(v, v, N_CANDIDATES);
        vm.warp(sc.electionEnd());
        vm.cool(address(sc));
        uint256 gasBefore = gasleft();
        sc.getElectionResults();
        assertLt(gasBefore - gasleft(), 16_777_216); // EIP-7825 transaction gas cap
        assertEq(memberID(candidate(N_CANDIDATES - 1)), 1);
        assertEq(memberID(candidate(100)), 100);
        assertEq(memberID(candidate(99)), 0);
    }

    function test_LeadershipRotatesThroughEveryMemberOnce() public {
        electMembers();
        assertEq(sc.leaderAddress(), candidate(0));

        vm.expectRevert("Current leader's term not finished");
        sc.changeLeader();

        for (uint256 k = 1; k < 100; k++) {
            vm.warp(vm.getBlockTimestamp() + 2 weeks);
            sc.changeLeader();
            assertEq(sc.leaderAddress(), candidate(k));
            assertEq(sc.LeaderId(), k + 1);
        }

        vm.warp(vm.getBlockTimestamp() + 2 weeks);
        vm.expectRevert("Every member has led");
        sc.changeLeader();
    }
}

contract GovernanceTest is BaseTest {
    Payment[] noPayments;

    function setUp() public override {
        super.setUp();
        electMembers();
    }

    function propose(
        address who,
        Payment[] memory payments
    ) internal returns (uint256) {
        vm.prank(who);
        return sc.proposeProposal("Provisions", payments);
    }

    function approve(uint256 id, uint256 from, uint256 to) internal {
        for (uint256 k = from; k < to; k++) {
            vm.prank(candidate(k));
            sc.voteForProposal(id);
        }
    }

    function test_PaymentExecutesAtSixtyVotes() public {
        vm.deal(address(sc), 10 ether);
        address recipient = address(0xCAFE);
        Payment[] memory payments = new Payment[](1);
        payments[0] = Payment(3 ether, recipient, "Services");

        uint256 id = propose(candidate(0), payments);
        assertEq(id, 1);
        approve(id, 0, 59);
        assertEq(recipient.balance, 0);
        approve(id, 59, 60);
        assertEq(recipient.balance, 3 ether);
        approve(id, 60, 61);
        assertEq(recipient.balance, 3 ether); // Paid once
        assertEq(activeProposal(candidate(0)), 0);
    }

    function test_OneActiveProposalPerMember() public {
        uint256 id = propose(candidate(0), noPayments);
        vm.prank(candidate(0));
        vm.expectRevert("Has an active proposal");
        sc.proposeProposal("Second", noPayments);

        vm.prank(candidate(0));
        sc.withdrawProposal(id);
        assertEq(propose(candidate(0), noPayments), id + 1);
    }

    function test_ProposalIdsBeyond256() public {
        for (uint256 id = 1; id <= 300; id++) {
            assertEq(propose(candidate(0), noPayments), id);
            assertEq(activeProposal(candidate(0)), id);
            vm.prank(candidate(0));
            sc.withdrawProposal(id);
        }
        // The Interim Constitution is proposal 0 and must stay untouched
        (address proposer, string memory provisions, , , ) = sc.proposals(0);
        assertEq(proposer, address(this));
        assertEq(provisions, INTERIM);
    }

    function test_NonMembersCannotProposeOrVote() public {
        vm.prank(candidate(150));
        vm.expectRevert("Only members can propose proposals");
        sc.proposeProposal("Provisions", noPayments);

        uint256 id = propose(candidate(0), noPayments);
        vm.prank(candidate(150));
        vm.expectRevert("Only members can vote");
        sc.voteForProposal(id);
    }
}

contract FinanceTest is BaseTest {
    function setUp() public override {
        super.setUp();
        electMembers();
    }

    /// @dev Compares the on-chain rate with a median recomputed from scratch after every vote.
    function test_CurrentRateIsMedianVote() public {
        uint256[] memory rates = new uint256[](100);
        for (uint256 i = 0; i < 300; i++) {
            uint256 m = i < 100 ? i : uint256(keccak256(abi.encode("m", i))) % 100;
            uint256 rate = uint256(keccak256(abi.encode("r", i))) % 5001;
            if (i % 17 == 0) rate = 0;
            rates[m] = rate;
            vm.prank(candidate(m));
            sc.proposeRate(rate);
            assertEq(sc.currentRate(), vm.sort(rates)[50]);
        }
    }
}

contract ReferendumTest is BaseTest {
    address constant REG_1 = address(0xB1);
    address constant REG_2 = address(0xB2);

    function setUp() public override {
        super.setUp();
        electMembers();
        for (uint256 k = 0; k < 10; k++) {
            vm.startPrank(candidate(k));
            sc.approveRegistrar(REG_1, 1);
            sc.approveRegistrar(REG_2, 1);
            vm.stopPrank();
        }
    }

    function citizen(uint256 k) internal pure returns (address) {
        return address(uint160(0x300000 + k));
    }

    function draftOf(
        string memory description
    ) internal pure returns (Referendum.ConstitutionDraft memory draft) {
        draft.description = description;
        draft.constitutionText = "Article 1.";
        draft.implementationCode = "contract C {}";
        draft.submitterIdentities = new string[](1);
        draft.submitterIdentities[0] = "Author";
        // As documented for the frontend
        draft.hashedOffChain = keccak256(
            abi.encode(
                draft.description,
                draft.constitutionText,
                draft.implementationCode
            )
        );
    }

    function submitDrafts(uint256 n) internal {
        for (uint256 k = 0; k < n; k++) {
            vm.prank(candidate(k));
            sc.submitDraft(draftOf("Draft"));
        }
    }

    function registerCitizens(address registrar, uint256 hashSeed) internal {
        address[10] memory addrs;
        bytes32[10] memory hashes;
        for (uint256 i = 0; i < 10; i++) {
            addrs[i] = citizen(i);
            hashes[i] = keccak256(abi.encode(hashSeed, i));
        }
        vm.prank(registrar);
        sc.registerVoterBatch(addrs, hashes);
    }

    function openReferendum() internal {
        submitDrafts(10);
        registerCitizens(REG_1, 0);
        registerCitizens(REG_2, 0);
        sc.setReferendumVoterCount(sc.MIN_VOTERS());
        vm.warp(sc.electionEnd() + sc.GOV_LENGTH() + 1);
        sc.startReferendum();
    }

    function voteDraft(uint256 citizenId, uint256 draftId) internal {
        uint256[] memory ids = new uint256[](1);
        ids[0] = draftId;
        vm.prank(citizen(citizenId));
        sc.voteInReferendum(ids);
    }

    function test_FirstSubmitterCannotSubmitTwice() public {
        submitDrafts(1);
        vm.prank(candidate(0));
        vm.expectRevert("Already submitted");
        sc.submitDraft(draftOf("Again"));
    }

    function test_DraftIsStoredWithSubmissionTime() public {
        submitDrafts(1);
        (string memory description, , , , , uint256 submittedAt, ) = sc
            .constitutionDrafts(1);
        assertEq(description, "Draft");
        assertEq(submittedAt, vm.getBlockTimestamp());
    }

    function test_WrongDraftHashRejected() public {
        Referendum.ConstitutionDraft memory draft = draftOf("Draft");
        draft.constitutionText = "Tampered";
        vm.prank(candidate(0));
        vm.expectRevert("Incorrect Hash!");
        sc.submitDraft(draft);
    }

    function test_CitizenCountedOnceAfterSecondRegistrar() public {
        registerCitizens(REG_1, 0);
        assertEq(sc.referendumVoterCount(), 0);
        registerCitizens(REG_2, 0);
        assertEq(sc.referendumVoterCount(), 10);
    }

    function test_OneRegistrarCannotVerifyACitizenAlone() public {
        registerCitizens(REG_1, 0);
        address[10] memory addrs;
        bytes32[10] memory hashes;
        for (uint256 i = 0; i < 10; i++) {
            addrs[i] = citizen(i);
            hashes[i] = keccak256(abi.encode(uint256(1), i));
        }
        vm.prank(REG_1);
        vm.expectRevert("Same Registrar");
        sc.registerVoterBatch(addrs, hashes);
    }

    function test_FirstDraftCanWin() public {
        openReferendum();
        assertPhase(Phase.Referendum);
        voteDraft(0, 1);
        voteDraft(1, 1);
        voteDraft(2, 5);
        vm.warp(vm.getBlockTimestamp() + 1 days + 1);
        (uint256 winner, ) = sc.getReferendumResults();
        assertEq(winner, 1);
        assertEq(sc.ratifiedConstitutionId(), 1);
        assertPhase(Phase.Ratification);
    }

    function test_ReferendumCannotBeExtendedOrReopened() public {
        openReferendum();
        vm.expectRevert("Referendum already started");
        sc.startReferendum();
        vm.warp(vm.getBlockTimestamp() + 2 days);
        vm.expectRevert("Referendum already started");
        sc.startReferendum();
    }

    function test_CitizenVotesOnceAndOnlyForRealDrafts() public {
        openReferendum();
        uint256[] memory ids = new uint256[](1);
        vm.prank(citizen(0));
        vm.expectRevert("Invalid draft");
        sc.voteInReferendum(ids); // Index 0 is reserved

        voteDraft(0, 1);
        ids[0] = 2;
        vm.prank(citizen(0));
        vm.expectRevert("Voted or Not registered");
        sc.voteInReferendum(ids);
    }

    function test_NothingRatifiedWithoutVotes() public {
        openReferendum();
        vm.warp(vm.getBlockTimestamp() + 2 days);
        vm.expectRevert("No votes cast");
        sc.getReferendumResults();
    }
}
