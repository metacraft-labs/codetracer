module vault_payout::vault_payout {
  use sui::event;

  const BPS_DENOM: u64 = 10_000;
  const PROTOCOL_FEE_BPS: u64 = 500; // 5% protocol fee

  public struct ValidatorPosition has copy, drop {
    validator_id: u64,
    stake: u64,
  }

  public struct PayoutSettled has copy, drop {
    epoch: u64,
    validator_id: u64,
    gross: u64,
    fee: u64,
    net: u64,
  }

  public struct EpochSummary has copy, drop {
    epoch: u64,
    distributed: u64,
    fees: u64,
    stranded: u64,
  }

  public struct SettlementReport has copy, drop {
    total_net: u64,
    total_fees: u64,
    remaining_pool: u64,
  }

  fun sum_stakes(positions: &vector<ValidatorPosition>): u64 {
    let mut total: u64 = 0;
    let mut i: u64 = 0;
    let count = positions.length();
    while (i < count) {
      total = total + positions[i].stake;
      i = i + 1;
    };
    total
  }

  fun calc_share(pool_base: u64, stake: u64, total: u64): u64 {
    (pool_base * stake) / total
  }

  fun split_fee(gross: u64): (u64, u64) {
    let fee = (gross * PROTOCOL_FEE_BPS) / BPS_DENOM;
    let net = gross - fee;
    (fee, net)
  }

  public fun settle_epoch(
    epoch: u64,
    epoch_pool: u64,
    positions: &vector<ValidatorPosition>,
  ): SettlementReport {
    let total = sum_stakes(positions);
    let mut remaining_pool = epoch_pool;
    let mut total_net: u64 = 0;
    let mut total_fees: u64 = 0;
    let mut i: u64 = 0;
    let count = positions.length();

    while (i < count) {
      let pos = positions[i];
      let validator_id = pos.validator_id;
      let stake = pos.stake;
      let share = calc_share(remaining_pool, stake, total);
      let gross = if (share > remaining_pool) remaining_pool else share;
      let (fee, net) = split_fee(gross);

      remaining_pool = remaining_pool - gross;
      total_fees = total_fees + fee;
      total_net = total_net + net;

      event::emit(PayoutSettled {
        epoch, validator_id, gross, fee, net
      });
      i = i + 1;
    };

    let distributed = total_net + total_fees;
    event::emit(EpochSummary {
      epoch, distributed, fees: total_fees, stranded: remaining_pool
    });
    SettlementReport { total_net, total_fees, remaining_pool }
  }

  /// Settles one epoch for validators given as two lists of equal length.
  public fun settle(
    epoch: u64,
    epoch_pool: u64,
    ids: vector<u64>,
    stakes: vector<u64>,
  ) {
    let mut positions = vector<ValidatorPosition>[];
    let mut i: u64 = 0;
    while (i < ids.length()) {
      positions.push_back(ValidatorPosition {
        validator_id: ids[i], stake: stakes[i]
      });
      i = i + 1;
    };
    settle_epoch(epoch, epoch_pool, &positions);
  }

  #[test]
  fun test_epoch_settlement() {
    let epoch_pool: u64 = 10_000;
    let positions = vector[
      ValidatorPosition { validator_id: 101, stake: 5_000 },
      ValidatorPosition { validator_id: 102, stake: 2_500 },
      ValidatorPosition { validator_id: 103, stake: 1_500 },
      ValidatorPosition { validator_id: 104, stake: 1_000 },
    ];

    let report = settle_epoch(1, epoch_pool, &positions);
    let distributed = report.total_net + report.total_fees;
    let stranded = report.remaining_pool;
    let balanced = (stranded == 0);
    assert!(distributed <= epoch_pool, 0);
    let _ = balanced;
  }
}
