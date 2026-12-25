// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {Test} from "forge-std/Test.sol";
import "../src/SmartConstitution.sol";

/// @dev Registering 1,000,000 voters is impractical in a test, so the referendum tests set the count directly.
/// Some election tests also set the vote counts or the number of candidates directly, to cover large elections quickly.
contract SmartConstitutionHarness is SmartConstitution {
    constructor(
        address[3] memory _agents,
        string memory _text
    ) SmartConstitution(_agents, _text) {}

    function setReferendumVoterCount(uint32 count) external {
        referendumVoterCount = count;
    }

    function setVoteCount(address who, uint16 count) external {
        candidateInfo[who].voteCount = count;
    }

    function setCandidateCount(uint256 count) external {
        assembly {
            sstore(candidateList.slot, count)
        }
    }
}

/// @dev Rejects ETH until told otherwise.
contract PickyRecipient {
    bool public accepting;

    function accept() external {
        accepting = true;
    }

    receive() external payable {
        require(accepting, "Rejected");
    }
}

/// @dev On receiving ETH, tries to collect the same payment again and then the next one.
contract ReentrantRecipient {
    SmartConstitution immutable sc;
    uint256 public proposalId;
    bool public samePaidAgain;
    bool public nextPaid;

    constructor(SmartConstitution _sc) {
        sc = _sc;
    }

    function target(uint256 id) external {
        proposalId = id;
    }

    receive() external payable {
        if (sc.paymentMade(proposalId, 1)) return; // Inside the nested payment
        try sc.executePayment(proposalId, 0) {
            samePaidAgain = true;
        } catch {}
        try sc.executePayment(proposalId, 1) {
            nextPaid = true;
        } catch {}
    }
}

abstract contract BaseTest is Test {
    uint256 constant N_VOTERS = 1200;
    uint256 constant N_CANDIDATES = 200;
    uint256 constant TX_GAS_CAP = 16_777_216; // EIP-7825 transaction gas cap
    uint256 constant COUNT_BATCH = 200;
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
        fillRegistration(N_CANDIDATES);
    }

    function fillRegistration(uint256 nCandidates) internal {
        registerCandidates(nCandidates);
        addAllVoters(agents[0]);
        addAllVoters(agents[1]);
    }

    function vote(uint256 voterId, uint256 from, uint256 to) internal {
        uint256[] memory ids = new uint256[](to - from);
        for (uint256 i = 0; i < ids.length; i++) ids[i] = from + i;
        vm.prank(voter(voterId));
        sc.voteCandidates(ids);
    }

    /// @dev Counts all votes, `batch` candidates at a time. Returns the number and highest cost of the transactions.
    function countAllVotes(
        uint256 batch
    ) internal returns (uint256 txs, uint256 maxGas) {
        bool finished;
        while (!finished) {
            vm.cool(address(sc)); // Each batch is a separate transaction, so its storage starts cold
            uint256 gasBefore = gasleft();
            finished = sc.countVotes(batch);
            uint256 used = gasBefore - gasleft();
            if (used > maxGas) maxGas = used;
            txs++;
        }
    }

    /// @dev Elects candidates 0..99, ranked by index (candidate 0 gets the most votes).
    function electMembers() internal {
        fillRegistration();
        vm.warp(sc.electionEnd() - 1 hours);
        for (uint256 v = 0; v < 100; v++) vote(v, 0, v + 1);
        vm.warp(sc.electionEnd() + 1);
        countAllVotes(COUNT_BATCH);
    }

    function voteCount(address who) internal view returns (uint16 count) {
        (, , , , count, , , , ) = sc.candidateInfo(who);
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
        sc.countVotes(COUNT_BATCH);
    }

    function test_VoterApprovesEachCandidateOnce() public {
        fillRegistration();
        vm.warp(sc.electionEnd() - 1 hours);
        vote(0, 0, 3);

        uint256[] memory ids = new uint256[](1);
        for (uint256 k = 0; k < 3; k++) {
            ids[0] = k;
            vm.prank(voter(0));
            vm.expectRevert("Repetitive candidate index");
            sc.voteCandidates(ids);
        }

        ids = new uint256[](2);
        (ids[0], ids[1]) = (7, 7);
        vm.prank(voter(0));
        vm.expectRevert("Repetitive candidate index");
        sc.voteCandidates(ids);

        assertEq(voteCount(candidate(2)), 1);
        assertEq(voteCount(candidate(7)), 0);
    }

    /// @dev Approvals of candidates 250..259 cross a bitmap boundary (256).
    function test_VoterCanAddApprovalsUntilTheElectionEnds() public {
        fillRegistration(300);
        vm.warp(sc.electionEnd() - 1 hours);
        vote(0, 0, 255);
        vote(0, 255, 300);
        for (uint256 k = 0; k < 300; k++) assertEq(voteCount(candidate(k)), 1);

        vm.warp(sc.electionEnd());
        vm.prank(voter(1));
        vm.expectRevert("Not in Election phase");
        sc.voteCandidates(new uint256[](1));
    }

    /// @dev README i.9: a voter may approve any number of candidates.
    function test_VoterCanApproveSevenHundredCandidates() public {
        fillRegistration(700);
        vm.warp(sc.electionEnd() - 1 hours);
        for (uint256 from = 0; from < 700; from += 350) {
            vm.cool(address(sc));
            uint256 gasBefore = gasleft();
            vote(0, from, from + 350);
            assertLt(gasBefore - gasleft(), TX_GAS_CAP);
        }
        for (uint256 k = 0; k < 700; k++) assertEq(voteCount(candidate(k)), 1);
    }

    function test_BallotCostDoesNotGrowWithCandidates() public {
        fillRegistration();
        vm.warp(sc.electionEnd() - 1 hours);
        vm.cool(address(sc));
        uint256 gasBefore = gasleft();
        vote(0, 0, 10);
        uint256 used = gasBefore - gasleft();

        sc.setCandidateCount(1_000_000);
        vm.cool(address(sc));
        gasBefore = gasleft();
        vote(1, 10, 20);
        assertApproxEqRel(gasBefore - gasleft(), used, 0.01e18);
    }

    function test_SingleRegistrationCannotVote() public {
        (
            address[10] memory addrs,
            Formation.Demographic[10] memory demos
        ) = voterBatch(0);
        for (uint256 i = 0; i < 10; i++) addrs[i] = voter(5000 + i);
        vm.prank(agents[2]);
        sc.addVoter(addrs, demos);

        fillRegistration();
        vm.warp(sc.electionEnd() - 1 hours);
        assertEq(sc.voteTime(voter(5000)), 1);
        vm.prank(voter(5000));
        vm.expectRevert("Not registered (<2)");
        sc.voteCandidates(new uint256[](1));
    }

    function test_TopHundredElectedAndTiesFollowRegistrationOrder() public {
        fillRegistration();
        vm.warp(sc.electionEnd() - 1 hours);
        vote(0, 150, 200); // Candidates 150-199: 2 votes
        vote(1, 150, 200);
        vote(2, 0, 150); // Candidates 0-149: 1 vote
        vm.warp(sc.electionEnd());
        countAllVotes(COUNT_BATCH);

        for (uint256 k = 0; k < 50; k++) {
            assertEq(memberID(candidate(150 + k)), k + 1);
            assertEq(memberID(candidate(k)), 51 + k);
            assertEq(memberID(candidate(50 + k)), 0);
        }
        assertEq(sc.leaderAddress(), candidate(150));
    }

    function test_LeadershipFollowsVotesNotRegistrationOrder() public {
        fillRegistration();
        vm.warp(sc.electionEnd() - 1 hours);
        vote(0, 150, 152);
        vote(1, 151, 152);
        vm.warp(sc.electionEnd());
        countAllVotes(COUNT_BATCH);
        assertEq(sc.leaderAddress(), candidate(151));
        vm.warp(vm.getBlockTimestamp() + 2 weeks);
        sc.changeLeader();
        assertEq(sc.leaderAddress(), candidate(150));
        vm.warp(vm.getBlockTimestamp() + 2 weeks);
        sc.changeLeader();
        assertEq(sc.leaderAddress(), candidate(0));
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

contract VoteCountTest is BaseTest {
    /// @dev Registers `n` candidates and moves to the end of the election.
    function endElection(uint256 n) internal {
        fillRegistration(n);
        vm.warp(sc.electionEnd());
    }

    /// @dev Members recomputed from scratch, one selection at a time.
    function expectedMembers(
        uint16[] memory votes
    ) internal pure returns (address[100] memory members) {
        bool[] memory taken = new bool[](votes.length);
        for (uint256 i = 0; i < 100; i++) {
            uint256 top = votes.length;
            for (uint256 k = 0; k < votes.length; k++) {
                if (taken[k]) continue;
                if (top == votes.length || votes[k] > votes[top]) top = k;
            }
            taken[top] = true;
            members[i] = candidate(top);
        }
    }

    function assertMembers(address[100] memory expected) internal view {
        address[100] memory members = sc.getElectionResults();
        for (uint256 i = 0; i < 100; i++) {
            assertEq(members[i], expected[i]);
            assertEq(memberID(expected[i]), i + 1);
        }
        assertEq(sc.leaderAddress(), expected[0]);
    }

    /// @dev Most expensive order: every candidate outranks all earlier ones. Votes are cast by real voters.
    function test_SixHundredCandidatesFitTheGasCap() public {
        uint256 n = 600;
        fillRegistration(n);
        vm.warp(sc.electionEnd() - 1 hours);
        for (uint256 v = 0; v < n; v++) vote(v, v, n);
        vm.warp(sc.electionEnd());

        (uint256 txs, uint256 maxGas) = countAllVotes(COUNT_BATCH);
        assertEq(txs, 3);
        assertLt(maxGas, TX_GAS_CAP);
        for (uint256 i = 0; i < 100; i++) {
            assertEq(memberID(candidate(n - 1 - i)), i + 1);
        }
        assertEq(memberID(candidate(n - 101)), 0);
    }

    /// @dev The cost of a transaction depends on the batch size, not on the number of candidates.
    function test_GasPerTransactionDoesNotGrowWithCandidates() public {
        uint256 n = 3000;
        endElection(n);
        for (uint256 k = 0; k < n; k++) {
            sc.setVoteCount(candidate(k), uint16(k + 1));
        }
        (uint256 txs, uint256 maxGas) = countAllVotes(COUNT_BATCH);
        assertEq(txs, n / COUNT_BATCH);
        assertLt(maxGas, TX_GAS_CAP);
        assertEq(memberID(candidate(n - 1)), 1);
        assertEq(memberID(candidate(n - 100)), 100);
        assertEq(memberID(candidate(n - 101)), 0);
    }

    /// @dev Few distinct vote counts, so that ties occur within and across batches.
    function testFuzz_ResultDoesNotDependOnBatches(
        uint256 seed,
        uint8 maxVotes
    ) public {
        uint256 n = 250;
        endElection(n);
        uint16[] memory votes = new uint16[](n);
        for (uint256 k = 0; k < n; k++) {
            votes[k] = uint16(
                uint256(keccak256(abi.encode(seed, k))) %
                    (uint256(maxVotes) + 1)
            );
            sc.setVoteCount(candidate(k), votes[k]);
        }
        bool finished;
        for (uint256 i = 0; !finished; i++) {
            finished = sc.countVotes(
                1 + (uint256(keccak256(abi.encode("batch", seed, i))) % 100)
            );
        }
        assertMembers(expectedMembers(votes));
    }

    function test_NobodyIsElectedUntilAllVotesAreCounted() public {
        endElection(N_CANDIDATES);
        assertFalse(sc.countVotes(N_CANDIDATES - 1));
        assertEq(sc.countedCandidates(), N_CANDIDATES - 1);
        assertFalse(sc.membersElected());
        assertEq(sc.leaderAddress(), address(0));
        assertEq(memberID(candidate(0)), 0);

        vm.expectRevert("Votes not counted yet");
        sc.getElectionResults();
        vm.expectRevert("No leader yet");
        sc.changeLeader();
        vm.prank(candidate(0));
        vm.expectRevert("Only members can propose proposals");
        sc.proposeProposal("Provisions", new Payment[](0));

        assertTrue(sc.countVotes(1));
        assertTrue(sc.membersElected());
        assertEq(memberID(candidate(0)), 1);
    }

    function test_AnyoneCanCountAndOversizedBatchIsCapped() public {
        endElection(N_CANDIDATES);
        sc.countVotes(1);
        vm.prank(address(0xBEEF));
        assertTrue(sc.countVotes(type(uint256).max));
        assertEq(sc.countedCandidates(), N_CANDIDATES);
    }

    function test_VotesCannotBeCountedTwice() public {
        endElection(N_CANDIDATES);
        countAllVotes(COUNT_BATCH);
        vm.expectRevert("Votes already counted");
        sc.countVotes(1);
    }

    function test_EmptyBatchRejected() public {
        endElection(N_CANDIDATES);
        vm.expectRevert("Empty batch");
        sc.countVotes(0);
    }

    function test_CannotCountDuringElection() public {
        fillRegistration();
        vm.warp(sc.electionEnd() - 1);
        vm.expectRevert("Call after election");
        sc.countVotes(1);
    }

    /// @dev A batch too large for its gas reverts as a whole, and a smaller one continues from the same place.
    function test_OutOfGasBatchCanBeRetried() public {
        endElection(600);
        sc.countVotes(100);
        vm.cool(address(sc));
        try sc.countVotes{gas: 2_000_000}(500) {
            fail();
        } catch {}
        assertEq(sc.countedCandidates(), 100);
        countAllVotes(100);
        assertEq(memberID(candidate(0)), 1);
        assertEq(memberID(candidate(99)), 100);
    }

    function test_CandidateIdsDoNotChangeAfterElection() public {
        endElection(N_CANDIDATES);
        sc.setVoteCount(candidate(150), 7);
        countAllVotes(COUNT_BATCH);
        assertEq(sc.leaderAddress(), candidate(150));
        for (uint256 k = 0; k < N_CANDIDATES; k++) {
            assertEq(sc.candidateList(k), candidate(k));
        }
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

    function ratifyPayments(
        Payment[] memory payments
    ) internal returns (uint256 id) {
        id = propose(candidate(0), payments);
        approve(id, 0, 60);
    }

    function onePayment(
        address recipient,
        uint256 amount
    ) internal pure returns (Payment[] memory payments) {
        payments = new Payment[](1);
        payments[0] = Payment(amount, recipient, "Services");
    }

    function ratifiedAt(uint256 id) internal view returns (uint256 time) {
        (, , time, , ) = sc.proposals(id);
    }

    function test_RatifiedAtSixtyVotesAndPaidOnce() public {
        vm.deal(address(sc), 10 ether);
        address recipient = address(0xCAFE);
        uint256 id = propose(candidate(0), onePayment(recipient, 3 ether));
        assertEq(id, 1);
        approve(id, 0, 59);
        assertEq(ratifiedAt(id), 0);
        vm.expectRevert("Not ratified");
        sc.executePayment(id, 0);

        approve(id, 59, 60);
        assertEq(ratifiedAt(id), vm.getBlockTimestamp());
        assertEq(activeProposal(candidate(0)), 0);
        assertEq(recipient.balance, 0);

        sc.executePayment(id, 0);
        assertEq(recipient.balance, 3 ether);
        assertTrue(sc.paymentMade(id, 0));
        vm.expectRevert("Already paid");
        sc.executePayment(id, 0);

        // A later vote does not ratify again
        uint256 time = vm.getBlockTimestamp();
        vm.warp(time + 1 days);
        approve(id, 60, 61);
        assertEq(ratifiedAt(id), time);
        vm.expectRevert("Already paid");
        sc.executePayment(id, 0);
        assertEq(address(sc).balance, 7 ether);
    }

    function test_ShortTreasuryDoesNotBlockRatification() public {
        vm.deal(address(sc), 1 ether);
        address recipient = address(0xCAFE);
        uint256 id = ratifyPayments(onePayment(recipient, 3 ether));
        assertGt(ratifiedAt(id), 0);

        vm.expectRevert("Insufficient treasury");
        sc.executePayment(id, 0);
        assertFalse(sc.paymentMade(id, 0));

        sc.lend{value: 2 ether}();
        sc.executePayment(id, 0);
        assertEq(recipient.balance, 3 ether);
    }

    function test_RejectingRecipientBlocksNeitherRatificationNorOthers() public {
        vm.deal(address(sc), 10 ether);
        PickyRecipient picky = new PickyRecipient();
        Payment[] memory payments = new Payment[](2);
        payments[0] = Payment(1 ether, address(picky), "Rejected at first");
        payments[1] = Payment(2 ether, address(0xCAFE), "Accepted");
        uint256 id = ratifyPayments(payments);
        assertGt(ratifiedAt(id), 0);

        vm.expectRevert("Payment rejected");
        sc.executePayment(id, 0);
        assertFalse(sc.paymentMade(id, 0));
        sc.executePayment(id, 1);
        assertEq(address(0xCAFE).balance, 2 ether);

        picky.accept();
        sc.executePayment(id, 0);
        assertEq(address(picky).balance, 1 ether);
        assertEq(address(sc).balance, 7 ether);
    }

    function test_ReentrantRecipientIsPaidOncePerPayment() public {
        vm.deal(address(sc), 10 ether);
        ReentrantRecipient attacker = new ReentrantRecipient(sc);
        Payment[] memory payments = new Payment[](2);
        payments[0] = Payment(1 ether, address(attacker), "First");
        payments[1] = Payment(2 ether, address(attacker), "Second");
        uint256 id = ratifyPayments(payments);
        attacker.target(id);

        sc.executePayment(id, 0);
        assertFalse(attacker.samePaidAgain());
        assertTrue(attacker.nextPaid()); // Its own approved payment, so this is allowed
        assertEq(address(attacker).balance, 3 ether);
        assertEq(address(sc).balance, 7 ether);
        vm.expectRevert("Already paid");
        sc.executePayment(id, 1);
    }

    function test_InvalidPaymentsRejected() public {
        uint256 id = ratifyPayments(onePayment(address(0xCAFE), 0));
        assertEq(sc.getPayments(id).length, 1);
        assertEq(sc.getPayments(id)[0].recipient, address(0xCAFE));
        vm.expectRevert("Invalid payment");
        sc.executePayment(id, 1);
        vm.expectRevert("Invalid payment");
        sc.executePayment(0, 0); // The Interim Constitution has no payments
        vm.expectRevert("Invalid proposal ID");
        sc.executePayment(id + 1, 0);
    }

    function test_WithdrawnProposalIsNeverPaid() public {
        vm.deal(address(sc), 10 ether);
        uint256 id = propose(candidate(0), onePayment(address(0xCAFE), 1 ether));
        vm.prank(candidate(0));
        sc.withdrawProposal(id);
        vm.expectRevert("Not ratified");
        sc.executePayment(id, 0);
    }

    function test_RatifiedProposalCannotBeWithdrawn() public {
        uint256 id = ratifyPayments(noPayments);
        vm.prank(candidate(0));
        vm.expectRevert("Already ratified");
        sc.withdrawProposal(id);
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
