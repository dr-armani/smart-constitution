// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

/*
 * Smart Constitution
 *
 * Designed and developed by:
 *   Dr. Daniel Armani (@dr-armani)
 *   LinkedIn: https://www.linkedin.com/in/dr-armani
 *   Website: https://blockcenter.org/ceo
 */

enum Phase {
    Registration, // Days 1-14: Candidate and voter registration
    Campaigning, // Days 15-28: Campaigning and debates
    Election, // 1 Day: Voting for the members of the transitional government
    Governance, // 10 weeks: Preparing constitution drafts
    Referendum, // 1 Day: Referendum day
    Ratification // New Constitution Ratified
}

struct Candidate {
    string fullName;
    string bio;
    string website;
    uint256 registeredAt;
    uint16 voteCount;
    uint8 memberID; // 0 if not elected, Member Index if one of the 100 members
    uint256 leaderAt; // 0 if never led, otherwise the week number they led
    uint32 activeProposal; // 0 if no active proposal, otherwise proposalId
    uint16 submittedDraft; // 0 if not submitted a draft, otherwise draftId
}

struct Payment {
    uint256 amount;
    address recipient;
    string reason;
}

struct Proposal {
    address proposer;
    string provisions;
    uint256 ratifiedAt; // 0 if not ratified. Payments are made separately, by executePayment
    bool withdrawn;
    uint8 yesVotes;
    Payment[] payments;
}

contract SharedStorage {
    uint16 public constant RANDOM_VOTERS = 1200;
    uint256 public constant CAMPAIGN_DURATION = 2 weeks;
    uint256 public constant ELECTION_DURATION = 1 days;
    uint8 public constant N_MEMBERS = 100;
    uint256 public RegistrationEnd;
    uint256 public electionEnd;
    uint256 public referendumEnd;
    uint16 public addedVoterCount; // Voters verified by at least 2 neutral registrars
    address[] public candidateList;
    mapping(address => Candidate) public candidateInfo;

    function getCurrentPhase() public returns (Phase) {
        if (block.timestamp < RegistrationEnd) return Phase.Registration;
        else if (
            candidateList.length < 2 * N_MEMBERS ||
            addedVoterCount < RANDOM_VOTERS
        ) {
            RegistrationEnd = 0;
            // Extend registration until there are at least 200 candidates and 1200 voters
            return Phase.Registration;
        } else if (RegistrationEnd == 0) {
            RegistrationEnd = block.timestamp;
            electionEnd = RegistrationEnd + CAMPAIGN_DURATION + ELECTION_DURATION;
            return Phase.Campaigning;
        } else if (block.timestamp < electionEnd - ELECTION_DURATION) return Phase.Campaigning;
        else if (block.timestamp < electionEnd) return Phase.Election;
        else if (referendumEnd == 0) return Phase.Governance;
        else if (block.timestamp < referendumEnd) return Phase.Referendum;
        else return Phase.Ratification;
        // else return Phase.Restart
    }
}

contract Formation is SharedStorage {
    uint8 public constant NEUTRAL_REGISTRARS = 3;
    uint8 public constant REQUIRED_AGENTS = 2; // Neutral registrars needed to verify a voter
    uint256 public constant LEAD_PERIOD = 2 weeks;
    uint256 public constant REG_FEE = 1 ether / 1000;
    uint16 private constant VOTER_BATCH = 10;

    address[NEUTRAL_REGISTRARS] public agents;
    mapping(address => bool) public isAgent;

    mapping(bytes32 => mapping(address => bool)) private agentVoterHash; // Each Agent Verifies Each Voter Hash
    mapping(address => mapping(address => bool)) private agentVoterAddress; // Each Agent Registers Each Address Once
    mapping(address => uint256) public voteTime; // 0:not registered, 1-3:number of registrars, >3:voted at timestamp

    bool public membersElected = false;
    uint256 public countedCandidates; // Candidates whose votes are counted so far
    // Top candidates so far, best first: votes (16 bits) | inverted registration order (80 bits) | address (160 bits)
    uint256[N_MEMBERS] private ranking;

    address public leaderAddress;
    uint256 public LeaderId; // Member number of the Current Leader
    struct Demographic {
        uint16 birthYear;
        uint8 birthMonth;
        bool gender;
    }

    /**
     * @notice Neutral Agent: Verify ID and birthdate (1957 <= yearOfBirth <= 2006).
     * @param voterAddresses: Wallet addresses of the randomly selected voters
     * @param voterDemos: yearOfBirth(yyyy),monthOfBirth(mm),gender(male=0,female=1)
     */

    function addVoter(
        address[VOTER_BATCH] calldata voterAddresses, // 10 voters' addresses in a random order
        Demographic[VOTER_BATCH] calldata voterDemos // 10 voters' demographics in a random order
    ) external {
        require(isAgent[msg.sender], "Not an agent");
        require(
            getCurrentPhase() == Phase.Registration,
            "Registration period ended."
        );
        require(addedVoterCount < RANDOM_VOTERS, "Maximum number of voters.");
        require(
            voterDemos.length == VOTER_BATCH &&
                voterAddresses.length == VOTER_BATCH,
            "Incorrect batch size"
        );

        bytes32 _hashDemo;

        // Check all hashes are new
        for (uint8 i = 0; i < VOTER_BATCH; i++) {
            require(
                1957 <= voterDemos[i].birthYear &&
                    voterDemos[i].birthYear <= 2006,
                "Wrong Year"
            );
            require(
                1 <= voterDemos[i].birthMonth && voterDemos[i].birthMonth <= 12,
                "Invalid Month"
            );
            _hashDemo = keccak256(
                abi.encodePacked(
                    voterDemos[i].birthYear,
                    voterDemos[i].birthMonth,
                    voterDemos[i].gender
                )
            );
            require(
                !agentVoterHash[_hashDemo][msg.sender],
                "Already Verified this Voter"
            );
            agentVoterHash[_hashDemo][msg.sender] = true;
        }

        // Enable voting for all addresses
        for (uint8 i = 0; i < VOTER_BATCH; i++) {
            address _voter = voterAddresses[i];
            require(_voter != address(0), "Invalid address");
            require(
                !agentVoterAddress[_voter][msg.sender],
                "Already registered this address"
            );
            agentVoterAddress[_voter][msg.sender] = true;
            voteTime[_voter]++;

            // Count each voter once, when the second registrar confirms the address
            if (voteTime[_voter] == REQUIRED_AGENTS) addedVoterCount++;
        }
        require(addedVoterCount <= RANDOM_VOTERS, "Too many voters");

        emit VoterAdded(voterAddresses, addedVoterCount);
    }

    event VoterAdded(
        address[VOTER_BATCH] indexed voter,
        uint256 addedVoterCount
    );

    function getVoterStatus(
        address agentAddress,
        uint16 birthYear,
        uint8 birthMonth,
        bool gender
    ) external view returns (bool) {
        bytes32 _hashDemo = keccak256(
            abi.encodePacked(birthYear, birthMonth, gender)
        );
        return agentVoterHash[_hashDemo][agentAddress];
    }

    // function getVoteTime(address voterAddress) external view returns (uint256) {
    //     return voteTime[voterAddress];
    // }

    /**
     * @notice Register as a candidate with required information
     * @param _fullName Candidate's full name
     * @param _bio Brief biography of the candidate (education, experience, etc.)
     * @param _website Website URL for the candidate
     */

    function registerAsCandidate(
        string calldata _fullName,
        string calldata _bio,
        string calldata _website
    ) external payable {
        require(
            bytes(_fullName).length > 0 && bytes(_fullName).length <= 100,
            "Invalid name"
        );
        require(
            bytes(_bio).length > 0 && bytes(_bio).length <= 1000,
            "Invalid bio"
        );
        require(
            bytes(_website).length > 0 && bytes(_website).length <= 1000,
            "Invalid website"
        );
        require(!isAgent[msg.sender], "Registrars cannot be candidates");
        if (msg.value >= REG_FEE) {
            payable(msg.sender).transfer(msg.value - REG_FEE);
        } else {
            revert("Payment < registration fee");
        }
        require(
            getCurrentPhase() == Phase.Registration,
            "Registration period ended"
        );
        require(
            candidateInfo[msg.sender].registeredAt == 0,
            "Already registered"
        );
        Candidate storage candidate = candidateInfo[msg.sender];
        candidate.fullName = _fullName;
        candidate.bio = _bio;
        candidate.website = _website;
        candidate.registeredAt = block.timestamp;

        candidateList.push(msg.sender);
        emit CandidateRegistered(msg.sender, _fullName, _bio, _website);
    }

    event CandidateRegistered(
        address indexed candidate,
        string fullName,
        string bio,
        string website
    );

    function getCandidateInfo(
        uint256 candidateID
    ) external view returns (Candidate memory) {
        require(candidateID < candidateList.length, "Invalid Candidate ID");
        return candidateInfo[candidateList[candidateID]];
    }

    mapping(address => mapping(uint256 => uint256)) private approvals; // voter => candidateId / 256 => bitmap

    /**
     * @notice Approve one or more candidates. Approvals are final, but a voter can add more until the election ends.
     * @dev Each approval costs about 25,000 gas, so a ballot with more than about 500 candidates needs several calls.
     * The cost depends on the length of the ballot, not on the number of registered candidates.
     */
    function voteCandidates(uint256[] calldata _candidatesIds) external {
        require(getCurrentPhase() == Phase.Election, "Not in Election phase");
        require(
            voteTime[msg.sender] >= REQUIRED_AGENTS, // At least 2 neutral registrars should validate the voter address
            "Not registered (<2)"
        );

        voteTime[msg.sender] = block.timestamp; // --> NEUTRAL_REGISTRARS < voteTime[msg.sender]
        emit VoteCast(msg.sender);

        for (uint256 i = 0; i < _candidatesIds.length; i++) {
            uint256 _candidateId = _candidatesIds[i];
            require(
                _candidateId < candidateList.length,
                "Wrong candidate index"
            );
            uint256 _bit = 1 << (_candidateId % 256);
            uint256 _approved = approvals[msg.sender][_candidateId / 256];
            require(_approved & _bit == 0, "Repetitive candidate index");
            approvals[msg.sender][_candidateId / 256] = _approved | _bit;
            candidateInfo[candidateList[_candidateId]].voteCount++;
        }
    }

    event VoteCast(address indexed voter);

    /**
     * @notice Count the votes of the next `maxCandidates` candidates. Anyone may call this after the election,
     * as many times as needed, until it returns true. The call that counts the last candidate elects the members.
     * @dev Splitting the count keeps each transaction under the gas limit for any number of candidates.
     * If a call runs out of gas, nothing is lost: call again with a smaller batch.
     * @param maxCandidates Largest number of candidates to count in this transaction (e.g. 200)
     * @return True once all votes are counted and the members are elected
     */
    function countVotes(uint256 maxCandidates) external returns (bool) {
        require(!membersElected, "Votes already counted");
        require(getCurrentPhase() == Phase.Governance, "Call after election");
        require(maxCandidates > 0, "Empty batch");

        uint256 _total = candidateList.length;
        uint256 _start = countedCandidates;
        uint256 _end = maxCandidates < _total - _start
            ? _start + maxCandidates
            : _total;

        uint256[N_MEMBERS] memory _ranking = ranking; // Rank in memory: storage writes cost far more
        for (uint256 i = _start; i < _end; i++) {
            address _candidate = candidateList[i];
            // More votes rank first. In case of a tie, the earliest registered candidate ranks first
            uint256 _entry = (uint256(candidateInfo[_candidate].voteCount) <<
                240) |
                (uint256(type(uint80).max - i) << 160) |
                uint160(_candidate);
            if (_entry < _ranking[N_MEMBERS - 1]) continue;

            uint256 _rank = N_MEMBERS - 1;
            while (_rank > 0 && _ranking[_rank - 1] < _entry) {
                _ranking[_rank] = _ranking[_rank - 1];
                _rank--;
            }
            _ranking[_rank] = _entry;
        }
        ranking = _ranking;
        countedCandidates = _end;
        emit VotesCounted(_end, _total);

        if (_end < _total) return false;

        for (uint8 i = 0; i < N_MEMBERS; i++) {
            candidateInfo[_memberAt(i)].memberID = i + 1;
        }
        membersElected = true;

        leaderAddress = _memberAt(0); // Highest voted candidate
        LeaderId = 1;
        candidateInfo[leaderAddress].leaderAt = block.timestamp;

        emit ElectionResults(getElectionResults(), leaderAddress);
        return true;
    }

    event VotesCounted(uint256 countedCandidates, uint256 totalCandidates);
    event ElectionResults(address[N_MEMBERS] members, address firstLeader);

    /// @notice The elected members, from the most to the fewest votes. Member IDs are the positions + 1.
    function getElectionResults()
        public
        view
        returns (address[N_MEMBERS] memory members)
    {
        require(membersElected, "Votes not counted yet");
        for (uint256 i = 0; i < N_MEMBERS; i++) members[i] = _memberAt(i);
    }

    function _memberAt(uint256 position) private view returns (address) {
        return address(uint160(ranking[position])); // The lowest 160 bits
    }

    function changeLeader() external {
        require(membersElected, "No leader yet");
        require(
            block.timestamp >=
                candidateInfo[leaderAddress].leaderAt + LEAD_PERIOD,
            "Current leader's term not finished"
        );

        require(LeaderId < N_MEMBERS, "Every member has led");
        leaderAddress = _memberAt(LeaderId); // Member LeaderId + 1, as positions start at 0
        LeaderId++;

        candidateInfo[leaderAddress].leaderAt = block.timestamp;
        emit LeadershipChanged(leaderAddress);
    }

    event LeadershipChanged(address indexed newLeader);
}

contract Governance is SharedStorage {
    uint8 public constant SUPER_MAJORITY = 60;
    Proposal[] public proposals;
    mapping(address => mapping(uint256 => bool)) public memberVoted;
    mapping(uint256 => mapping(uint256 => bool)) public paymentMade; // proposalId => payment index => paid

    function proposeProposal(
        string calldata _provisions,
        Payment[] calldata _payments
    ) external returns (uint256) {
        require(bytes(_provisions).length > 0, "Provisions required");
        require(
            candidateInfo[msg.sender].memberID > 0,
            "Only members can propose proposals"
        );
        require(
            candidateInfo[msg.sender].activeProposal == 0,
            "Has an active proposal"
        );

        uint256 proposalId = proposals.length;
        candidateInfo[msg.sender].activeProposal = uint32(proposalId);

        proposals.push(); // Push empty proposal first
        Proposal storage newProposal = proposals[proposalId];

        newProposal.proposer = msg.sender;
        newProposal.provisions = _provisions;
        // Copy payments array
        for (uint256 i = 0; i < _payments.length; i++) {
            newProposal.payments.push(_payments[i]);
        }

        emit ProposalProposed(proposalId, msg.sender, _provisions);
        return proposalId;
    }

    event ProposalProposed(
        uint256 indexed proposalId,
        address indexed proposer,
        string provisions
    );

    function voteForProposal(uint256 proposalId) external returns (uint8) {
        require(
            candidateInfo[msg.sender].memberID > 0,
            "Only members can vote"
        );
        require(proposalId < proposals.length, "Invalid proposal ID");

        Proposal storage proposal = proposals[proposalId];
        require(!proposal.withdrawn, "Proposal withdrawn");

        require(!memberVoted[msg.sender][proposalId], "Already voted");
        memberVoted[msg.sender][proposalId] = true;

        proposal.yesVotes++;

        emit ProposalVoted(proposalId, msg.sender);

        if (proposal.yesVotes >= SUPER_MAJORITY && proposal.ratifiedAt == 0) {
            emit ProposalPassed(proposalId);
            proposal.ratifiedAt = block.timestamp;
            candidateInfo[proposal.proposer].activeProposal = 0;
        }

        return proposal.yesVotes;
    }

    event ProposalVoted(uint256 indexed proposalId, address indexed voter);
    event ProposalPassed(uint256 indexed proposalId);

    function withdrawProposal(uint256 proposalId) external {
        require(proposalId < proposals.length, "Invalid proposal ID");
        Proposal storage proposal = proposals[proposalId];
        require(
            proposal.proposer == msg.sender,
            "Only the proposer can withdraw"
        );
        require(proposal.ratifiedAt == 0, "Already ratified");
        require(!proposal.withdrawn, "Already withdrawn");

        proposal.withdrawn = true;
        candidateInfo[msg.sender].activeProposal = 0;
        emit ProposalWithdrawn(proposalId);
    }

    event ProposalWithdrawn(uint256 indexed proposalId);

    /**
     * @notice Make one payment of a ratified proposal. Anyone may call this. If it fails (e.g. the treasury is
     * short or the recipient rejects it), it can be retried later, and the other payments are not affected.
     * @param paymentIndex Position of the payment in getPayments(proposalId), starting at 0
     */
    function executePayment(uint256 proposalId, uint256 paymentIndex) external {
        require(proposalId < proposals.length, "Invalid proposal ID");
        Proposal storage proposal = proposals[proposalId];
        require(proposal.ratifiedAt > 0, "Not ratified");
        require(paymentIndex < proposal.payments.length, "Invalid payment");
        require(!paymentMade[proposalId][paymentIndex], "Already paid");

        uint256 amount = proposal.payments[paymentIndex].amount;
        address recipient = proposal.payments[paymentIndex].recipient;
        require(address(this).balance >= amount, "Insufficient treasury");

        // Recorded before sending, so a recipient calling back cannot be paid twice. A failure below undoes it
        paymentMade[proposalId][paymentIndex] = true;
        (bool sent, ) = recipient.call{value: amount}("");
        require(sent, "Payment rejected");

        emit PaymentExecuted(proposalId, paymentIndex, recipient, amount);
    }

    event PaymentExecuted(
        uint256 indexed proposalId,
        uint256 paymentIndex,
        address indexed recipient,
        uint256 amount
    );

    function getPayments(
        uint256 proposalId
    ) external view returns (Payment[] memory) {
        require(proposalId < proposals.length, "Invalid proposal ID");
        return proposals[proposalId].payments;
    }

    // function getProposalInfo(
    //     uint256 proposalId
    // ) external view returns (Proposal memory) {
    //     require(proposalId < proposals.length, "Invalid proposal ID");
    //     return proposals[proposalId];
    // }
}

contract Finance is SharedStorage {
    uint8 constant MEDIAN_MEMBER = uint8(N_MEMBERS / 2); 

    uint256 public currentRate;
    struct InterestPeriod {
        uint256 rate; // Interest rate in basis points
        uint256 startedAt; // When this rate becomes effective
    }
    InterestPeriod[] public interestPeriods;

    struct Txn {
        int256 amount;
        uint256 txnTime;
        uint256 rate;
    }
    mapping(address => Txn[]) public LenderTxns;

    struct MemberRate {
        address member;
        uint256 rate;
    }
    MemberRate[N_MEMBERS] public sortedRates;
    mapping(address => uint8) public memberRank;
    uint8 public noRates = N_MEMBERS;

    // function treasuryReserve() public view returns (uint256) {
    //     return address(this).balance;
    // }

    function proposeRate(uint256 newRate) external returns (uint8 newRank) {
        require(
            candidateInfo[msg.sender].memberID > 0,
            "Only members can propose"
        );
        require(newRate <= 5000, "Rate > 50%"); // Max 50% APR in basis points

        uint256 oldRate;
        uint8 oldRank = memberRank[msg.sender];
        uint8 rank;

        if (oldRank == 0 && noRates > 0) {
            // sortedRates[0].member != msg.sender
            noRates--;
            oldRate = 0;
            rank = noRates;
        } else {
            oldRate = sortedRates[oldRank].rate;
            rank = oldRank;
        }

        if (newRate == oldRate) {
            if (newRate == 0) {
                sortedRates[rank].member = msg.sender;
                memberRank[msg.sender] = rank;
                return rank;
            } else return oldRank;
        }

        if (newRate > oldRate) {
            // Push rates down
            while (
                rank < N_MEMBERS - 1 && newRate > sortedRates[rank + 1].rate
            ) {
                sortedRates[rank] = sortedRates[rank + 1];
                memberRank[sortedRates[rank].member] = rank;
                rank++;
            }
        } else {
            //(newRate < oldRate)
            // Push rates up
            while (rank > 0 && newRate < sortedRates[rank - 1].rate) {
                sortedRates[rank] = sortedRates[rank - 1];
                memberRank[sortedRates[rank].member] = rank;
                rank--;
            }
        }

        sortedRates[rank] = MemberRate({member: msg.sender, rate: newRate});
        memberRank[msg.sender] = rank;

        emit MemberRateChanged(msg.sender, oldRate, oldRank, newRate, rank);

        // Check if median changes
        if (currentRate != sortedRates[MEDIAN_MEMBER].rate) {
            currentRate = sortedRates[MEDIAN_MEMBER].rate;
            interestPeriods.push(
                InterestPeriod({rate: currentRate, startedAt: block.timestamp})
            );

            emit InterestRateUpdated(currentRate);
        }

        return rank;
    }

    event MemberRateChanged(
        address indexed member,
        uint256 oldRate,
        uint8 oldRank,
        uint256 newRate,
        uint8 newRank
    );
    event InterestRateUpdated(uint256 newMedianRate);

    //   receive() external payable {
    function lend() external payable {
        Txn memory newTxn = Txn({
            amount: int256(msg.value),
            txnTime: block.timestamp,
            rate: currentRate
        });

        LenderTxns[msg.sender].push(newTxn);
        emit LoanReceived(msg.sender, int256(msg.value));
    }

    event LoanReceived(address indexed lender, int256 amount);

    function getBalance() external view returns (int256 _sum) {
        // Assuming rate = 0
        for (uint16 i; i < LenderTxns[msg.sender].length; i++) {
            _sum += LenderTxns[msg.sender][i].amount;
        }
        return _sum;
    }
}

contract Referendum is SharedStorage {
    uint256 public constant GOV_LENGTH = 10 weeks;
    uint256 public constant SUBMISSION_FEE = 0;
    uint8 public constant MIN_DRAFTS = 10;
    uint32 public constant MIN_VOTERS = 1_000_000;
    uint32 private constant VOTER_BATCH = 10; // voter batch size for the referendum
    uint256 public constant MAX_APPROVALS = 1000; // maximum registrar approval per member
    int256 public constant REQUIRED_SCORE = 10; // required approvals for each registrar
    uint256 public constant REQUIRED_REG = 2; // required number of registrations per voter

    struct ConstitutionDraft {
        string description; // Brief description or title
        string constitutionText; // Full text of the constitution
        string implementationCode; // Optional computer implementation
        string[] submitterIdentities; // Names/pseudonyms/organizations/groups
        bytes32 hashedOffChain; // Hash of the first three fields
        string supportingMaterials; // IPFS hash for supporting files (PDF, video, etc.)
        uint256 submittedAt; // Time of submission
        uint256 voteCount; // Number of people voted for this draft
    }
    ConstitutionDraft[] public constitutionDrafts; // Index 0 is reserved, so that ID 0 means "none"

    mapping(bytes32 => address[REQUIRED_REG]) public voterRegistrars; // The registrars for each voter hash
    mapping(address => uint256) public referendumVoteTime;
    // 0:not registered, 1:registered once, 2: registered twice, time:voted at timestamp
    mapping(address => address) private firstRegistrar; // The first registrar of each voter address

    uint32 public referendumVoterCount; // Voters registered by 2 registrars
    uint256 public ratifiedConstitutionId;

    mapping(address => mapping(address => int8)) private memberRegistrar; // member => registrar => vote (-1, 0, 1)
    mapping(address => int256) public registrarScore; // registrar => (approvals - disapprovals)
    mapping(address => uint256) private memberApprovalCount; // count of nonzero votes per member

    /**  
    @notice This function enables each Member to submit one constitution draft.
    @param draft The input should have the following fields:

    struct ConstitutionDraft {
        string description; // Brief description or title (required)
        string constitutionText; // Full text of the constitution (required)
        string implementationCode; // Computer implementation (optional)
        string[] submitterIdentities; // Names/pseudonyms/organizations/groups
        bytes32 hashedOffChain; // Hash of the first three fields (Instructions below)
        string supportingMaterials; // IPFS hash for supporting files (PDF, video, etc.)
        uint256 submittedAt; // Time of submission (leave 0)
        uint256 voteCount; // Number of people voted for this draft (leave 0)
    }

    @dev Calculate the hash offchain in frontend.

    JavaScript Code: 

    const { keccak256, defaultAbiCoder } = require('ethers/lib/utils');

    const description = "The Modern Democratic Constitution of Liberal Republic";
    const constitutionText = "
    Article 1. The full text of the constitution draft is in this field. \n 
    Article 2. The longer texts consume more gas.";
    const implementationCode = ""; 

    const hashedOffChain = keccak256(defaultAbiCoder.encode(
        ["string", "string", "string"],
        [description, constitutionText, implementationCode]
    ));

    console.log("Hash:", hashedOffChain);
    */

    function submitDraft(ConstitutionDraft memory draft) external payable {
        require(candidateInfo[msg.sender].memberID > 0, "Not a member");
        require(
            candidateInfo[msg.sender].submittedDraft == 0,
            "Already submitted"
        );
        require(getCurrentPhase() == Phase.Governance, "Wrong phase");
        require(bytes(draft.description).length > 0, "Description required");
        require(
            bytes(draft.constitutionText).length > 0,
            "constitutionText required"
        );
        require(draft.submitterIdentities.length > 0, "At least one submitter");
        require(msg.value >= SUBMISSION_FEE, "Insufficient submission fee");

        bytes32 hashedOnChain = keccak256(
            abi.encode(
                draft.description,
                draft.constitutionText,
                draft.implementationCode
            )
        );

        require(hashedOnChain == draft.hashedOffChain, "Incorrect Hash!"); 

        uint256 draftId = constitutionDrafts.length;
        candidateInfo[msg.sender].submittedDraft = uint16(draftId);

        draft.submittedAt = block.timestamp;
        draft.voteCount = 0;
        constitutionDrafts.push(draft);

        emit ConstitutionDraftSubmitted(draftId, draft);
    }

    event ConstitutionDraftSubmitted(
        uint256 indexed draftId,
        ConstitutionDraft draft
    );

    // function getConstitution(
    //     uint256 draftId
    // ) external view returns (ConstitutionDraft memory) {
    //     require(
    //         draftId < constitutionDrafts.length,
    //         "Invalid constitution draft ID"
    //     );
    //     return constitutionDrafts[draftId];
    // }

    function approveRegistrar(address registrar, int8 vote) external {
        require(candidateInfo[msg.sender].memberID > 0, "Not a member");
        require(vote >= -1 && vote <= 1, "Vote must be -1, 0, or 1");

        int8 oldVote = memberRegistrar[msg.sender][registrar];
        if (oldVote == 0 && vote != 0) {
            require(
                memberApprovalCount[msg.sender] < MAX_APPROVALS,
                "Max votes reached"
            );
            memberApprovalCount[msg.sender]++;
        } else if (oldVote != 0 && vote == 0) {
            memberApprovalCount[msg.sender]--;
        }

        memberRegistrar[msg.sender][registrar] = vote;
        registrarScore[registrar] += (vote - oldVote);
    }

    /**  
    @notice Two different registrars required to double register each voter.  
    @notice Registrar: Verify ID and Age (yearOfBirth <= 2006). 
    @param voterAddresses[i]: Wallet addresses of the verified voters 
    @param voterHashes[i]: Hash of FirstName+LastName+DoB(YYYY/MM/DD)+SSN+gender(male=0,female=1) 
    @dev Calculate each hash offchain in frontend: 

    JavaScript Code: 

    const { keccak256, defaultAbiCoder } = require('ethers/lib/utils');

    const firstName = "John";
    const lastName = "Doe";
    const ssn = "123-45-6789"; // Include dashes
    const yearOfBirth = 1995;  // Before 2006 
    const monthOfBirth = 6;    // 06
    const dayOfBirth = 3;      // 03
    const gender = true;       // Female

    if (yearOfBirth > 2006) { 
        throw new Error("Must be born in or before 2006");
    }

    const hash = keccak256(defaultAbiCoder.encode(
        ["string", "string", "string", "uint16", "uint8", "uint8", "bool"],
        [firstName, lastName, ssn, yearOfBirth, monthOfBirth, dayOfBirth, gender]
    ));

    console.log("Hash:", hash);
    */

    function registerVoterBatch(
        address[VOTER_BATCH] calldata voterAddresses, // 10 voter addresses in any order
        bytes32[VOTER_BATCH] calldata voterHashes // 10 voter hashes in any order
    ) external {
        require(
            registrarScore[msg.sender] >= REQUIRED_SCORE,
            "Not enough approval"
        );
        require(getCurrentPhase() == Phase.Governance, "Wrong phase");
        require(
            voterHashes.length == VOTER_BATCH &&
                voterAddresses.length == VOTER_BATCH,
            "Incorrect batch size"
        );

        // Check all hashes are new
        for (uint8 i = 0; i < VOTER_BATCH; i++) {
            if (voterRegistrars[voterHashes[i]][0] == address(0)) {
                voterRegistrars[voterHashes[i]][0] = msg.sender;
            } else if (voterRegistrars[voterHashes[i]][1] == address(0)) {
                require(
                    voterRegistrars[voterHashes[i]][0] != msg.sender,
                    "Same Registrar"
                );
                voterRegistrars[voterHashes[i]][1] = msg.sender;
            } else {
                revert("Hash already recorded");
            }
        }

        // Enable voting for all addresses
        for (uint8 i = 0; i < VOTER_BATCH; i++) {
            address _voter = voterAddresses[i];
            require(_voter != address(0), "Invalid voter address");
            require(
                referendumVoteTime[_voter] < REQUIRED_REG,
                "Address already registered! REGISTRAR ERROR!"
            );
            referendumVoteTime[_voter]++;

            if (firstRegistrar[_voter] == address(0)) {
                firstRegistrar[_voter] = msg.sender;
            } else {
                require(firstRegistrar[_voter] != msg.sender, "Same Registrar");
                referendumVoterCount++; // Count each voter once
            }
        }

        emit VoterRegistered(voterAddresses, msg.sender, referendumVoterCount);
    }

    event VoterRegistered(
        address[VOTER_BATCH] indexed voter,
        address registrar,
        uint256 referendumVoterCount
    );

    // function getRegistrarsOfHash(
    //     bytes32 voterHash
    // ) external view returns (address[REQUIRED_REG] memory) {
    //     return voterRegistrars[voterHash];
    // }

    // function getVoterStatus(
    //     address voterAddress
    // ) external view returns (uint256) {
    //     return referendumVoteTime[voterAddress];
    // }

    function startReferendum() external {
        require(
            electionEnd + GOV_LENGTH < block.timestamp,
            "Cannot start referendum yet"
        );
        require(referendumEnd == 0, "Referendum already started");
        require(constitutionDrafts.length > MIN_DRAFTS, "Not enough drafts");
        require(referendumVoterCount >= MIN_VOTERS, "Not enough voters");
        referendumEnd = block.timestamp + 1 days;

        emit ReferendumStarted();
    }

    event ReferendumStarted();

    function voteInReferendum(uint256[] calldata _drafts) external {
        require(block.timestamp < referendumEnd, "Not Referendum time");
        require(
            _drafts.length <= constitutionDrafts.length,
            "Invalid draft list"
        );
        require(
            referendumVoteTime[msg.sender] == REQUIRED_REG,
            "Voted or Not registered"
        );

        bool[] memory votedForDrafts = new bool[](constitutionDrafts.length);

        for (uint256 i = 0; i < _drafts.length; i++) {
            uint256 _draftId = _drafts[i];
            require(
                _draftId > 0 && _draftId < constitutionDrafts.length,
                "Invalid draft"
            );
            require(!votedForDrafts[_draftId], "Repetitive draftId");
            votedForDrafts[_draftId] = true;
            constitutionDrafts[_draftId].voteCount++;
        }

        referendumVoteTime[msg.sender] = block.timestamp;
        emit ReferendumVoteCast(msg.sender);
    }

    event ReferendumVoteCast(address indexed voter);

    function getReferendumResults()
        external
        returns (uint256, ConstitutionDraft memory)
    {
        if (ratifiedConstitutionId > 0)
            return (
                ratifiedConstitutionId,
                constitutionDrafts[ratifiedConstitutionId]
            );

        require(
            referendumEnd > 0 && referendumEnd < block.timestamp,
            "Call after Referendum"
        );

        uint256 _winningDraftId;
        uint256 _maxVotes = 0;

        for (uint256 i = 1; i < constitutionDrafts.length; i++) {
            if (constitutionDrafts[i].voteCount > _maxVotes) {
                _maxVotes = constitutionDrafts[i].voteCount;
                _winningDraftId = i;
            }
        }

        require(_winningDraftId > 0, "No votes cast");
        ratifiedConstitutionId = _winningDraftId;

        ConstitutionDraft memory _ratifiedConstitution = constitutionDrafts[
            _winningDraftId
        ];

        emit ConstitutionRatified(_winningDraftId, _ratifiedConstitution);

        return (_winningDraftId, _ratifiedConstitution);
    }

    event ConstitutionRatified(
        uint256 indexed winningProposalId,
        ConstitutionDraft ratifiedConstitution
    );
}

// contract Elections is SharedStorage {}

/// @author Dr. Daniel Armani
contract SmartConstitution is Formation, Governance, Referendum, Finance {
    uint256 public immutable startTime;

    constructor(
        address[NEUTRAL_REGISTRARS] memory _neutralAgents,
        string memory _interimConstitution
    ) {
        agents = _neutralAgents;
        for (uint256 i = 0; i < NEUTRAL_REGISTRARS; i++) {
            isAgent[_neutralAgents[i]] = true;
        }

        startTime = block.timestamp;
        RegistrationEnd = startTime + 4 weeks;
        electionEnd = RegistrationEnd + CAMPAIGN_DURATION + ELECTION_DURATION;

        // proposals[0] is this Interim Constitution
        Proposal storage _proposal = proposals.push();
        _proposal.proposer = msg.sender;
        _proposal.provisions = _interimConstitution;
        _proposal.ratifiedAt = startTime;
        _proposal.withdrawn = false;
        _proposal.yesVotes = N_MEMBERS;

        // constitutionDrafts[0] is reserved, as ID 0 means "none"
        constitutionDrafts.push();
    }
}
