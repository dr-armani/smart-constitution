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
    uint256 term; // The TG that considers this proposal. It lapses if that TG is replaced before ratifying it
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
    uint256 public electionTerm; // The latest election: 1 for the first TG, 2 for its replacement, ...
    uint256 public governingTerm; // The election that formed the current TG, or 0 before the first TG
    mapping(uint256 => address[]) public candidateList; // electionTerm => candidates
    mapping(uint256 => mapping(address => Candidate)) public candidateInfo; // electionTerm => address => candidate

    function getCurrentPhase() public returns (Phase) {
        if (block.timestamp < RegistrationEnd) return Phase.Registration;
        else if (
            candidateList[electionTerm].length < 2 * N_MEMBERS ||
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
    }

    /// @dev The current TG member with this address, or an empty record
    function _member(address who) internal view returns (Candidate storage) {
        return candidateInfo[governingTerm][who];
    }

    function _isMember(address who) internal view returns (bool) {
        return _member(who).memberID > 0;
    }

    function _send(address recipient, uint256 amount) internal {
        require(address(this).balance >= amount, "Insufficient treasury");
        (bool sent, ) = recipient.call{value: amount}("");
        require(sent, "Payment rejected");
    }
}

contract Formation is SharedStorage {
    uint8 public constant NEUTRAL_REGISTRARS = 3;
    uint8 public constant REQUIRED_AGENTS = 2; // Neutral registrars needed to verify a voter
    uint256 public constant REGISTRATION_DURATION = 4 weeks;
    uint256 public constant LEAD_PERIOD = 2 weeks;
    uint256 public constant REG_FEE = 1 ether / 1000;
    uint16 private constant VOTER_BATCH = 10;

    address[NEUTRAL_REGISTRARS] public agents;
    mapping(address => uint256) private agentTerm; // The election each registrar was appointed for

    mapping(bytes32 => mapping(address => bool)) private agentVoterHash; // Each Agent Verifies Each Voter Hash
    mapping(address => mapping(address => bool)) private agentVoterAddress; // Each Agent Registers Each Address Once
    mapping(address => uint256) public voteTime; // 0:not registered, 1-3:number of registrars, >3:voted at timestamp

    mapping(address => uint256) private voterTerm; // The election each voter was selected for

    uint256 public countedCandidates; // Candidates whose votes are counted so far in the latest election
    // Top candidates so far, best first: votes (16 bits) | inverted registration order (80 bits) | address (160 bits)
    mapping(uint256 => uint256[N_MEMBERS]) private ranking; // electionTerm => top candidates

    address public leaderAddress;
    uint256 public LeaderId; // Member number of the Current Leader
    mapping(address => bool) private hasLed; // No person may lead more than once, even in different TGs
    struct Demographic {
        uint16 birthYear;
        uint8 birthMonth;
        bool gender;
    }

    /// @dev Opens the registration for a new election, with three registrars who never served before
    function _startElection(
        address[NEUTRAL_REGISTRARS] memory _agents
    ) internal {
        electionTerm++;
        for (uint256 i = 0; i < NEUTRAL_REGISTRARS; i++) {
            require(_agents[i] != address(0), "Invalid address");
            require(agentTerm[_agents[i]] == 0, "Not a new registrar");
            agentTerm[_agents[i]] = electionTerm;
        }
        agents = _agents;
        addedVoterCount = 0;
        countedCandidates = 0;
        RegistrationEnd = block.timestamp + REGISTRATION_DURATION;
        electionEnd = RegistrationEnd + CAMPAIGN_DURATION + ELECTION_DURATION;
        emit ElectionStarted(electionTerm, _agents);
    }

    event ElectionStarted(
        uint256 indexed electionTerm,
        address[NEUTRAL_REGISTRARS] registrars
    );

    function isAgent(address who) public view returns (bool) {
        return agentTerm[who] == electionTerm;
    }

    /// @notice True once the votes of the latest election are counted and its members have taken over
    function membersElected() public view returns (bool) {
        return governingTerm == electionTerm;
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
        require(isAgent(msg.sender), "Not an agent");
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
            if (voterTerm[_voter] == 0) voterTerm[_voter] = electionTerm;
            require(
                voterTerm[_voter] == electionTerm,
                "Selected for an earlier election"
            );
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
        require(!isAgent(msg.sender), "Registrars cannot be candidates");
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
            candidateInfo[electionTerm][msg.sender].registeredAt == 0,
            "Already registered"
        );
        Candidate storage candidate = candidateInfo[electionTerm][msg.sender];
        candidate.fullName = _fullName;
        candidate.bio = _bio;
        candidate.website = _website;
        candidate.registeredAt = block.timestamp;

        candidateList[electionTerm].push(msg.sender);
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
        address[] storage _list = candidateList[electionTerm];
        require(candidateID < _list.length, "Invalid Candidate ID");
        return candidateInfo[electionTerm][_list[candidateID]];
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
            voterTerm[msg.sender] == electionTerm &&
                voteTime[msg.sender] >= REQUIRED_AGENTS, // At least 2 neutral registrars should validate the voter address
            "Not registered (<2)"
        );

        voteTime[msg.sender] = block.timestamp; // --> NEUTRAL_REGISTRARS < voteTime[msg.sender]
        emit VoteCast(msg.sender);

        uint256 _term = electionTerm;
        address[] storage _list = candidateList[_term];
        for (uint256 i = 0; i < _candidatesIds.length; i++) {
            uint256 _candidateId = _candidatesIds[i];
            require(
                _candidateId < _list.length,
                "Wrong candidate index"
            );
            uint256 _bit = 1 << (_candidateId % 256);
            uint256 _approved = approvals[msg.sender][_candidateId / 256];
            require(_approved & _bit == 0, "Repetitive candidate index");
            approvals[msg.sender][_candidateId / 256] = _approved | _bit;
            candidateInfo[_term][_list[_candidateId]].voteCount++;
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
        require(!membersElected(), "Votes already counted");
        require(getCurrentPhase() == Phase.Governance, "Call after election");
        require(maxCandidates > 0, "Empty batch");

        uint256 _term = electionTerm;
        address[] storage _list = candidateList[_term];
        uint256 _total = _list.length;
        uint256 _start = countedCandidates;
        uint256 _end = maxCandidates < _total - _start
            ? _start + maxCandidates
            : _total;

        uint256[N_MEMBERS] memory _ranking = ranking[_term]; // Rank in memory: storage writes cost far more
        for (uint256 i = _start; i < _end; i++) {
            address _candidate = _list[i];
            // More votes rank first. In case of a tie, the earliest registered candidate ranks first
            uint256 _entry = (uint256(
                candidateInfo[_term][_candidate].voteCount
            ) << 240) |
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
        ranking[_term] = _ranking;
        countedCandidates = _end;
        emit VotesCounted(_end, _total);

        if (_end < _total) return false;

        governingTerm = _term; // From here on, the new members replace the previous TG, if any
        for (uint8 i = 0; i < N_MEMBERS; i++) {
            _member(_memberAt(i)).memberID = i + 1;
        }

        LeaderId = 0;
        leaderAddress = address(0);
        _nextLeader(); // Highest voted member

        emit ElectionResults(getElectionResults(), leaderAddress);
        return true;
    }

    event VotesCounted(uint256 countedCandidates, uint256 totalCandidates);
    event ElectionResults(address[N_MEMBERS] members, address firstLeader);

    /// @notice The members of the current TG, from the most to the fewest votes. Member IDs are the positions + 1.
    function getElectionResults()
        public
        view
        returns (address[N_MEMBERS] memory members)
    {
        require(governingTerm > 0, "Votes not counted yet");
        for (uint256 i = 0; i < N_MEMBERS; i++) members[i] = _memberAt(i);
    }

    function _memberAt(uint256 position) private view returns (address) {
        return address(uint160(ranking[governingTerm][position])); // The lowest 160 bits
    }

    function changeLeader() external {
        require(leaderAddress != address(0), "No leader yet");
        require(
            block.timestamp >= _member(leaderAddress).leaderAt + LEAD_PERIOD,
            "Current leader's term not finished"
        );
        require(_nextLeader(), "Every member has led");
        emit LeadershipChanged(leaderAddress);
    }

    /// @dev Moves to the next member who has never led. Returns false if there is none
    function _nextLeader() private returns (bool) {
        for (uint256 i = LeaderId; i < N_MEMBERS; i++) {
            address _next = _memberAt(i);
            if (hasLed[_next]) continue;
            hasLed[_next] = true;
            leaderAddress = _next;
            LeaderId = i + 1; // Member IDs start at 1
            _member(_next).leaderAt = block.timestamp;
            return true;
        }
        return false;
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
            _isMember(msg.sender),
            "Only members can propose proposals"
        );
        require(
            _member(msg.sender).activeProposal == 0,
            "Has an active proposal"
        );

        uint256 proposalId = proposals.length;
        _member(msg.sender).activeProposal = uint32(proposalId);

        proposals.push(); // Push empty proposal first
        Proposal storage newProposal = proposals[proposalId];

        newProposal.proposer = msg.sender;
        newProposal.term = governingTerm;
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
            _isMember(msg.sender),
            "Only members can vote"
        );
        require(proposalId < proposals.length, "Invalid proposal ID");

        Proposal storage proposal = proposals[proposalId];
        require(!proposal.withdrawn, "Proposal withdrawn");
        require(proposal.term == governingTerm, "Proposal lapsed");

        require(!memberVoted[msg.sender][proposalId], "Already voted");
        memberVoted[msg.sender][proposalId] = true;

        proposal.yesVotes++;

        emit ProposalVoted(proposalId, msg.sender);

        if (proposal.yesVotes >= SUPER_MAJORITY && proposal.ratifiedAt == 0) {
            emit ProposalPassed(proposalId);
            proposal.ratifiedAt = block.timestamp;
            _member(proposal.proposer).activeProposal = 0;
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
        candidateInfo[proposal.term][msg.sender].activeProposal = 0;
        emit ProposalWithdrawn(proposalId);
    }

    event ProposalWithdrawn(uint256 indexed proposalId);

    /**
     * @notice Make one payment of a ratified proposal. Any member may call this, and so choose the order of the
     * payments if the treasury cannot cover them all. If it fails (e.g. the treasury is short or the recipient
     * rejects it), it can be retried later, and the other payments are not affected.
     * @param paymentIndex Position of the payment in getPayments(proposalId), starting at 0
     */
    function executePayment(uint256 proposalId, uint256 paymentIndex) external {
        require(_isMember(msg.sender), "Only members can pay");
        require(proposalId < proposals.length, "Invalid proposal ID");
        Proposal storage proposal = proposals[proposalId];
        require(proposal.ratifiedAt > 0, "Not ratified");
        require(paymentIndex < proposal.payments.length, "Invalid payment");
        require(!paymentMade[proposalId][paymentIndex], "Already paid");

        uint256 amount = proposal.payments[paymentIndex].amount;
        address recipient = proposal.payments[paymentIndex].recipient;

        // Recorded before sending, so a recipient calling back cannot be paid twice. A failure below undoes it
        paymentMade[proposalId][paymentIndex] = true;
        _send(recipient, amount);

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
    // Each TG votes on the rate anew: governingTerm => ...
    mapping(uint256 => MemberRate[N_MEMBERS]) public sortedRates;
    mapping(uint256 => mapping(address => uint8)) public memberRank;
    mapping(uint256 => uint8) public rateVotes; // Members who have proposed a rate

    struct Loan {
        uint256 principal;
        uint256 interest; // Interest earned until the last transaction. It does not earn interest itself
        uint256 rateSum; // Value of _rateSum() at the last transaction
    }
    mapping(address => Loan) private loans;
    uint256 private pastRateSum; // Sum of (rate * seconds) until the last rate change
    uint256 private rateChangedAt;

    // function treasuryReserve() public view returns (uint256) {
    //     return address(this).balance;
    // }

    function proposeRate(uint256 newRate) external returns (uint8 newRank) {
        require(
            _isMember(msg.sender),
            "Only members can propose"
        );
        require(newRate <= 5000, "Rate > 50%"); // Max 50% APR in basis points

        MemberRate[N_MEMBERS] storage rates = sortedRates[governingTerm];
        mapping(address => uint8) storage ranks = memberRank[governingTerm];
        uint8 noRates = N_MEMBERS - rateVotes[governingTerm];
        uint256 oldRate;
        uint8 oldRank = ranks[msg.sender];
        uint8 rank;

        if (oldRank == 0 && noRates > 0) {
            // rates[0].member != msg.sender
            rateVotes[governingTerm]++;
            oldRate = 0;
            rank = noRates - 1;
        } else {
            oldRate = rates[oldRank].rate;
            rank = oldRank;
        }

        if (newRate == oldRate) {
            if (newRate == 0) {
                rates[rank].member = msg.sender;
                ranks[msg.sender] = rank;
                return rank;
            } else return oldRank;
        }

        if (newRate > oldRate) {
            // Push rates down
            while (
                rank < N_MEMBERS - 1 && newRate > rates[rank + 1].rate
            ) {
                rates[rank] = rates[rank + 1];
                ranks[rates[rank].member] = rank;
                rank++;
            }
        } else {
            //(newRate < oldRate)
            // Push rates up
            while (rank > 0 && newRate < rates[rank - 1].rate) {
                rates[rank] = rates[rank - 1];
                ranks[rates[rank].member] = rank;
                rank--;
            }
        }

        rates[rank] = MemberRate({member: msg.sender, rate: newRate});
        ranks[msg.sender] = rank;

        emit MemberRateChanged(msg.sender, oldRate, oldRank, newRate, rank);

        // Check if median changes. The rate of the previous TG stays until half of the new members have voted
        if (
            rateVotes[governingTerm] >= MEDIAN_MEMBER &&
            currentRate != rates[MEDIAN_MEMBER].rate
        ) {
            pastRateSum = _rateSum();
            rateChangedAt = block.timestamp;
            currentRate = rates[MEDIAN_MEMBER].rate;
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

    /// @dev Sum of (rate * seconds) from the start until now
    function _rateSum() private view returns (uint256) {
        return pastRateSum + currentRate * (block.timestamp - rateChangedAt);
    }

    function _interest(Loan storage loan) private view returns (uint256) {
        return
            loan.interest +
            (loan.principal * (_rateSum() - loan.rateSum)) /
            (10_000 * 365 days); // Rates are annual, in basis points
    }

    /**
     * @notice Lend ETH to the treasury. The loan earns simple interest at the current rate, which changes when the
     * members' median vote changes. The lender can take it back at any time with withdrawLoan.
     */
    //   receive() external payable {
    function lend() external payable {
        Loan storage loan = loans[msg.sender];
        loan.interest = _interest(loan);
        loan.rateSum = _rateSum();
        loan.principal += msg.value;

        _recordTxn(int256(msg.value));
        emit LoanReceived(msg.sender, int256(msg.value));
    }

    event LoanReceived(address indexed lender, int256 amount);

    /**
     * @notice Take back a loan, in part or in full. Interest is paid before principal. If the treasury is short, the
     * call reverts and can be retried later.
     * @param amount Amount in wei, or type(uint256).max for the full balance
     */
    function withdrawLoan(uint256 amount) external {
        Loan storage loan = loans[msg.sender];
        uint256 interest = _interest(loan);
        if (amount == type(uint256).max) amount = loan.principal + interest;
        require(amount > 0, "Nothing to withdraw");
        require(amount <= loan.principal + interest, "Amount > balance");

        // Recorded before sending, so a lender calling back cannot be paid twice
        if (amount <= interest) {
            loan.interest = interest - amount;
        } else {
            loan.interest = 0;
            loan.principal -= amount - interest;
        }
        loan.rateSum = _rateSum();
        _recordTxn(-int256(amount));
        _send(msg.sender, amount);
        emit LoanRepaid(msg.sender, amount);
    }

    event LoanRepaid(address indexed lender, uint256 amount);

    function _recordTxn(int256 amount) private {
        LenderTxns[msg.sender].push(
            Txn({amount: amount, txnTime: block.timestamp, rate: currentRate})
        );
    }

    /// @notice The caller's outstanding loan, including interest
    function getBalance() external view returns (uint256) {
        Loan storage loan = loans[msg.sender];
        return loan.principal + _interest(loan);
    }
}

contract Referendum is SharedStorage {
    uint256 public constant GOV_LENGTH = 10 weeks;
    uint256 public constant REFERENDUM_DURATION = 1 days;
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
    uint256 public firstDraftId; // First draft of the current TG. Earlier drafts belong to replaced TGs

    mapping(bytes32 => address[REQUIRED_REG]) public voterRegistrars; // The registrars for each voter hash
    mapping(address => uint256) public referendumVoteTime;
    // 0:not registered, 1:registered once, 2: registered twice, time:voted at timestamp
    mapping(address => address) private firstRegistrar; // The first registrar of each voter address

    uint32 public referendumVoterCount; // Voters registered by 2 registrars
    uint256 public ratifiedConstitutionId;

    // Each TG approves its own registrars: governingTerm => ...
    mapping(uint256 => mapping(address => mapping(address => int8)))
        private memberRegistrar; // member => registrar => vote (-1, 0, 1)
    mapping(uint256 => mapping(address => int256)) public registrarScore; // registrar => (approvals - disapprovals)
    mapping(uint256 => mapping(address => uint256)) private memberApprovalCount; // count of nonzero votes per member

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
        require(_isMember(msg.sender), "Not a member");
        require(
            _member(msg.sender).submittedDraft == 0,
            "Already submitted"
        );
        require(getCurrentPhase() == Phase.Governance, "Wrong phase");
        require(
            block.timestamp <= electionEnd + GOV_LENGTH,
            "Draft period ended"
        );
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
        _member(msg.sender).submittedDraft = uint16(draftId);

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
        require(_isMember(msg.sender), "Not a member");
        require(vote >= -1 && vote <= 1, "Vote must be -1, 0, or 1");

        int8 oldVote = memberRegistrar[governingTerm][msg.sender][registrar];
        if (oldVote == 0 && vote != 0) {
            require(
                memberApprovalCount[governingTerm][msg.sender] < MAX_APPROVALS,
                "Max votes reached"
            );
            memberApprovalCount[governingTerm][msg.sender]++;
        } else if (oldVote != 0 && vote == 0) {
            memberApprovalCount[governingTerm][msg.sender]--;
        }

        memberRegistrar[governingTerm][msg.sender][registrar] = vote;
        registrarScore[governingTerm][registrar] += (vote - oldVote);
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
            registrarScore[governingTerm][msg.sender] >= REQUIRED_SCORE,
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
        require(referendumEnd == 0, "Referendum already started");
        require(getCurrentPhase() == Phase.Governance, "Wrong phase");
        require(
            electionEnd + GOV_LENGTH < block.timestamp,
            "Cannot start referendum yet"
        );
        require(
            constitutionDrafts.length - firstDraftId >= MIN_DRAFTS,
            "Not enough drafts"
        );
        require(referendumVoterCount >= MIN_VOTERS, "Not enough voters");
        referendumEnd = block.timestamp + REFERENDUM_DURATION;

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
            referendumVoteTime[msg.sender] >= REQUIRED_REG && // Registered twice
                referendumVoteTime[msg.sender] <
                referendumEnd - REFERENDUM_DURATION, // Not voted in this referendum
            "Voted or Not registered"
        );

        bool[] memory votedForDrafts = new bool[](constitutionDrafts.length);

        for (uint256 i = 0; i < _drafts.length; i++) {
            uint256 _draftId = _drafts[i];
            require(
                _draftId >= firstDraftId && _draftId < constitutionDrafts.length,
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
        if (ratifiedConstitutionId < firstDraftId) {
            require(
                referendumEnd > 0 && referendumEnd < block.timestamp,
                "Call after Referendum"
            );
            require(_recordResult(), "No votes cast");
        }
        return (
            ratifiedConstitutionId,
            constitutionDrafts[ratifiedConstitutionId]
        );
    }

    /// @dev Ratifies the winner of the referendum that ended. Returns false if nobody voted
    function _recordResult() private returns (bool) {
        uint256 _winningDraftId;
        uint256 _maxVotes = 0;

        for (uint256 i = firstDraftId; i < constitutionDrafts.length; i++) {
            if (constitutionDrafts[i].voteCount > _maxVotes) {
                _maxVotes = constitutionDrafts[i].voteCount;
                _winningDraftId = i;
            }
        }
        if (_winningDraftId == 0) return false;

        ratifiedConstitutionId = _winningDraftId; // Supersedes the result of any earlier referendum
        emit ConstitutionRatified(
            _winningDraftId,
            constitutionDrafts[_winningDraftId]
        );
        return true;
    }

    /// @dev Prepares for the drafts and referendum of the next TG
    function _resetReferendum() internal {
        if (referendumEnd > 0 && ratifiedConstitutionId < firstDraftId) {
            _recordResult(); // In case nobody asked for the result yet
        }
        referendumEnd = 0;
        firstDraftId = constitutionDrafts.length;
    }

    event ConstitutionRatified(
        uint256 indexed winningProposalId,
        ConstitutionDraft ratifiedConstitution
    );
}

// contract Elections is SharedStorage {}

/// @author Dr. Daniel Armani
contract SmartConstitution is Formation, Governance, Referendum, Finance {
    uint256 public constant TG_DEADLINE = 24 weeks;
    uint256 public immutable startTime;
    address public immutable coalition; // Appoints the Neutral Registrars (README vi.1)

    /// @dev The deployer acts for the International Coalition, so deploy from an account it controls
    constructor(
        address[NEUTRAL_REGISTRARS] memory _neutralAgents,
        string memory _interimConstitution
    ) {
        coalition = msg.sender;
        startTime = block.timestamp;
        _startElection(_neutralAgents);

        // proposals[0] is this Interim Constitution
        Proposal storage _proposal = proposals.push();
        _proposal.proposer = msg.sender;
        _proposal.provisions = _interimConstitution;
        _proposal.ratifiedAt = startTime;
        _proposal.withdrawn = false;
        _proposal.yesVotes = N_MEMBERS;

        // constitutionDrafts[0] is reserved, as ID 0 means "none"
        constitutionDrafts.push();
        firstDraftId = 1;
    }

    /**
     * @notice Replace a TG that did not fulfill its duties within 24 weeks (README iv). The coalition appoints three
     * new registrars, and a new election starts. The current TG stays in office until the votes are counted.
     * @dev Whether the duties are fulfilled is partly off-chain (e.g. national elections), so the coalition decides.
     */
    function replaceGovernment(
        address[NEUTRAL_REGISTRARS] calldata _newAgents
    ) external {
        require(msg.sender == coalition, "Only the coalition");
        Phase phase = getCurrentPhase();
        require(
            phase == Phase.Governance || phase == Phase.Ratification,
            "Election or referendum in progress"
        );
        require(
            block.timestamp > electionEnd + TG_DEADLINE,
            "TG still has time"
        );
        _resetReferendum();
        _startElection(_newAgents);
    }
}
