// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @title OpenSignal
/// @notice Onchain posts, replies and paid likes, with OSGN staking rewards funded by World promotions.
/// @dev Token amounts use 18 decimals. Rates are in basis points and timestamps are Unix seconds.
contract OpenSignal {
    uint256 public constant UNIT = 1e18;
    uint256 public constant MAX_SUPPLY = 1_000_000_000 * UNIT;
    uint256 public constant INITIAL_GRANT = 5_000 * UNIT;
    uint256 public constant MAX_CLAIMS = 200_000;
    /// @notice Maximum principal across all stakes, including stakes in the waiting period.
    uint256 public constant STAKE_CAP = MAX_SUPPLY / 2;
    uint256 public constant WAIT = 1 days;
    // Fixed-point scale for rewards per unit of eligible principal.
    uint256 public constant Q = 1e36;
    uint256 public constant BPS = 10_000;
    uint16 public constant PASSIVE_CAP = uint16(BPS);
    // Budget for four cold storage writes, balance checks and mint events.
    uint256 private constant INITIAL_GRANT_GAS_RESERVE = 115_000;
    uint256 private constant TIME_SPACE = 1 << 64;

    enum RegistrationOutcome {
        AlreadyClaimed,
        SupplyExhausted,
        NotDirectEOA,
        ZeroGasPrice,
        InsufficientNativeBalance,
        Minted
    }
    enum Result {
        ProtocolDeployed,
        InitialTokensMinted,
        BindingSet,
        BindingChanged,
        BindingCleared,
        BindingNormalizedToNone,
        BindingUnchanged,
        PostCreated,
        CommentCreated,
        BodyPartAppended,
        LikeRecorded,
        LikeRevenueClaimedAndClosed,
        FeesSettled,
        WorldPostPromoted,
        StakeCreated,
        RewardsClaimed,
        NoPayableRewards,
        StakeRedeemed,
        StakeRedeemedWithRewards,
        HistoricalRewardsAssigned,
        // Older clients decode Result by ordinal. Keep 20 through 26 reserved.
        Reserved20,
        Reserved21,
        Reserved22,
        Reserved23,
        Reserved24,
        Reserved25,
        Reserved26,
        TransferCompleted,
        DelegatedTransferCompleted,
        AllowanceSet
    }
    enum Operation {
        Like,
        Comment,
        World
    }
    enum PriceMode {
        LikeFixed,
        ParentFee,
        WorldDynamic
    }
    enum Availability {
        Available,
        MissingContent,
        Closed,
        DuplicateLike,
        DuplicatePromotion
    }
    enum IndexKind {
        AuthorPosts,
        AuthorComments,
        Children,
        Likers,
        LikedContent,
        ReceivedLikes,
        ReceivedComments,
        World
    }

    struct ProfileInput {
        string nickname;
        string avatar;
        string bio;
        bytes extra;
    }
    struct Binding {
        address recipient;
        // Platform share of like and reply fees, in bps.
        uint16 feeBps;
        // Flat fee in OSGN base units, charged on top of the World base fee.
        uint256 worldFlatFee;
    }
    struct Content {
        address author;
        uint8 kind;
        uint256 authorSequence;
        bytes32 parentId;
        bytes32 rootId;
        uint256 commentFee;
        Binding platform;
        uint256 partCount;
        uint256 bodyBytes;
        uint256 replyCount;
        uint256 likeCount;
        uint256 claimableLikes;
        bool likesClosed;
    }
    struct FeeQuote {
        uint256 baseFee;
        // World promotions use a flat fee, so activeBps stays zero.
        uint256 activeFee;
        uint256 passiveShare;
        uint256 authorNet;
        uint256 totalFee;
        uint256 rewardPoolAmount;
        address activeRecipient;
        uint16 activeBps;
        address passiveRecipient;
        uint16 passiveBps;
        uint256 quotedAt;
        PriceMode priceMode;
        Availability availability;
        bool sufficientBalance;
    }
    struct WorldEntry {
        bytes32 contentId;
        address promoter;
        uint256 baseFee;
        Binding authorPlatform;
        uint256 platformShare;
        uint256 totalFee;
    }
    struct IndexItem {
        bytes32 id;
        address account;
    }
    // postIds is append-only. The authors array tracks current membership.
    struct PlatformIndex {
        bytes32[] postIds;
        address[] authors;
    }
    // The cumulative index can span two words. An open stake's unpaid delta fits in one.
    struct IndexValue {
        uint256 high;
        uint256 low;
    }
    struct Checkpoint {
        uint64 time;
        IndexValue value;
    }
    struct StakePosition {
        uint256 stakeId;
        uint256 amount;
        uint64 stakedAt;
        uint64 eligibleAt;
        address prev;
        address next;
        bool initialized;
        IndexValue baseline;
    }
    struct Pending {
        uint256 ordinaryPayable;
        uint256 bookedHistorical;
        uint256 virtualHistorical;
        uint256 remainderScaled;
        uint256 totalPayable;
    }
    struct PoolState {
        uint256 principal;
        uint256 eligiblePrincipal;
        uint256 waitingPrincipal;
        uint256 likeLiability;
        uint256 rewardEscrow;
        uint256 unassignedHistorical;
        uint256 assignedHistorical;
        uint256 ordinaryLiabilityScaled;
        uint256 precisionReserveScaled;
        uint256 contractBalance;
        address historicalWinner;
        IndexValue cumulativeIndex;
    }

    string public constant name = "OpenSignal";
    string public constant symbol = "OSGN";
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    uint256 public successfulInitialClaims;
    /// @notice Original deployer. This address has no admin privileges.
    address public owner;
    mapping(address account => uint256 available) public balanceOf;
    mapping(address holder => mapping(address spender => uint256 remaining)) public allowance;
    mapping(address => ProfileInput) private profiles;
    /// @notice True once the account has received its initial OSGN grant.
    mapping(address account => bool minted) public hasMinted;
    mapping(address => Binding) private bindings;
    /// @notice Next nonce for the user's platform binding authorization.
    mapping(address user => uint256 nonce) public bindingNonces;
    bytes32 private constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 private constant BINDING_TYPEHASH =
        keccak256(
            "PlatformBinding(address platform,address user,uint256 feeBps,uint256 worldFlatFee,uint256 nonce,uint256 deadline)"
        );
    uint256 private constant MAX_SIGNATURE_S =
        0x7fffffffffffffffffffffffffffffff5d576e7357a4501ddfe92f46681b20a0;
    bytes4 private constant ERC1271_MAGIC = 0x1626ba7e;
    mapping(bytes32 => Content) private contents;
    mapping(bytes32 => string) private titles;
    mapping(bytes32 => mapping(uint256 => string)) private bodyParts;
    mapping(bytes32 => mapping(address => bool)) private liked;
    mapping(IndexKind => mapping(bytes32 => IndexItem[])) private lists;
    WorldEntry[] private world;
    /// @notice World index plus one. Zero means the content has never been promoted.
    mapping(bytes32 contentId => uint256 entryIndexPlusOne) public getWorldEntryIndexPlusOne;
    bool public hasWorldPost;
    uint256 public lastWorldPostAt;
    uint256 private likeDebt;

    // Every stake has the same wait, so insertion order sorts by (eligibleAt, stakeId).
    mapping(address => StakePosition) private positions;
    address private firstStake;
    address private lastStake;
    uint256 private lastStakeId;
    mapping(uint256 => uint256) private principalTree;
    Checkpoint[] private checkpoints;
    IndexValue private cumulative;
    mapping(address => uint256) private personalRemainder;
    mapping(address => uint256) private historical;
    uint256 public totalPrincipal;
    uint256 private rewardEscrow;
    uint256 private unassigned;
    uint256 private assigned;
    uint256 private ordinaryScaled;
    uint256 private reserveScaled;
    mapping(address platform => PlatformIndex) private platformIndexes;
    // Slot zero is valid. Check the binding before using this index.
    mapping(address author => uint256 index) private platformAuthorIndex;

    error InsufficientRegistrationGas(uint256 available, uint256 required);
    error InvalidNickname(uint256 byteLength);
    error InvalidUTF8(uint256 byteOffset);
    error EmptyBody(uint256 byteLength);
    error UnexpectedNativeValue(uint256 supplied);
    error UnknownSelector(bytes4 selector);
    error ContentNotFound(bytes32 contentId);
    error ContentIdCollision(bytes32 contentId);
    error NotContentAuthor(bytes32 contentId, address caller);
    error InvalidAppendNumber(uint256 expected, uint256 supplied);
    error AlreadyLiked(bytes32 contentId, address payer);
    error LikesClosed(bytes32 contentId);
    error NoLikeRevenue(bytes32 contentId);
    error AlreadyPromoted(bytes32 contentId, uint256 entryIndexPlusOne);
    error DeadlineExpired(uint256 deadline, uint256 currentTime);
    error TotalFeeExceedsMax(uint256 required, uint256 maximum);
    error InsufficientTokenBalance(address payer, uint256 required, uint256 available);
    error InvalidStakeAmount(uint256 supplied);
    error AlreadyStaked(address account, uint256 stakeId);
    error NoStake(address account);
    error StakeCapExceeded(uint256 supplied, uint256 remaining);
    error TimeKeyOutOfRange(uint256 timestamp);
    error InvalidPageLimit(uint256 supplied);
    error InvalidCursor(uint256 supplied, uint256 length);
    error IndexOutOfBounds(uint256 index, uint256 length);
    error IssuanceInvariantBroken(uint256 supply, uint256 claims);
    error ERC20InsufficientBalance(address sender, uint256 balance, uint256 needed);
    error ERC20InsufficientAllowance(address spender, uint256 allowanceAmount, uint256 needed);
    error ERC20InvalidSender(address sender);
    error ERC20InvalidReceiver(address receiver);
    error ERC20InvalidSpender(address spender);
    error InvalidPlatformBinding(address platform, uint256 feeBps);
    error FeeTotalOverflow(uint256 baseFee, uint256 worldFlatFee);
    error InvalidBindingNonce(uint256 expected, uint256 supplied);
    error InvalidPlatformSignature(address platform);
    error NotBoundPlatform(address user, address caller);

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed holder, address indexed spender, uint256 value);
    event ProtocolDeployed(
        address indexed operator,
        address indexed protocol,
        address initialOwner,
        Result result
    );
    event TokenTransferred(
        address indexed operator,
        address indexed token,
        address from,
        address to,
        uint256 amount,
        Result result
    );
    event TokenTransferredFrom(
        address indexed operator,
        address indexed token,
        address from,
        address to,
        uint256 amount,
        Result result
    );
    event TokenApprovalSet(
        address indexed operator,
        address indexed token,
        address indexed spender,
        uint256 amount,
        Result result
    );
    event ProfileUpdated(
        address indexed operator,
        address indexed account,
        RegistrationOutcome result,
        bool firstRegistration,
        uint256 mintedAmount
    );
    event InitialTokensMinted(
        address indexed operator,
        address indexed account,
        uint256 amount,
        uint256 claimNumber,
        Result result
    );
    event PlatformBindingUpdated(
        address indexed operator,
        address indexed account,
        Binding previous,
        Binding current,
        Result result
    );
    event ContentCreated(
        address indexed operator,
        bytes32 indexed contentId,
        bytes32 indexed parentId,
        address author,
        uint8 kind,
        uint256 authorSequence,
        address platformRecipientAtCreation,
        uint16 passiveFeeBpsAtCreation,
        uint256 worldFlatFeeAtCreation,
        Result result
    );
    event ContentBodyAppended(
        address indexed operator,
        bytes32 indexed contentId,
        uint256 appendNumber,
        uint256 addedBytes,
        uint256 newTotalBytes,
        Result result
    );
    event Liked(
        address indexed operator,
        bytes32 indexed contentId,
        address indexed author,
        uint256 newNetRevenue,
        Result result
    );
    event LikeRevenueClaimed(
        address indexed operator,
        bytes32 indexed contentId,
        uint256 amount,
        Result result
    );
    event ServiceFeesSettled(
        address indexed operator,
        bytes32 indexed targetId,
        Operation indexed operation,
        FeeQuote fees,
        Result result
    );
    event WorldPromoted(
        address indexed operator,
        bytes32 indexed contentId,
        uint256 indexed entryId,
        PriceMode mode,
        uint256 eligiblePrincipal,
        uint256 totalFee,
        Result result
    );
    event Staked(
        address indexed operator,
        address indexed account,
        uint256 indexed stakeId,
        uint256 principal,
        uint256 eligibleAt,
        Result result
    );
    event Unstaked(
        address indexed operator,
        address indexed account,
        uint256 indexed stakeId,
        uint256 principalReturned,
        uint256 rewardPaid,
        Result result
    );
    event RewardsClaimed(
        address indexed operator,
        address indexed account,
        uint256 indexed stakeId,
        uint256 rewardPaid,
        Result result
    );
    event HistoricalRewardsAssigned(
        address indexed operator,
        address indexed winner,
        uint256 indexed stakeId,
        uint256 amount,
        Result result
    );
    constructor() {
        owner = msg.sender;
        emit ProtocolDeployed(msg.sender, address(this), owner, Result.ProtocolDeployed);
    }

    receive() external payable {
        revert UnexpectedNativeValue(msg.value);
    }

    fallback() external payable {
        if (msg.value != 0) revert UnexpectedNativeValue(msg.value);
        revert UnknownSelector(msg.sig);
    }

    function _move(address from, address to, uint256 amount) private {
        if (from == address(0)) revert ERC20InvalidSender(from);
        if (to == address(0)) revert ERC20InvalidReceiver(to);
        uint256 available = balanceOf[from];
        if (amount > available) revert ERC20InsufficientBalance(from, available, amount);
        balanceOf[from] = available - amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
    }

    /// @notice Transfers OSGN. Direct transfers to this contract revert.
    function transfer(address to, uint256 amount) external returns (bool success) {
        if (to == address(this)) revert ERC20InvalidReceiver(to);
        _move(msg.sender, to, amount);
        emit TokenTransferred(msg.sender, address(this), msg.sender, to, amount, Result.TransferCompleted);
        return true;
    }

    function approve(address spender, uint256 amount) external returns (bool success) {
        if (spender == address(0)) revert ERC20InvalidSpender(spender);
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        emit TokenApprovalSet(msg.sender, address(this), spender, amount, Result.AllowanceSet);
        return true;
    }

    /// @notice Transfers OSGN using the caller's allowance. Direct transfers to this contract revert.
    /// @dev An allowance of type(uint256).max is never decremented.
    function transferFrom(address from, address to, uint256 amount) external returns (bool success) {
        if (to == address(this)) revert ERC20InvalidReceiver(to);
        uint256 approved = allowance[from][msg.sender];
        if (approved < amount) revert ERC20InsufficientAllowance(msg.sender, approved, amount);
        if (approved != type(uint256).max) allowance[from][msg.sender] = approved - amount;
        _move(from, to, amount);
        emit TokenTransferredFrom(
            msg.sender,
            address(this),
            from,
            to,
            amount,
            Result.DelegatedTransferCompleted
        );
        return true;
    }

    // Reject overlong UTF-8, surrogate code points and values above U+10FFFF.
    function _validateText(string calldata value) private pure {
        bytes calldata raw = bytes(value);
        uint256 i;
        while (i < raw.length) {
            uint8 lead = uint8(raw[i]);
            if (lead < 0x80) {
                ++i;
                continue;
            }
            if (lead < 0xc2 || lead > 0xf4) revert InvalidUTF8(i);
            uint256 width = lead < 0xe0
                ? 2
                : lead < 0xf0
                    ? 3
                    : 4;
            if (raw.length - i < width) revert InvalidUTF8(i);
            uint8 second = uint8(raw[i + 1]);
            if (
                (lead == 0xe0 && second < 0xa0) ||
                (lead == 0xed && second >= 0xa0) ||
                (lead == 0xf0 && second < 0x90) ||
                (lead == 0xf4 && second >= 0x90)
            ) revert InvalidUTF8(i + 1);
            for (uint256 offset = 1; offset < width; ++offset) {
                if ((uint8(raw[i + offset]) & 0xc0) != 0x80) revert InvalidUTF8(i + offset);
            }
            i += width;
        }
    }

    /// @notice Saves the profile and mints the initial grant if the caller qualifies.
    /// @return result Grant outcome for this call. A saved profile does not imply a successful mint.
    function setProfile(
        ProfileInput calldata input
    ) external returns (RegistrationOutcome result, bool firstRegistration, uint256 mintedAmount) {
        if (bytes(input.nickname).length == 0) revert InvalidNickname(0);
        _validateText(input.nickname);
        _validateText(input.avatar);
        _validateText(input.bio);
        address account = msg.sender;
        firstRegistration = bytes(profiles[account].nickname).length == 0;
        profiles[account] = input;
        if (hasMinted[account]) result = RegistrationOutcome.AlreadyClaimed;
        else if (totalSupply == MAX_SUPPLY) result = RegistrationOutcome.SupplyExhausted;
        else if (account != tx.origin) result = RegistrationOutcome.NotDirectEOA;
        else {
            bool funded = account.balance >= 0.001 ether;
            if (funded) {
                // Gas estimation may use a zero gas price. Reserve gas for the mint before taking that branch.
                uint256 available = gasleft();
                if (available < INITIAL_GRANT_GAS_RESERVE) {
                    revert InsufficientRegistrationGas(available, INITIAL_GRANT_GAS_RESERVE);
                }
            }
            if (tx.gasprice == 0) result = RegistrationOutcome.ZeroGasPrice;
            else if (!funded) result = RegistrationOutcome.InsufficientNativeBalance;
            else {
                if (
                    successfulInitialClaims >= MAX_CLAIMS ||
                    totalSupply != successfulInitialClaims * INITIAL_GRANT
                ) revert IssuanceInvariantBroken(totalSupply, successfulInitialClaims);
                result = RegistrationOutcome.Minted;
                hasMinted[account] = true;
                ++successfulInitialClaims;
                mintedAmount = INITIAL_GRANT;
                totalSupply += mintedAmount;
                balanceOf[account] += mintedAmount;
                emit Transfer(address(0), account, mintedAmount);
                emit InitialTokensMinted(
                    account,
                    account,
                    mintedAmount,
                    successfulInitialClaims,
                    Result.InitialTokensMinted
                );
            }
        }
        emit ProfileUpdated(account, account, result, firstRegistration, mintedAmount);
    }

    function getProfile(
        address account
    ) external view returns (ProfileInput memory profile, Binding memory platform) {
        return (profiles[account], bindings[account]);
    }

    function getRegistrationStatus(
        address account
    ) external view returns (bool registered, bool minted, uint256 grantAmount, uint256 remainingClaims) {
        return (
            bytes(profiles[account].nickname).length != 0,
            hasMinted[account],
            INITIAL_GRANT,
            MAX_CLAIMS - successfulInitialClaims
        );
    }

    /// @notice A nonzero recipient is a valid binding even when both fees are zero.
    function getPlatformBinding(address account) external view returns (bool bound, Binding memory platform) {
        platform = bindings[account];
        bound = platform.recipient != address(0);
    }

    /// @notice EIP-712 domain separator for platform binding signatures.
    function bindingDomainSeparator() public view returns (bytes32 separator) {
        return
            keccak256(
                abi.encode(
                    DOMAIN_TYPEHASH,
                    keccak256(bytes(name)),
                    keccak256("1"),
                    block.chainid,
                    address(this)
                )
            );
    }

    /// @dev EOAs must supply a 65-byte low-s signature. Contract wallets use ERC-1271.
    function _validPlatformSignature(
        address platform,
        bytes32 digest,
        bytes calldata signature
    ) private view returns (bool) {
        if (platform.code.length == 0) {
            if (signature.length != 65) return false;
            bytes32 r = bytes32(signature[:32]);
            bytes32 s = bytes32(signature[32:64]);
            uint8 v = uint8(signature[64]);
            if (uint256(s) > MAX_SIGNATURE_S || (v != 27 && v != 28)) return false;
            return ecrecover(digest, v, r, s) == platform;
        }
        bytes memory input = abi.encodeWithSelector(ERC1271_MAGIC, digest, signature);
        bool valid;
        // Copy one ABI word. A wallet can return more data than the magic value requires.
        assembly ("memory-safe") {
            let ok := staticcall(gas(), platform, add(input, 32), mload(input), 0, 32)
            valid := and(and(ok, iszero(lt(returndatasize(), 32))), eq(mload(0), shl(224, 0x1626ba7e)))
        }
        return valid;
    }

    /// @notice Binds the caller to a platform on the terms signed by that platform.
    /// @param feeBps Platform share of fees on likes and replies to the caller's content.
    /// @param worldFlatFee Additional OSGN base units charged per World promotion.
    function setPlatformBinding(
        address platform,
        uint256 feeBps,
        uint256 worldFlatFee,
        uint256 nonce,
        uint256 deadline,
        bytes calldata signature
    ) external returns (Result result, Binding memory current) {
        if (platform == address(0) || platform == address(this) || feeBps > PASSIVE_CAP)
            revert InvalidPlatformBinding(platform, feeBps);
        if (block.timestamp > deadline) revert DeadlineExpired(deadline, block.timestamp);
        uint256 expected = bindingNonces[msg.sender];
        if (nonce != expected) revert InvalidBindingNonce(expected, nonce);
        bytes32 payload = keccak256(
            abi.encode(BINDING_TYPEHASH, platform, msg.sender, feeBps, worldFlatFee, nonce, deadline)
        );
        bytes32 digest = keccak256(abi.encodePacked(hex"1901", bindingDomainSeparator(), payload));
        if (!_validPlatformSignature(platform, digest, signature)) revert InvalidPlatformSignature(platform);

        Binding memory previous = bindings[msg.sender];
        current = Binding(platform, uint16(feeBps), worldFlatFee);
        if (previous.recipient == address(0)) result = Result.BindingSet;
        else if (
            platform == previous.recipient &&
            feeBps == previous.feeBps &&
            worldFlatFee == previous.worldFlatFee
        ) result = Result.BindingUnchanged;
        else result = Result.BindingChanged;
        bindingNonces[msg.sender] = expected + 1;
        _updatePlatformMembership(msg.sender, previous.recipient, platform);
        bindings[msg.sender] = current;
        emit PlatformBindingUpdated(msg.sender, msg.sender, previous, current, result);
    }

    /// @notice Clears the caller's binding and consumes the current nonce, even if already unbound.
    function clearPlatformBinding() external returns (Result result, Binding memory current) {
        return _clearBinding(msg.sender);
    }

    /// @notice Allows the bound platform to revoke the user's binding.
    function revokePlatformBinding(address user) external returns (Result result, Binding memory current) {
        if (bindings[user].recipient != msg.sender || msg.sender == address(0))
            revert NotBoundPlatform(user, msg.sender);
        return _clearBinding(user);
    }

    function _clearBinding(address user) private returns (Result result, Binding memory current) {
        Binding memory previous = bindings[user];
        result = previous.recipient == address(0) ? Result.BindingUnchanged : Result.BindingCleared;
        ++bindingNonces[user];
        _updatePlatformMembership(user, previous.recipient, address(0));
        delete bindings[user];
        emit PlatformBindingUpdated(msg.sender, user, previous, current, result);
    }

    // Swap-and-pop keeps removal O(1). Roster order can change on unbind.
    function _updatePlatformMembership(address author, address previous, address current) private {
        if (previous == current) return;
        if (previous != address(0)) {
            address[] storage members = platformIndexes[previous].authors;
            uint256 index = platformAuthorIndex[author];
            uint256 last = members.length - 1;
            if (index != last) {
                address moved = members[last];
                members[index] = moved;
                platformAuthorIndex[moved] = index;
            }
            members.pop();
        }
        if (current == address(0)) {
            delete platformAuthorIndex[author];
        } else {
            address[] storage members = platformIndexes[current].authors;
            platformAuthorIndex[author] = members.length;
            members.push(author);
        }
    }

    function _key(address account) private pure returns (bytes32) {
        return bytes32(uint256(uint160(account)));
    }

    /// @notice Predicts a content ID from the author, kind and zero-based sequence.
    function computeContentId(
        address author,
        uint8 kind,
        uint256 authorSequence
    ) public pure returns (bytes32 contentId) {
        return keccak256(abi.encode(author, kind, authorSequence));
    }

    function _content(bytes32 id) private view returns (Content storage item) {
        item = contents[id];
        if (item.author == address(0)) revert ContentNotFound(id);
    }

    function _writePart(bytes32 id, Content storage item, string calldata part) private {
        uint256 size = bytes(part).length;
        if (size == 0) revert EmptyBody(0);
        _validateText(part);
        bodyParts[id][item.partCount++] = part;
        item.bodyBytes += size;
    }

    function _create(
        bytes32 parentId,
        string calldata part,
        uint256 commentFee
    ) private returns (bytes32 id) {
        uint8 kind = parentId == bytes32(0) ? 0 : 1;
        IndexKind listKind = kind == 0 ? IndexKind.AuthorPosts : IndexKind.AuthorComments;
        IndexItem[] storage authored = lists[listKind][_key(msg.sender)];
        uint256 seq = authored.length;
        id = computeContentId(msg.sender, kind, seq);
        if (id == 0 || contents[id].author != address(0)) revert ContentIdCollision(id);
        Content storage item = contents[id];
        item.author = msg.sender;
        item.kind = kind;
        item.authorSequence = seq;
        item.parentId = parentId;
        item.rootId = kind == 0 ? id : contents[parentId].rootId;
        item.commentFee = commentFee;
        // Later binding changes apply only to new content.
        Binding memory platform = bindings[msg.sender];
        item.platform = platform;
        _writePart(id, item, part);
        authored.push(IndexItem(id, address(0)));
        emit ContentCreated(
            msg.sender,
            id,
            parentId,
            msg.sender,
            kind,
            seq,
            platform.recipient,
            platform.feeBps,
            platform.worldFlatFee,
            kind == 0 ? Result.PostCreated : Result.CommentCreated
        );
    }

    /// @notice Publishes a root post. No fee, registration or token balance is required.
    function createPost(
        string calldata title,
        string calldata firstPart,
        uint256 commentFee
    ) external returns (Result result, bytes32 contentId) {
        _validateText(title);
        contentId = _create(0, firstPart, commentFee);
        titles[contentId] = title;
        address platform = contents[contentId].platform.recipient;
        if (platform != address(0)) {
            platformIndexes[platform].postIds.push(contentId);
        }
        return (Result.PostCreated, contentId);
    }

    /// @notice Replies to a post or comment and pays the parent author's net fee immediately.
    function createComment(
        bytes32 parentId,
        string calldata firstPart,
        uint256 ownCommentFee,
        uint256 maxTotalFee,
        uint256 deadline
    ) external returns (Result result, bytes32 contentId) {
        _settle(Operation.Comment, parentId, maxTotalFee, deadline);
        contentId = _create(parentId, firstPart, ownCommentFee);
        Content storage parent = contents[parentId];
        ++parent.replyCount;
        lists[IndexKind.Children][parentId].push(IndexItem(contentId, address(0)));
        lists[IndexKind.ReceivedComments][_key(parent.author)].push(IndexItem(contentId, msg.sender));
        return (Result.CommentCreated, contentId);
    }

    /// @notice Appends to the caller's content. appendNumber must equal the current partCount.
    function appendContentBody(
        bytes32 contentId,
        uint256 appendNumber,
        string calldata additionalContent
    ) external returns (Result result, uint256 newTotalBytes) {
        Content storage item = _content(contentId);
        if (msg.sender != item.author) revert NotContentAuthor(contentId, msg.sender);
        if (appendNumber != item.partCount) revert InvalidAppendNumber(item.partCount, appendNumber);
        _writePart(contentId, item, additionalContent);
        emit ContentBodyAppended(
            msg.sender,
            contentId,
            appendNumber,
            bytes(additionalContent).length,
            item.bodyBytes,
            Result.BodyPartAppended
        );
        return (Result.BodyPartAppended, item.bodyBytes);
    }

    function getContent(bytes32 contentId) external view returns (Content memory summary) {
        return _content(contentId);
    }

    /// @notice Platform and fee terms in effect when this item was published.
    function getContentPlatform(bytes32 contentId) external view returns (Binding memory snapshot) {
        return _content(contentId).platform;
    }

    /// @notice Root post title. Comments have an empty title.
    function getContentTitle(bytes32 contentId) external view returns (string memory title) {
        _content(contentId);
        return titles[contentId];
    }

    function getContentBodyPart(bytes32 contentId, uint256 index) external view returns (string memory part) {
        uint256 count = _content(contentId).partCount;
        if (index >= count) revert IndexOutOfBounds(index, count);
        return bodyParts[contentId][index];
    }

    /// @notice Returns the account's like status, whether likes are closed and the author's total unclaimed proceeds for this item.
    function getLikeStatus(
        bytes32 contentId,
        address account
    ) external view returns (bool hasLiked, bool closed, uint256 claimable) {
        Content storage item = _content(contentId);
        return (liked[contentId][account], item.likesClosed, item.claimableLikes);
    }

    /// @notice Pays 1 OSGN to like an item once. The author's share stays in escrow until claimed.
    function like(
        bytes32 contentId,
        uint256 maxTotalFee,
        uint256 deadline
    ) external returns (Result result, uint256 newNetRevenue) {
        FeeQuote memory q = _settle(Operation.Like, contentId, maxTotalFee, deadline);
        Content storage item = contents[contentId];
        liked[contentId][msg.sender] = true;
        ++item.likeCount;
        item.claimableLikes += q.authorNet;
        likeDebt += q.authorNet;
        lists[IndexKind.Likers][contentId].push(IndexItem(0, msg.sender));
        lists[IndexKind.LikedContent][_key(msg.sender)].push(IndexItem(contentId, address(0)));
        lists[IndexKind.ReceivedLikes][_key(item.author)].push(IndexItem(contentId, msg.sender));
        emit Liked(msg.sender, contentId, item.author, q.authorNet, Result.LikeRecorded);
        return (Result.LikeRecorded, q.authorNet);
    }

    /// @notice Withdraws all like revenue for this item and permanently closes it to new likes.
    function claimLikeRevenue(bytes32 contentId) external returns (Result result, uint256 paid) {
        Content storage item = _content(contentId);
        if (msg.sender != item.author) revert NotContentAuthor(contentId, msg.sender);
        paid = item.claimableLikes;
        if (paid == 0) revert NoLikeRevenue(contentId);
        item.claimableLikes = 0;
        item.likesClosed = true;
        likeDebt -= paid;
        _move(address(this), msg.sender, paid);
        emit LikeRevenueClaimed(msg.sender, contentId, paid, Result.LikeRevenueClaimedAndClosed);
        return (Result.LikeRevenueClaimedAndClosed, paid);
    }

    // Compute floor(amount * rate / BPS) without overflowing the intermediate product.
    function _fraction(uint256 amount, uint16 rate) private pure returns (uint256) {
        return (amount / BPS) * rate + ((amount % BPS) * rate) / BPS;
    }

    /// @notice World base fee for a given interval since the last promotion. The floor is 100 OSGN after 20 minutes.
    function quoteDynamicFeeAtElapsed(uint256 elapsed) public pure returns (uint256 baseFee) {
        if (elapsed >= 20 minutes) return 100 * UNIT;
        uint256 remaining = 20 minutes - elapsed;
        if (elapsed < 10 minutes) {
            return UNIT + (1_999 * UNIT * remaining ** 5) / (10 minutes) ** 5;
        }
        return 100 * UNIT + (1_900 * UNIT * remaining ** 5) / (10 minutes) ** 5;
    }

    // World sends the full base fee to stakers and pays the platform a flat fee on top.
    // Likes and replies split the base fee using the published item's binding.
    function _quote(Operation op, address payer, bytes32 id) private view returns (FeeQuote memory q) {
        Content storage item = contents[id];
        q.quotedAt = block.timestamp;
        if (item.author == address(0)) q.availability = Availability.MissingContent;
        if (op == Operation.World) {
            q.priceMode = PriceMode.WorldDynamic;
            q.baseFee = hasWorldPost ? quoteDynamicFeeAtElapsed(block.timestamp - lastWorldPostAt) : UNIT;
            if (getWorldEntryIndexPlusOne[id] != 0) q.availability = Availability.DuplicatePromotion;
            q.rewardPoolAmount = q.baseFee;
            q.activeRecipient = item.platform.recipient;
            q.activeFee = item.platform.worldFlatFee;
            if (q.activeFee > type(uint256).max - q.baseFee) revert FeeTotalOverflow(q.baseFee, q.activeFee);
        } else {
            if (op == Operation.Like) {
                q.priceMode = PriceMode.LikeFixed;
                q.baseFee = UNIT;
                if (item.likesClosed) q.availability = Availability.Closed;
                else if (liked[id][payer]) q.availability = Availability.DuplicateLike;
            } else {
                q.priceMode = PriceMode.ParentFee;
                q.baseFee = item.commentFee;
            }
            q.passiveRecipient = item.platform.recipient;
            q.passiveBps = item.platform.feeBps;
            q.passiveShare = _fraction(q.baseFee, q.passiveBps);
            q.authorNet = q.baseFee - q.passiveShare;
        }
        q.totalFee = q.baseFee + q.activeFee;
        q.sufficientBalance = balanceOf[payer] >= q.totalFee;
    }

    function quoteLike(address payer, bytes32 contentId) external view returns (FeeQuote memory quote) {
        return _quote(Operation.Like, payer, contentId);
    }

    function quoteComment(address payer, bytes32 parentId) external view returns (FeeQuote memory quote) {
        return _quote(Operation.Comment, payer, parentId);
    }

    function quoteWorldFee(address payer, bytes32 contentId) external view returns (FeeQuote memory quote) {
        return _quote(Operation.World, payer, contentId);
    }

    // Check the gross fee even if the payer also receives a share.
    function _settle(
        Operation op,
        bytes32 id,
        uint256 maximum,
        uint256 deadline
    ) private returns (FeeQuote memory q) {
        if (block.timestamp > deadline) revert DeadlineExpired(deadline, block.timestamp);
        _content(id);
        q = _quote(op, msg.sender, id);
        if (q.availability == Availability.Closed) revert LikesClosed(id);
        if (q.availability == Availability.DuplicateLike) revert AlreadyLiked(id, msg.sender);
        if (q.availability == Availability.DuplicatePromotion)
            revert AlreadyPromoted(id, getWorldEntryIndexPlusOne[id]);
        if (q.totalFee > maximum) revert TotalFeeExceedsMax(q.totalFee, maximum);
        if (!q.sufficientBalance)
            revert InsufficientTokenBalance(msg.sender, q.totalFee, balanceOf[msg.sender]);
        if (q.activeFee != 0) _move(msg.sender, q.activeRecipient, q.activeFee);
        if (q.passiveShare != 0) _move(msg.sender, q.passiveRecipient, q.passiveShare);
        if (q.authorNet != 0)
            _move(msg.sender, op == Operation.Comment ? contents[id].author : address(this), q.authorNet);
        if (q.rewardPoolAmount != 0) _move(msg.sender, address(this), q.rewardPoolAmount);
        emit ServiceFeesSettled(msg.sender, id, op, q, Result.FeesSettled);
    }

    /// @notice Promotes a post or comment to World once. Each promotion resets the global fee clock.
    /// @param maxTotalFee Maximum base fee plus platform fee the caller will pay, in OSGN base units.
    function promote(
        bytes32 contentId,
        uint256 maxTotalFee,
        uint256 deadline
    ) external returns (Result result, uint256 entryId, uint256 totalFee) {
        _syncHistorical();
        FeeQuote memory q = _settle(Operation.World, contentId, maxTotalFee, deadline);
        uint256 eligible = _eligible();
        _distribute(q.rewardPoolAmount, eligible);
        entryId = world.length;
        world.push(
            WorldEntry(
                contentId,
                msg.sender,
                q.baseFee,
                contents[contentId].platform,
                q.activeFee,
                q.totalFee
            )
        );
        getWorldEntryIndexPlusOne[contentId] = entryId + 1;
        hasWorldPost = true;
        lastWorldPostAt = block.timestamp;
        emit WorldPromoted(
            msg.sender,
            contentId,
            entryId,
            q.priceMode,
            eligible,
            q.totalFee,
            Result.WorldPostPromoted
        );
        return (Result.WorldPostPromoted, entryId, q.totalFee);
    }

    /// @notice Number of World entries. Use this as the initial reverse cursor.
    function worldEntryCount() external view returns (uint256 count) {
        return world.length;
    }

    function getWorldEntry(uint256 index) external view returns (WorldEntry memory entry) {
        if (index >= world.length) revert IndexOutOfBounds(index, world.length);
        return world[index];
    }

    function getAuthorPostId(address author, uint256 index) external view returns (bytes32 contentId) {
        return _at(IndexKind.AuthorPosts, _key(author), index).id;
    }

    function getPlatformPostCount(address platform) external view returns (uint256 count) {
        return platformIndexes[platform].postIds.length;
    }

    /// @notice Lists root posts published under this platform, including posts by former members.
    function getPlatformPosts(
        address platform,
        uint256 cursor,
        uint256 limit,
        bool reverse
    ) external view returns (IndexItem[] memory items, uint256 nextCursor) {
        bytes32[] storage ids = platformIndexes[platform].postIds;
        uint256 count;
        (count, nextCursor) = _pageBounds(ids.length, cursor, limit, reverse);
        items = new IndexItem[](count);
        for (uint256 i; i < count; ++i) {
            bytes32 id = ids[reverse ? cursor - 1 - i : cursor + i];
            items[i] = IndexItem(id, contents[id].author);
        }
    }

    function getPlatformAuthorCount(address platform) external view returns (uint256 count) {
        return platformIndexes[platform].authors.length;
    }

    /// @notice Lists current members. Read successive pages at the same block because unbinding can reorder the list.
    function getPlatformAuthors(
        address platform,
        uint256 cursor,
        uint256 limit,
        bool reverse
    ) external view returns (address[] memory authors, uint256 nextCursor) {
        address[] storage members = platformIndexes[platform].authors;
        uint256 count;
        (count, nextCursor) = _pageBounds(members.length, cursor, limit, reverse);
        authors = new address[](count);
        for (uint256 i; i < count; ++i) authors[i] = members[reverse ? cursor - 1 - i : cursor + i];
    }

    function getAuthorCommentId(address author, uint256 index) external view returns (bytes32 contentId) {
        return _at(IndexKind.AuthorComments, _key(author), index).id;
    }

    /// @param key Left-padded address for account indexes or content ID for content indexes. Ignored for World.
    function indexCount(IndexKind kind, bytes32 key) public view returns (uint256 count) {
        return kind == IndexKind.World ? world.length : lists[kind][key].length;
    }

    function _at(IndexKind kind, bytes32 key, uint256 index) private view returns (IndexItem memory item) {
        uint256 length = indexCount(kind, key);
        if (index >= length) revert IndexOutOfBounds(index, length);
        if (kind == IndexKind.World) return IndexItem(world[index].contentId, world[index].promoter);
        return lists[kind][key][index];
    }

    /// @param cursor Inclusive start for forward pages, exclusive upper bound for reverse pages.
    /// @param limit Page size, from 1 to 100.
    function getPage(
        IndexKind kind,
        bytes32 key,
        uint256 cursor,
        uint256 limit,
        bool reverse
    ) external view returns (IndexItem[] memory items, uint256 nextCursor) {
        uint256 count;
        (count, nextCursor) = _pageBounds(indexCount(kind, key), cursor, limit, reverse);
        items = new IndexItem[](count);
        for (uint256 i; i < count; ++i) items[i] = _at(kind, key, reverse ? cursor - 1 - i : cursor + i);
    }

    function _pageBounds(
        uint256 length,
        uint256 cursor,
        uint256 limit,
        bool reverse
    ) private pure returns (uint256 count, uint256 nextCursor) {
        if (limit == 0 || limit > 100) revert InvalidPageLimit(limit);
        if (reverse && cursor > length) revert InvalidCursor(cursor, length);
        uint256 available = reverse
            ? cursor
            : cursor >= length
                ? 0
                : length - cursor;
        count = available < limit ? available : limit;
        nextCursor = reverse ? cursor - count : cursor + count;
    }

    // Fenwick keys are one-based. Adding one maps the full uint64 time range to [1, 2^64].
    function _changePrincipal(uint64 eligibleAt, uint256 amount, bool add) private {
        uint256 key = uint256(eligibleAt) + 1;
        while (key <= TIME_SPACE) {
            if (add) principalTree[key] += amount;
            else principalTree[key] -= amount;
            key += key & (~key + 1);
        }
    }

    function _eligible() private view returns (uint256 sum) {
        if (block.timestamp >= type(uint64).max) return totalPrincipal;
        uint256 key = block.timestamp + 1;
        while (key != 0) {
            sum += principalTree[key];
            key &= key - 1;
        }
    }

    function _historicalWinner() private view returns (address winner) {
        address candidate = firstStake;
        if (unassigned != 0 && candidate != address(0) && positions[candidate].eligibleAt <= block.timestamp)
            return candidate;
        return address(0);
    }

    // Move existing escrow from unassigned to the first eligible stake.
    function _syncHistorical() private {
        address winner = _historicalWinner();
        if (winner == address(0)) return;
        uint256 amount = unassigned;
        unassigned = 0;
        assigned += amount;
        historical[winner] += amount;
        emit HistoricalRewardsAssigned(
            msg.sender,
            winner,
            positions[winner].stakeId,
            amount,
            Result.HistoricalRewardsAssigned
        );
    }

    // Keep the closing index for each second. Timestamps past the uint64 range share the last slot.
    function _checkpoint() private {
        uint64 time = block.timestamp > type(uint64).max ? type(uint64).max : uint64(block.timestamp);
        uint256 count = checkpoints.length;
        if (count != 0 && checkpoints[count - 1].time == time) checkpoints[count - 1].value = cumulative;
        else checkpoints.push(Checkpoint(time, cumulative));
    }

    // Use the last checkpoint strictly before eligibility so rewards in the first eligible second count.
    function _before(uint64 time) private view returns (IndexValue memory value) {
        uint256 lo;
        uint256 hi = checkpoints.length;
        while (lo < hi) {
            uint256 mid = lo + (hi - lo) / 2;
            if (checkpoints[mid].time < time) lo = mid + 1;
            else hi = mid;
        }
        if (lo != 0) value = checkpoints[lo - 1].value;
    }

    function _distribute(uint256 fee, uint256 eligible) private {
        rewardEscrow += fee;
        if (eligible == 0) {
            unassigned += fee;
            return;
        }
        // fee * Q <= 10^63. Each content ID contributes at most once,
        // so the lifetime sum of index increments fits in 512 bits.
        uint256 scaled = fee * Q;
        uint256 delta = scaled / eligible;
        uint256 previousLow = cumulative.low;
        uint256 room = type(uint256).max - previousLow;
        if (delta > room) {
            ++cumulative.high;
            cumulative.low = delta - room - 1;
        } else cumulative.low = previousLow + delta;
        ordinaryScaled += delta * eligible;
        reserveScaled += scaled % eligible;
        _checkpoint();
    }

    /// @notice Opens one stake per wallet. Rewards start accruing after one day.
    function stake(uint256 amount) external returns (Result result, uint256 stakeId) {
        _syncHistorical();
        if (amount == 0) revert InvalidStakeAmount(amount);
        StakePosition storage p = positions[msg.sender];
        if (p.amount != 0) revert AlreadyStaked(msg.sender, p.stakeId);
        if (amount > STAKE_CAP - totalPrincipal) revert StakeCapExceeded(amount, STAKE_CAP - totalPrincipal);
        if (block.timestamp > type(uint64).max - WAIT) revert TimeKeyOutOfRange(block.timestamp);
        _move(msg.sender, address(this), amount);
        stakeId = ++lastStakeId;
        p.stakeId = stakeId;
        p.amount = amount;
        p.stakedAt = uint64(block.timestamp);
        p.eligibleAt = uint64(block.timestamp + WAIT);
        p.prev = lastStake;
        if (lastStake != address(0)) positions[lastStake].next = msg.sender;
        else firstStake = msg.sender;
        lastStake = msg.sender;
        totalPrincipal += amount;
        _changePrincipal(p.eligibleAt, amount, true);
        emit Staked(msg.sender, msg.sender, stakeId, amount, p.eligibleAt, Result.StakeCreated);
        return (Result.StakeCreated, stakeId);
    }

    // The unpaid scaled reward is bounded by rewardEscrow * Q.
    // The index delta therefore fits in one word, even if the low word wrapped.
    function _accrued(address account) private view returns (uint256 scaled) {
        scaled = personalRemainder[account];
        StakePosition storage p = positions[account];
        if (p.amount == 0 || block.timestamp < p.eligibleAt) return scaled;
        IndexValue memory start;
        if (p.initialized) start = p.baseline;
        else start = _before(p.eligibleAt);
        uint256 difference = cumulative.high == start.high
            ? cumulative.low - start.low
            : (type(uint256).max - start.low) + 1 + cumulative.low;
        return scaled + p.amount * difference;
    }

    /// @notice Includes historical rewards due to this wallet even if they have yet to be booked.
    function getPendingRewards(address account) public view returns (Pending memory pending) {
        uint256 scaled = _accrued(account);
        pending.ordinaryPayable = scaled / Q;
        pending.remainderScaled = scaled % Q;
        pending.bookedHistorical = historical[account];
        if (account != address(0) && _historicalWinner() == account) pending.virtualHistorical = unassigned;
        pending.totalPayable = pending.ordinaryPayable + pending.bookedHistorical + pending.virtualHistorical;
    }

    // The wallet keeps its fractional reward across claims, exits and subsequent stakes.
    function _pay(address account) private returns (uint256 paid) {
        StakePosition storage p = positions[account];
        uint256 scaled = _accrued(account);
        if (p.amount != 0 && p.eligibleAt <= block.timestamp) {
            p.initialized = true;
            p.baseline = cumulative;
        }
        personalRemainder[account] = scaled % Q;
        uint256 normal = scaled / Q;
        uint256 past = historical[account];
        ordinaryScaled -= normal * Q;
        assigned -= past;
        delete historical[account];
        paid = normal + past;
        rewardEscrow -= paid;
        if (paid != 0) _move(address(this), account, paid);
    }

    /// @notice Claims all payable rewards. A zero payout succeeds.
    function claimRewards() external returns (Result result, uint256 rewardPaid) {
        _syncHistorical();
        rewardPaid = _pay(msg.sender);
        result = rewardPaid == 0 ? Result.NoPayableRewards : Result.RewardsClaimed;
        emit RewardsClaimed(msg.sender, msg.sender, positions[msg.sender].stakeId, rewardPaid, result);
    }

    /// @notice Closes the stake, pays accrued rewards and returns all principal, including during the waiting period.
    function unstake() external returns (Result result, uint256 principalReturned, uint256 rewardPaid) {
        _syncHistorical();
        StakePosition storage p = positions[msg.sender];
        principalReturned = p.amount;
        if (principalReturned == 0) revert NoStake(msg.sender);
        uint256 id = p.stakeId;
        rewardPaid = _pay(msg.sender);
        if (p.prev == address(0)) firstStake = p.next;
        else positions[p.prev].next = p.next;
        if (p.next == address(0)) lastStake = p.prev;
        else positions[p.next].prev = p.prev;
        _changePrincipal(p.eligibleAt, principalReturned, false);
        totalPrincipal -= principalReturned;
        delete positions[msg.sender];
        _move(address(this), msg.sender, principalReturned);
        result = rewardPaid == 0 ? Result.StakeRedeemed : Result.StakeRedeemedWithRewards;
        emit Unstaked(msg.sender, msg.sender, id, principalReturned, rewardPaid, result);
    }

    function getStakeState(
        address account
    )
        external
        view
        returns (uint256 stakeId, uint256 principal, uint256 stakedAt, uint256 eligibleAt, bool eligible)
    {
        StakePosition storage p = positions[account];
        return (
            p.stakeId,
            p.amount,
            p.stakedAt,
            p.eligibleAt,
            p.amount != 0 && p.eligibleAt <= block.timestamp
        );
    }

    /// @notice Pool balances and liabilities. historicalWinner is next in line for the unassigned balance.
    function getPoolState() external view returns (PoolState memory pool) {
        uint256 eligible = _eligible();
        return
            PoolState(
                totalPrincipal,
                eligible,
                totalPrincipal - eligible,
                likeDebt,
                rewardEscrow,
                unassigned,
                assigned,
                ordinaryScaled,
                reserveScaled,
                balanceOf[address(this)],
                _historicalWinner(),
                cumulative
            );
    }
}
