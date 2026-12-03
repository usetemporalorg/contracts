// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/Script.sol";
import {SeedCore} from "./SeedCore.s.sol";
import {CredentialRegistry} from "../src/adapters/CredentialRegistry.sol";
import {SliceNote} from "../src/SliceNote.sol";
import {ReserveAdapter} from "../src/ReserveAdapter.sol";
import {RolloverMarket} from "../src/RolloverMarket.sol";
import {LoanTypes, Permissions} from "../src/libraries/LoanTypes.sol";
import {QuoteHash} from "../src/libraries/QuoteHash.sol";

/// @title SeedRound
/// @notice Adds another round of activity to a full deployment that has already been through Seed, SeedDeep and
///         SeedExecute, and can be run again as often as needed. Each round opens eight loans (one from three
///         lenders, one relayed, one 7 day loan repaid in full, one 90 day loan, one funded from parked capital,
///         one used for a withdrawn rollover, one liquidated and one opened while the price recovers), services
///         the older loans, moves two slices, completes a rollover on loan 9 in the first round (or on this
///         round's three-lender loan later), withdraws from the reserve, runs a liquidation with a price dip and
///         recovery, and cancels a nonce and a request.
/// @dev Contract addresses come from `deployments/<chainId>.json`. `SEED_ROUND` (default 1) moves every offer
///      nonce and request salt into its own range of 1000, clear of the ones Seed and SeedDeep used (1 to 90 and
///      word 1). Use a new round number for each run. Example:
///        SEED_ROUND=1 forge script script/SeedRound.s.sol --rpc-url robinhood_testnet --broadcast \
///          --gas-estimate-multiplier 200 --slow
contract SeedRound is SeedCore {
    /// @dev The same public test keys SeedDeep uses, plus a third lender. Testnet only.
    uint256 internal constant BORROWER_D_KEY = uint256(keccak256("temporal.seed.borrowerD"));
    uint256 internal constant LENDER_E_KEY = uint256(keccak256("temporal.seed.lenderE"));
    uint256 internal constant LENDER_G_KEY = uint256(keccak256("temporal.seed.lenderG"));

    /// @dev Native balance kept on lender G for the approvals it signs itself.
    uint256 internal constant GAS_GRANT = 0.0004 ether;

    CredentialRegistry internal credentials;
    SliceNote internal slices;
    ReserveAdapter internal reserve;
    RolloverMarket internal rollover;

    uint256 internal base;
    uint256 internal syndicatedLoan;
    uint256 internal relayedLoan;
    uint256 internal shortLoan;
    uint256 internal longLoan;
    uint256 internal parkedLoan;
    uint256 internal withdrawnRolloverLoan;
    uint256 internal rolledLoan;
    uint256 internal auctionLoan;

    function run() external override {
        uint256 key = vm.envUint("PRIVATE_KEY");
        address self = vm.addr(key);
        uint256 round = vm.envOr("SEED_ROUND", uint256(1));
        require(round > 0, "SEED_ROUND starts at 1");
        base = round * 1000;

        _readAddresses();
        _setUpWallets(self);
        _openLoans(self, key);
        _serviceLoans(self);
        _runRollovers(self, key, round);
        _runLiquidation(self, key);
        _tidyUp(self);
        _logSummary(self);
    }

    // ---------------------------------------------------------------------------------------------------------
    // Stages
    // ---------------------------------------------------------------------------------------------------------

    function _readAddresses() internal {
        _readCoreAddresses();
        string memory json = vm.readFile(string.concat("deployments/", vm.toString(block.chainid), ".json"));
        credentials = CredentialRegistry(vm.parseJsonAddress(json, ".CredentialRegistry"));
        slices = SliceNote(vm.parseJsonAddress(json, ".SliceNote"));
        reserve = ReserveAdapter(vm.parseJsonAddress(json, ".ReserveAdapter"));
        rollover = RolloverMarket(vm.parseJsonAddress(json, ".RolloverMarket"));
    }

    /// @dev Refreshes the price, mints balances, makes sure lender G is credentialed, funded and has approved the
    ///      hub and the rollover market, and gives borrower D more collateral.
    function _setUpWallets(address self) internal {
        address lenderG = vm.addr(LENDER_G_KEY);
        address borrowerD = vm.addr(BORROWER_D_KEY);

        vm.startBroadcast(vm.envUint("PRIVATE_KEY"));
        priceFeed.set(PRICE_OPEN);
        usdg.mint(self, 300_000e6);
        stock.mint(self, 1_000e18);
        usdg.mint(lenderG, 60_000e6);
        stock.mint(borrowerD, 100e18);
        if (usdg.allowance(self, address(hub)) < 1e30) usdg.approve(address(hub), type(uint256).max);
        if (stock.allowance(self, address(hub)) < 1e30) stock.approve(address(hub), type(uint256).max);
        if (usdg.allowance(self, address(auction)) < 1e30) usdg.approve(address(auction), type(uint256).max);
        if (usdg.allowance(self, address(reserve)) < 1e30) usdg.approve(address(reserve), type(uint256).max);
        if (usdg.allowance(self, address(rollover)) < 1e30) usdg.approve(address(rollover), type(uint256).max);

        (, uint64 expiry) = credentials.attestationOf(lenderG, Permissions.LENDER_PROFESSIONAL);
        if (expiry < block.timestamp + 30 days) {
            credentials.attest(lenderG, Permissions.LENDER_PROFESSIONAL, "DE", 2, uint64(block.timestamp + 180 days));
        }
        if (lenderG.balance < GAS_GRANT / 2) {
            (bool sent,) = lenderG.call{value: GAS_GRANT}("");
            require(sent, "gas grant failed");
        }
        vm.stopBroadcast();

        if (usdg.allowance(lenderG, address(hub)) < 1e30 || usdg.allowance(lenderG, address(rollover)) < 1e30) {
            vm.startBroadcast(LENDER_G_KEY);
            usdg.approve(address(hub), type(uint256).max);
            usdg.approve(address(rollover), type(uint256).max);
            vm.stopBroadcast();
        }
    }

    /// @dev Six new loans, all at or under 45.4 percent LTV at the opening price.
    function _openLoans(address self, uint256 key) internal {
        address lenderG = vm.addr(LENDER_G_KEY);
        address borrowerD = vm.addr(BORROWER_D_KEY);

        vm.startBroadcast(key);

        // 12,000 USDG over 30 days on 150 NVDAx (26,460 USDG), 45.4 percent LTV, from three lenders.
        LoanTypes.LendOffer[] memory offers = new LoanTypes.LendOffer[](3);
        uint256[] memory keys = new uint256[](3);
        (offers[0], keys[0]) = (_lendOffer(self, 5_000e6, 800, 30 days, base + 1), key);
        (offers[1], keys[1]) = (_lendOffer(lenderG, 4_000e6, 825, 30 days, base + 2), LENDER_G_KEY);
        (offers[2], keys[2]) = (_lendOffer(self, 3_000e6, 850, 30 days, base + 3), key);
        syndicatedLoan = _originate(_borrowRequest(self, 150e18, 12_000e6, 900, 30 days, base + 1), "", offers, keys);

        // 6,000 USDG over 14 days on 80 NVDAx (14,112 USDG) for borrower D, submitted by the deployer as relayer.
        LoanTypes.BorrowRequest memory request = _borrowRequest(borrowerD, 80e18, 6_000e6, 900, 14 days, base + 2);
        offers = new LoanTypes.LendOffer[](1);
        keys = new uint256[](1);
        (offers[0], keys[0]) = (_lendOffer(lenderG, 6_000e6, 850, 14 days, base + 4), LENDER_G_KEY);
        relayedLoan = _originate(request, _signBorrowRequest(BORROWER_D_KEY, request), offers, keys);

        // 2,500 USDG over 7 days on 40 NVDAx, repaid in full below.
        shortLoan = _fill(self, key, 40e18, 2_500e6, 7 days, base + 3, _oneOffer(self, 2_500e6, 780, 7 days, base + 5));

        // 9,000 USDG over 90 days on 120 NVDAx, split between the deployer and lender G.
        offers = new LoanTypes.LendOffer[](2);
        keys = new uint256[](2);
        (offers[0], keys[0]) = (_lendOffer(self, 5_000e6, 875, 90 days, base + 6), key);
        (offers[1], keys[1]) = (_lendOffer(lenderG, 4_000e6, 900, 90 days, base + 7), LENDER_G_KEY);
        longLoan = _originate(_borrowRequest(self, 120e18, 9_000e6, 900, 90 days, base + 4), "", offers, keys);

        // Park 8,000 USDG, then fund a 6,000 USDG loan on 100 NVDAx from that parked capital.
        reserve.deposit(8_000e6);
        offers = new LoanTypes.LendOffer[](1);
        offers[0] = _lendOffer(self, 6_000e6, 800, 14 days, base + 8);
        offers[0].flags = LoanTypes.FLAG_PARK_IDLE;
        parkedLoan = _fill(self, key, 100e18, 6_000e6, 14 days, base + 5, offers);

        // 4,000 USDG over 30 days on 60 NVDAx; it gets a rollover that the borrower withdraws.
        withdrawnRolloverLoan =
            _fill(self, key, 60e18, 4_000e6, 30 days, base + 6, _oneOffer(self, 4_000e6, 850, 30 days, base + 9));
        vm.stopBroadcast();

        console2.log("Three-lender loan", syndicatedLoan);
        console2.log("Relayed loan for borrower D", relayedLoan);
        console2.log("7-day loan", shortLoan);
        console2.log("90-day loan", longLoan);
        console2.log("Loan funded from reserve", parkedLoan);
    }

    /// @dev Repayments, top-ups and slice transfers across older and newer loans. Loans from earlier runs are only
    ///      touched while they are still Active.
    function _serviceLoans(address self) internal {
        vm.startBroadcast(vm.envUint("PRIVATE_KEY"));
        if (_active(1)) {
            hub.addCollateral(1, 10e18);
            hub.repay(1, 500e6);
        }
        // Loan 3 belongs to borrower D; the deployer pays part of it as a third party.
        if (_active(3)) hub.repay(3, 500e6);
        // Loan 4 was funded from parked capital, so this payment goes back into the vault.
        if (_active(4)) hub.repay(4, 1_500e6);
        // Loan 5's only slice was sold to lender E in SeedDeep, so E receives this payment.
        if (_active(5)) hub.repay(5, 750e6);
        // Loan 8 sits near the 55 percent offer ceiling; more collateral keeps it clear of this round's price dip.
        if (_active(8)) hub.addCollateral(8, 10e18);

        hub.repay(shortLoan, type(uint128).max);
        hub.repay(syndicatedLoan, 2_000e6);
        hub.addCollateral(longLoan, 15e18);
        hub.repay(relayedLoan, 1_000e6);

        slices.transferFrom(self, vm.addr(LENDER_G_KEY), hub.getLoan(syndicatedLoan).sliceIds[0]);
        slices.transferFrom(self, vm.addr(LENDER_E_KEY), hub.getLoan(longLoan).sliceIds[0]);
        vm.stopBroadcast();
    }

    /// @dev One rollover that clears and one the borrower withdraws after a lender has committed. The first round
    ///      rolls loan 9 from SeedDeep; later rounds roll this round's three-lender loan.
    function _runRollovers(address self, uint256 key, uint256 round) internal {
        rolledLoan = (round == 1 && _active(9)) ? 9 : syndicatedLoan;
        LoanTypes.Loan memory loan = hub.getLoan(rolledLoan);
        uint16 startRate = uint16(rollover.blendedAprBps(rolledLoan));

        // Lender G commits 1,500 USDG at the starting rate less 25 basis points; the deployer covers the rest.
        LoanTypes.LendOffer memory fromG =
            _lendOffer(vm.addr(LENDER_G_KEY), 1_500e6, startRate - 25, loan.termSeconds, base + 10);
        LoanTypes.LendOffer memory fromSelf = _lendOffer(self, 20_000e6, startRate, loan.termSeconds, base + 11);

        LoanTypes.LendOffer memory partialCommit = _lendOffer(self, 2_000e6, 800, 30 days, base + 12);

        vm.startBroadcast(key);
        rollover.openRefinance(rolledLoan);
        rollover.accept(rolledLoan, fromG, _signOffer(LENDER_G_KEY, fromG));
        rollover.accept(rolledLoan, fromSelf, _signOffer(key, fromSelf));

        rollover.openRefinance(withdrawnRolloverLoan);
        rollover.accept(withdrawnRolloverLoan, partialCommit, _signOffer(key, partialCommit));
        rollover.cancelRefinance(withdrawnRolloverLoan);
        vm.stopBroadcast();
    }

    /// @dev Opens a loan at the edge of the 55 percent ceiling, dips the price 23.5 percent so it crosses the 70
    ///      percent trigger, sells the collateral in two purchases, then brings the price back in two moves with
    ///      an origination between them so each step stays inside the 25 percent move cap.
    function _runLiquidation(address self, uint256 key) internal {
        vm.startBroadcast(key);
        auctionLoan =
            _fill(self, key, 100e18, 9_700e6, 7 days, base + 7, _oneOffer(self, 9_700e6, 900, 7 days, base + 13));
        priceFeed.set(PRICE_CRASH);
        auction.startAuction(auctionLoan);
        auction.buy(auctionLoan, 40e18, "");
        auction.buy(auctionLoan, 200e18, "");

        priceFeed.set(PRICE_RECOVER);
        _fill(self, key, 50e18, 3_000e6, 14 days, base + 8, _oneOffer(self, 3_000e6, 850, 14 days, base + 14));
        priceFeed.set(PRICE_OPEN);
        vm.stopBroadcast();
    }

    /// @dev Takes some capital back out of the reserve, withdraws an unused request and retires a nonce.
    function _tidyUp(address self) internal {
        vm.startBroadcast(vm.envUint("PRIVATE_KEY"));
        reserve.withdraw(3_000e6, self);
        hub.cancelRequest(_borrowRequest(self, 10e18, 1_000e6, 900, 7 days, base + 90));
        hub.cancel(base + 90);
        vm.stopBroadcast();
    }

    function _logSummary(address self) internal view {
        console2.log("Rolled-over loan", rolledLoan);
        console2.log("Rolled-over loan status (1 = Active)", uint8(hub.getLoan(rolledLoan).status));
        console2.log("Withdrawn-rollover loan status (1 = Active)", uint8(hub.getLoan(withdrawnRolloverLoan).status));
        console2.log("Auction loan status (5 = Settled)", uint8(hub.getLoan(auctionLoan).status));
        console2.log("7-day loan status (4 = Repaid)", uint8(hub.getLoan(shortLoan).status));
        console2.log("Total loans on the hub", hub.loanCount());
        console2.log("Total slices minted", hub.sliceCount());
        console2.log("Capital still in reserve", reserve.balanceOf(self));
    }

    // ---------------------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------------------

    function _active(uint256 loanId) internal view returns (bool) {
        return loanId <= hub.loanCount() && hub.getLoan(loanId).status == LoanTypes.LoanStatus.Active;
    }

    /// @dev Originates with each offer signed by its own maker's key.
    function _originate(
        LoanTypes.BorrowRequest memory request,
        bytes memory requestSignature,
        LoanTypes.LendOffer[] memory offers,
        uint256[] memory keys
    ) internal returns (uint256) {
        bytes[] memory signatures = new bytes[](offers.length);
        for (uint256 idx; idx < offers.length; ++idx) {
            signatures[idx] = _signOffer(keys[idx], offers[idx]);
        }
        return hub.originate(request, requestSignature, offers, signatures);
    }

    /// @dev Signs a borrow request as the borrower so a relayer can submit it; returns r, s, v packed.
    function _signBorrowRequest(uint256 key, LoanTypes.BorrowRequest memory request)
        internal
        view
        returns (bytes memory)
    {
        bytes32 structHash = keccak256(
            abi.encode(
                QuoteHash.BORROW_REQUEST_TYPEHASH,
                request.borrower,
                request.collateralToken,
                request.loanToken,
                request.collateralAmount,
                request.principal,
                request.maxAprBps,
                request.termSeconds,
                request.fillDeadline,
                request.salt
            )
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", hub.domainSeparator(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }
}
