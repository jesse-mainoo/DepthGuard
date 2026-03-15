;; DepthGuard
;; Profiles liquidity-provider behavior including range management,
;; impermanent-loss tolerance, and capital stability.

;; ============================================================
;; Constants
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)

;; Error codes
(define-constant ERR-NOT-AUTHORIZED        (err u1000))
(define-constant ERR-ALREADY-REGISTERED   (err u1001))
(define-constant ERR-NOT-REGISTERED       (err u1002))
(define-constant ERR-INVALID-RANGE        (err u1003))
(define-constant ERR-INVALID-AMOUNT       (err u1004))
(define-constant ERR-POSITION-NOT-FOUND   (err u1005))
(define-constant ERR-POSITION-CLOSED      (err u1006))
(define-constant ERR-POSITION-ACTIVE      (err u1007))
(define-constant ERR-INVALID-PARAM        (err u1008))
(define-constant ERR-SCORE-OVERFLOW       (err u1009))
(define-constant ERR-PAUSED               (err u1010))
(define-constant ERR-COOLDOWN-ACTIVE      (err u1011))
(define-constant ERR-MAX-POSITIONS        (err u1012))

;; Scoring weights (basis points out of 10000)
(define-constant WEIGHT-RANGE-EFFICIENCY  u3000)  ;; 30%
(define-constant WEIGHT-IL-TOLERANCE      u2500)  ;; 25%
(define-constant WEIGHT-CAPITAL-STABILITY u2500)  ;; 25%
(define-constant WEIGHT-ACTIVITY          u2000)  ;; 20%

;; Thresholds
(define-constant MAX-POSITIONS-PER-LP     u50)
(define-constant COOLDOWN-BLOCKS          u144)   ;; ~1 day at 10 min/block
(define-constant SCORE-PRECISION          u10000) ;; basis points
(define-constant MAX-RANGE-WIDTH          u1000000)
(define-constant MIN-CAPITAL-AMOUNT       u1000)  ;; minimum 1000 micro-units
(define-constant STABILITY-WINDOW-BLOCKS  u1008)  ;; ~1 week

;; Tier thresholds (composite score out of 10000)
(define-constant TIER-BRONZE-MIN   u2000)
(define-constant TIER-SILVER-MIN   u4000)
(define-constant TIER-GOLD-MIN     u6000)
(define-constant TIER-PLATINUM-MIN u8000)

;; ============================================================
;; Data Variables
;; ============================================================

(define-data-var contract-paused bool false)
(define-data-var total-lps-registered uint u0)
(define-data-var total-positions-opened uint u0)
(define-data-var total-positions-closed uint u0)
(define-data-var global-il-events uint u0)

;; ============================================================
;; Data Maps
;; ============================================================

;; LP profile - core identity and aggregate stats
(define-map lp-profiles
  { lp: principal }
  {
    registered-at-block:     uint,
    last-active-block:       uint,
    last-action-block:       uint,    ;; for cooldown tracking
    total-capital-deployed:  uint,
    total-capital-withdrawn: uint,
    active-position-count:   uint,
    lifetime-position-count: uint,
    il-event-count:          uint,
    total-il-absorbed-bp:    uint,   ;; cumulative IL in basis points
    rebalance-count:         uint,
    in-range-blocks:         uint,   ;; blocks spent with price in range
    out-of-range-blocks:     uint,   ;; blocks spent with price out of range
    composite-score:         uint,   ;; 0-10000
    tier:                    (string-ascii 10),
    is-active:               bool
  }
)

;; Individual liquidity positions
(define-map lp-positions
  { position-id: uint }
  {
    lp:                   principal,
    pair-id:              uint,       ;; token pair identifier
    lower-tick:           int,        ;; range lower bound
    upper-tick:           int,        ;; range upper bound
    capital-amount:       uint,       ;; capital in micro-units
    opened-at-block:      uint,
    closed-at-block:      uint,       ;; 0 if still active
    last-rebalance-block: uint,
    rebalance-count:      uint,
    il-absorbed-bp:       uint,       ;; IL absorbed for this position (basis points)
    peak-capital:         uint,       ;; highest capital value recorded
    min-capital:          uint,       ;; lowest capital value recorded
    in-range-blocks:      uint,
    out-of-range-blocks:  uint,
    is-open:              bool,
    notes:                (string-ascii 64)
  }
)

;; Index: LP -> position IDs via slot (ring buffer of up to MAX-POSITIONS-PER-LP)
(define-map lp-position-index
  { lp: principal, slot: uint }
  { position-id: uint }
)

;; IL event log
(define-map il-events
  { event-id: uint }
  {
    lp:              principal,
    position-id:     uint,
    block-recorded:  uint,
    il-basis-points: uint,   ;; e.g. 250 = 2.50% IL
    capital-before:  uint,
    capital-after:   uint,
    price-deviation: uint    ;; % price moved from entry (basis points)
  }
)

(define-data-var il-event-counter uint u0)

;; Capital snapshots for stability analysis
(define-map capital-snapshots
  { lp: principal, snapshot-id: uint }
  {
    block-height:     uint,
    total-capital:    uint,
    active-positions: uint
  }
)

(define-map lp-snapshot-counter
  { lp: principal }
  { count: uint }
)

;; Range and IL performance stats per LP per pair
(define-map pair-lp-stats
  { lp: principal, pair-id: uint }
  {
    total-positions:       uint,
    total-in-range-blocks: uint,
    total-blocks:          uint,
    best-range-width:      uint,   ;; tightest successful range width in ticks
    avg-il-bp:             uint
  }
)

;; Admin-approved evaluators (can submit range/IL data on behalf of LPs)
(define-map approved-evaluators
  { evaluator: principal }
  { approved: bool, added-at-block: uint }
)

;; ============================================================
;; Private Helpers
;; ============================================================

(define-private (abs-int (x int))
  (if (< x 0) (* x -1) x)
)

(define-private (min-uint (a uint) (b uint))
  (if (<= a b) a b)
)

(define-private (max-uint (a uint) (b uint))
  (if (>= a b) a b)
)

(define-private (clamp-score (s uint))
  (min-uint s SCORE-PRECISION)
)

(define-private (is-owner)
  (is-eq tx-sender CONTRACT-OWNER)
)

(define-private (is-evaluator (caller principal))
  (default-to false
    (get approved (map-get? approved-evaluators { evaluator: caller }))
  )
)

(define-private (is-authorized)
  (or (is-owner) (is-evaluator tx-sender))
)

;; Compute absolute range width in ticks
(define-private (range-width (lower int) (upper int))
  (to-uint (abs-int (- upper lower)))
)

;; Map composite score to a tier label
(define-private (score-to-tier (score uint))
  (if (>= score TIER-PLATINUM-MIN)
    "platinum"
    (if (>= score TIER-GOLD-MIN)
      "gold"
      (if (>= score TIER-SILVER-MIN)
        "silver"
        (if (>= score TIER-BRONZE-MIN)
          "bronze"
          "unranked"
        )
      )
    )
  )
)

;; Range-efficiency sub-score.
;; Rewards LPs whose price stays in range and who choose tighter ranges.
;; Score = in-range ratio (basis points) + tightness bonus (up to 2000 bp).
(define-private (calc-range-score (in-range uint) (total uint) (width uint))
  (if (is-eq total u0)
    u0
    (let
      (
        (in-range-ratio (/ (* in-range SCORE-PRECISION) total))
        (tightness-bonus
          (if (> width u0)
            (min-uint (/ (* u2000 u1000) width) u2000)
            u0
          )
        )
        (raw (+ in-range-ratio tightness-bonus))
      )
      (clamp-score raw)
    )
  )
)

;; IL-tolerance sub-score.
;; Rewards LPs who absorb IL without frequent panic-closes.
;; Lower average IL and lower IL-event frequency relative to positions = higher score.
(define-private (calc-il-score (il-event-cnt uint) (total-il-bp uint) (position-cnt uint))
  (if (is-eq position-cnt u0)
    SCORE-PRECISION
    (let
      (
        (avg-il (if (is-eq il-event-cnt u0) u0 (/ total-il-bp il-event-cnt)))
        ;; 500 bp penalty per 1% of average IL
        (il-penalty (min-uint (* (/ avg-il u100) u500) SCORE-PRECISION))
        ;; frequency penalty: IL events relative to total positions
        (freq-ratio (/ (* il-event-cnt SCORE-PRECISION) position-cnt))
        (freq-penalty (min-uint (/ freq-ratio u10) u3000))
        (raw-score
          (if (>= (+ il-penalty freq-penalty) SCORE-PRECISION)
            u0
            (- SCORE-PRECISION (+ il-penalty freq-penalty))
          )
        )
      )
      raw-score
    )
  )
)

;; Capital-stability sub-score.
;; Rewards LPs who keep capital consistently deployed without large drawdowns.
(define-private (calc-stability-score (peak uint) (minimum uint) (deployed uint) (withdrawn uint))
  (if (or (is-eq peak u0) (is-eq deployed u0))
    u0
    (let
      (
        ;; Drawdown ratio: (peak - min) / peak in basis points
        (drawdown
          (if (>= peak minimum)
            (/ (* (- peak minimum) SCORE-PRECISION) peak)
            u0
          )
        )
        (drawdown-penalty (min-uint drawdown SCORE-PRECISION))
        ;; Large withdrawals relative to total deployed capital are penalized
        (withdrawal-penalty
          (min-uint (/ (* withdrawn SCORE-PRECISION) (max-uint deployed u1)) SCORE-PRECISION)
        )
        (combined-penalty
          (min-uint (+ (/ drawdown-penalty u2) (/ withdrawal-penalty u4)) SCORE-PRECISION)
        )
        (raw-score
          (if (>= combined-penalty SCORE-PRECISION)
            u0
            (- SCORE-PRECISION combined-penalty)
          )
        )
      )
      raw-score
    )
  )
)

;; Activity sub-score.
;; Rewards regular interaction, rebalancing, and opening positions over time.
(define-private (calc-activity-score
  (last-active uint)
  (registered-at uint)
  (rebalances uint)
  (lifetime-positions uint))
  (let
    (
      (current-block stacks-block-height)
      (tenure (max-uint (if (> current-block registered-at) (- current-block registered-at) u0) u1))
      (blocks-since-active
        (if (> current-block last-active) (- current-block last-active) u0)
      )
      ;; Inactivity penalty kicks in after STABILITY-WINDOW-BLOCKS
      (recency-penalty
        (if (> blocks-since-active STABILITY-WINDOW-BLOCKS)
          (min-uint
            (/ (* (- blocks-since-active STABILITY-WINDOW-BLOCKS) SCORE-PRECISION) tenure)
            u5000
          )
          u0
        )
      )
      ;; Rebalancing shows active management (200 bp per rebalance, capped at 3000)
      (rebalance-bonus
        (min-uint (* rebalances u200) u3000)
      )
      ;; Positions opened over tenure (1000 bp per position per 100 blocks, capped at 2000)
      (position-bonus
        (min-uint (/ (* lifetime-positions u1000) (max-uint (/ tenure u100) u1)) u2000)
      )
      (raw-score (clamp-score (+ rebalance-bonus position-bonus)))
      (final-score
        (if (>= recency-penalty raw-score) u0 (- raw-score recency-penalty))
      )
    )
    final-score
  )
)

;; Compute the composite score from weighted sub-scores
(define-private (compute-composite-score
  (range-score uint)
  (il-score uint)
  (stability-score uint)
  (activity-score uint))
  (let
    (
      (w-range     (/ (* range-score     WEIGHT-RANGE-EFFICIENCY)  SCORE-PRECISION))
      (w-il        (/ (* il-score        WEIGHT-IL-TOLERANCE)      SCORE-PRECISION))
      (w-stability (/ (* stability-score WEIGHT-CAPITAL-STABILITY) SCORE-PRECISION))
      (w-activity  (/ (* activity-score  WEIGHT-ACTIVITY)          SCORE-PRECISION))
      (total (+ w-range (+ w-il (+ w-stability w-activity))))
    )
    (clamp-score total)
  )
)

;; Recompute and persist composite score + tier for an LP
(define-private (refresh-lp-score (lp principal))
  (match (map-get? lp-profiles { lp: lp })
    profile
    (let
      (
        (in-range  (get in-range-blocks profile))
        (out-range (get out-of-range-blocks profile))
        (total-blocks (+ in-range out-range))
        (peak-capital  (get total-capital-deployed profile))
        (withdrawn     (get total-capital-withdrawn profile))
        (range-score
          (calc-range-score in-range total-blocks u0)
        )
        (il-score
          (calc-il-score
            (get il-event-count profile)
            (get total-il-absorbed-bp profile)
            (get lifetime-position-count profile)
          )
        )
        (stability-score
          (calc-stability-score
            peak-capital
            (if (>= peak-capital withdrawn) (- peak-capital withdrawn) u0)
            peak-capital
            withdrawn
          )
        )
        (activity-score
          (calc-activity-score
            (get last-active-block profile)
            (get registered-at-block profile)
            (get rebalance-count profile)
            (get lifetime-position-count profile)
          )
        )
        (composite
          (compute-composite-score range-score il-score stability-score activity-score)
        )
        (new-tier (score-to-tier composite))
      )
      (map-set lp-profiles { lp: lp }
        (merge profile { composite-score: composite, tier: new-tier })
      )
      composite
    )
    u0
  )
)

;; Store a capital snapshot for an LP
(define-private (take-capital-snapshot (lp principal) (capital uint) (active-positions uint))
  (let
    (
      (snap-count
        (default-to u0 (get count (map-get? lp-snapshot-counter { lp: lp })))
      )
    )
    (map-set capital-snapshots
      { lp: lp, snapshot-id: snap-count }
      {
        block-height:     stacks-block-height,
        total-capital:    capital,
        active-positions: active-positions
      }
    )
    (map-set lp-snapshot-counter { lp: lp } { count: (+ snap-count u1) })
  )
)

;; Add a position ID to the LP ring-buffer index
(define-private (index-position (lp principal) (position-id uint) (slot uint))
  (map-set lp-position-index { lp: lp, slot: slot } { position-id: position-id })
)

;; ============================================================
;; Public - Admin
;; ============================================================

;; Pause or unpause the contract
(define-public (set-paused (paused bool))
  (begin
    (asserts! (is-owner) ERR-NOT-AUTHORIZED)
    (var-set contract-paused paused)
    (ok paused)
  )
)

;; Grant evaluator role to a principal
(define-public (approve-evaluator (evaluator principal))
  (begin
    (asserts! (is-owner) ERR-NOT-AUTHORIZED)
    (map-set approved-evaluators
      { evaluator: evaluator }
      { approved: true, added-at-block: stacks-block-height }
    )
    (ok true)
  )
)

;; Revoke evaluator role
(define-public (revoke-evaluator (evaluator principal))
  (begin
    (asserts! (is-owner) ERR-NOT-AUTHORIZED)
    (map-set approved-evaluators
      { evaluator: evaluator }
      { approved: false, added-at-block: stacks-block-height }
    )
    (ok true)
  )
)

;; ============================================================
;; Public - LP Registration
;; ============================================================

;; Register as a tracked liquidity provider
(define-public (register-lp)
  (begin
    (asserts! (not (var-get contract-paused)) ERR-PAUSED)
    (asserts! (is-none (map-get? lp-profiles { lp: tx-sender })) ERR-ALREADY-REGISTERED)
    (map-set lp-profiles { lp: tx-sender }
      {
        registered-at-block:     stacks-block-height,
        last-active-block:       stacks-block-height,
        last-action-block:       stacks-block-height,
        total-capital-deployed:  u0,
        total-capital-withdrawn: u0,
        active-position-count:   u0,
        lifetime-position-count: u0,
        il-event-count:          u0,
        total-il-absorbed-bp:    u0,
        rebalance-count:         u0,
        in-range-blocks:         u0,
        out-of-range-blocks:     u0,
        composite-score:         u0,
        tier:                    "unranked",
        is-active:               true
      }
    )
    (var-set total-lps-registered (+ (var-get total-lps-registered) u1))
    (ok true)
  )
)

;; Voluntarily deactivate LP profile
(define-public (deactivate-lp)
  (begin
    (asserts! (not (var-get contract-paused)) ERR-PAUSED)
    (match (map-get? lp-profiles { lp: tx-sender })
      profile
      (begin
        (map-set lp-profiles { lp: tx-sender }
          (merge profile { is-active: false })
        )
        (ok true)
      )
      ERR-NOT-REGISTERED
    )
  )
)

;; ============================================================
;; Public - Position Management
;; ============================================================

;; Open a new concentrated-liquidity position
(define-public (open-position
  (pair-id uint)
  (lower-tick int)
  (upper-tick int)
  (capital-amount uint)
  (notes (string-ascii 64)))
  (begin
    (asserts! (not (var-get contract-paused)) ERR-PAUSED)
    (asserts! (is-some (map-get? lp-profiles { lp: tx-sender })) ERR-NOT-REGISTERED)
    (asserts! (< lower-tick upper-tick) ERR-INVALID-RANGE)
    (asserts! (<= (range-width lower-tick upper-tick) MAX-RANGE-WIDTH) ERR-INVALID-RANGE)
    (asserts! (>= capital-amount MIN-CAPITAL-AMOUNT) ERR-INVALID-AMOUNT)

    (let
      (
        (profile (unwrap! (map-get? lp-profiles { lp: tx-sender }) ERR-NOT-REGISTERED))
        (active-count    (get active-position-count profile))
        (lifetime-count  (get lifetime-position-count profile))
        (last-action     (get last-action-block profile))
        (position-id     (+ (var-get total-positions-opened) u1))
        (slot            (mod lifetime-count MAX-POSITIONS-PER-LP))
      )
      (asserts! (< active-count MAX-POSITIONS-PER-LP) ERR-MAX-POSITIONS)
      (asserts!
        (>= (- stacks-block-height last-action) COOLDOWN-BLOCKS)
        ERR-COOLDOWN-ACTIVE
      )

      ;; Write the position record
      (map-set lp-positions { position-id: position-id }
        {
          lp:                   tx-sender,
          pair-id:              pair-id,
          lower-tick:           lower-tick,
          upper-tick:           upper-tick,
          capital-amount:       capital-amount,
          opened-at-block:      stacks-block-height,
          closed-at-block:      u0,
          last-rebalance-block: stacks-block-height,
          rebalance-count:      u0,
          il-absorbed-bp:       u0,
          peak-capital:         capital-amount,
          min-capital:          capital-amount,
          in-range-blocks:      u0,
          out-of-range-blocks:  u0,
          is-open:              true,
          notes:                notes
        }
      )

      (index-position tx-sender position-id slot)

      ;; Update LP profile
      (map-set lp-profiles { lp: tx-sender }
        (merge profile
          {
            last-active-block:       stacks-block-height,
            last-action-block:       stacks-block-height,
            total-capital-deployed:  (+ (get total-capital-deployed profile) capital-amount),
            active-position-count:   (+ active-count u1),
            lifetime-position-count: (+ lifetime-count u1)
          }
        )
      )

      ;; Update per-pair stats
      (let
        (
          (pair-stats
            (default-to
              { total-positions: u0, total-in-range-blocks: u0,
                total-blocks: u0, best-range-width: u0, avg-il-bp: u0 }
              (map-get? pair-lp-stats { lp: tx-sender, pair-id: pair-id })
            )
          )
        )
        (map-set pair-lp-stats { lp: tx-sender, pair-id: pair-id }
          (merge pair-stats
            { total-positions: (+ (get total-positions pair-stats) u1) }
          )
        )
      )

      (var-set total-positions-opened position-id)
      (take-capital-snapshot tx-sender capital-amount (+ active-count u1))
      (ok position-id)
    )
  )
)

;; Close a position, recording final capital and IL incurred
(define-public (close-position
  (position-id uint)
  (final-capital uint)
  (il-basis-points uint))
  (begin
    (asserts! (not (var-get contract-paused)) ERR-PAUSED)
    (asserts! (is-some (map-get? lp-profiles { lp: tx-sender })) ERR-NOT-REGISTERED)

    (let
      (
        (pos     (unwrap! (map-get? lp-positions { position-id: position-id }) ERR-POSITION-NOT-FOUND))
        (profile (unwrap! (map-get? lp-profiles { lp: tx-sender }) ERR-NOT-REGISTERED))
      )
      (asserts! (is-eq (get lp pos) tx-sender) ERR-NOT-AUTHORIZED)
      (asserts! (get is-open pos) ERR-POSITION-CLOSED)
      (asserts! (<= il-basis-points SCORE-PRECISION) ERR-INVALID-PARAM)

      (let
        (
          (new-withdrawn (+ (get total-capital-withdrawn profile) (get capital-amount pos)))
          (new-active
            (if (> (get active-position-count profile) u0)
              (- (get active-position-count profile) u1)
              u0
            )
          )
        )
        ;; Finalize position record
        (map-set lp-positions { position-id: position-id }
          (merge pos
            {
              closed-at-block: stacks-block-height,
              is-open:         false,
              il-absorbed-bp:  il-basis-points,
              min-capital:     (min-uint final-capital (get min-capital pos)),
              peak-capital:    (max-uint final-capital (get peak-capital pos))
            }
          )
        )

        ;; Update LP aggregate IL stats
        (map-set lp-profiles { lp: tx-sender }
          (merge profile
            {
              last-active-block:        stacks-block-height,
              last-action-block:        stacks-block-height,
              total-capital-withdrawn:  new-withdrawn,
              active-position-count:    new-active,
              il-event-count:           (+ (get il-event-count profile) u1),
              total-il-absorbed-bp:     (+ (get total-il-absorbed-bp profile) il-basis-points)
            }
          )
        )

        (var-set total-positions-closed (+ (var-get total-positions-closed) u1))
        (take-capital-snapshot tx-sender final-capital new-active)

        ;; Refresh and return new composite score
        (let ((new-score (refresh-lp-score tx-sender)))
          (ok new-score)
        )
      )
    )
  )
)

;; Rebalance an existing position - adjusts range and/or capital
(define-public (rebalance-position
  (position-id uint)
  (new-lower-tick int)
  (new-upper-tick int)
  (new-capital uint))
  (begin
    (asserts! (not (var-get contract-paused)) ERR-PAUSED)
    (asserts! (is-some (map-get? lp-profiles { lp: tx-sender })) ERR-NOT-REGISTERED)
    (asserts! (< new-lower-tick new-upper-tick) ERR-INVALID-RANGE)
    (asserts! (<= (range-width new-lower-tick new-upper-tick) MAX-RANGE-WIDTH) ERR-INVALID-RANGE)
    (asserts! (>= new-capital MIN-CAPITAL-AMOUNT) ERR-INVALID-AMOUNT)

    (let
      (
        (pos     (unwrap! (map-get? lp-positions { position-id: position-id }) ERR-POSITION-NOT-FOUND))
        (profile (unwrap! (map-get? lp-profiles { lp: tx-sender }) ERR-NOT-REGISTERED))
        (last-action (get last-action-block profile))
      )
      (asserts! (is-eq (get lp pos) tx-sender) ERR-NOT-AUTHORIZED)
      (asserts! (get is-open pos) ERR-POSITION-CLOSED)
      (asserts!
        (>= (- stacks-block-height last-action) COOLDOWN-BLOCKS)
        ERR-COOLDOWN-ACTIVE
      )

      ;; Update position with new range and capital
      (map-set lp-positions { position-id: position-id }
        (merge pos
          {
            lower-tick:           new-lower-tick,
            upper-tick:           new-upper-tick,
            capital-amount:       new-capital,
            last-rebalance-block: stacks-block-height,
            rebalance-count:      (+ (get rebalance-count pos) u1),
            peak-capital:         (max-uint new-capital (get peak-capital pos)),
            min-capital:          (min-uint new-capital (get min-capital pos))
          }
        )
      )

      ;; Increment LP-level rebalance counter
      (map-set lp-profiles { lp: tx-sender }
        (merge profile
          {
            last-active-block:       stacks-block-height,
            last-action-block:       stacks-block-height,
            rebalance-count:         (+ (get rebalance-count profile) u1),
            total-capital-deployed:  (+ (get total-capital-deployed profile) new-capital)
          }
        )
      )

      (take-capital-snapshot tx-sender new-capital (get active-position-count profile))

      (let ((new-score (refresh-lp-score tx-sender)))
        (ok new-score)
      )
    )
  )
)

;; ============================================================
;; Public - Data Submission (evaluator or owner only)
;; ============================================================

;; Submit range performance block deltas for a position
(define-public (record-range-data
  (lp principal)
  (position-id uint)
  (in-range-delta uint)
  (out-of-range-delta uint))
  (begin
    (asserts! (not (var-get contract-paused)) ERR-PAUSED)
    (asserts! (is-authorized) ERR-NOT-AUTHORIZED)
    (asserts! (is-some (map-get? lp-profiles { lp: lp })) ERR-NOT-REGISTERED)

    (let
      (
        (pos     (unwrap! (map-get? lp-positions { position-id: position-id }) ERR-POSITION-NOT-FOUND))
        (profile (unwrap! (map-get? lp-profiles { lp: lp }) ERR-NOT-REGISTERED))
      )
      (asserts! (is-eq (get lp pos) lp) ERR-NOT-AUTHORIZED)
      (asserts! (get is-open pos) ERR-POSITION-CLOSED)

      ;; Update position-level range counters
      (map-set lp-positions { position-id: position-id }
        (merge pos
          {
            in-range-blocks:     (+ (get in-range-blocks pos) in-range-delta),
            out-of-range-blocks: (+ (get out-of-range-blocks pos) out-of-range-delta)
          }
        )
      )

      ;; Update LP-level aggregate range counters
      (map-set lp-profiles { lp: lp }
        (merge profile
          {
            in-range-blocks:     (+ (get in-range-blocks profile) in-range-delta),
            out-of-range-blocks: (+ (get out-of-range-blocks profile) out-of-range-delta),
            last-active-block:   stacks-block-height
          }
        )
      )

      ;; Update per-pair range stats
      (let
        (
          (pair-stats
            (default-to
              { total-positions: u0, total-in-range-blocks: u0,
                total-blocks: u0, best-range-width: u0, avg-il-bp: u0 }
              (map-get? pair-lp-stats { lp: lp, pair-id: (get pair-id pos) })
            )
          )
          (new-total-blocks
            (+ (get total-blocks pair-stats) in-range-delta out-of-range-delta)
          )
          (new-in-range (+ (get total-in-range-blocks pair-stats) in-range-delta))
          (w (range-width (get lower-tick pos) (get upper-tick pos)))
          (current-best (get best-range-width pair-stats))
          (new-best
            (if (is-eq current-best u0) w (min-uint current-best w))
          )
        )
        (map-set pair-lp-stats { lp: lp, pair-id: (get pair-id pos) }
          (merge pair-stats
            {
              total-in-range-blocks: new-in-range,
              total-blocks:          new-total-blocks,
              best-range-width:      new-best
            }
          )
        )
      )

      (ok true)
    )
  )
)

;; Record an impermanent-loss event for an open position
(define-public (record-il-event
  (lp principal)
  (position-id uint)
  (il-basis-points uint)
  (capital-before uint)
  (capital-after uint)
  (price-deviation uint))
  (begin
    (asserts! (not (var-get contract-paused)) ERR-PAUSED)
    (asserts! (is-authorized) ERR-NOT-AUTHORIZED)
    (asserts! (is-some (map-get? lp-profiles { lp: lp })) ERR-NOT-REGISTERED)
    (asserts! (<= il-basis-points SCORE-PRECISION) ERR-INVALID-PARAM)

    (let
      (
        (pos      (unwrap! (map-get? lp-positions { position-id: position-id }) ERR-POSITION-NOT-FOUND))
        (profile  (unwrap! (map-get? lp-profiles { lp: lp }) ERR-NOT-REGISTERED))
        (event-id (+ (var-get il-event-counter) u1))
      )
      (asserts! (is-eq (get lp pos) lp) ERR-NOT-AUTHORIZED)
      (asserts! (get is-open pos) ERR-POSITION-CLOSED)

      ;; Append IL event log entry
      (map-set il-events { event-id: event-id }
        {
          lp:              lp,
          position-id:     position-id,
          block-recorded:  stacks-block-height,
          il-basis-points: il-basis-points,
          capital-before:  capital-before,
          capital-after:   capital-after,
          price-deviation: price-deviation
        }
      )

      ;; Update position IL total and capital extremes
      (map-set lp-positions { position-id: position-id }
        (merge pos
          {
            il-absorbed-bp: (+ (get il-absorbed-bp pos) il-basis-points),
            min-capital:    (min-uint capital-after (get min-capital pos)),
            peak-capital:   (max-uint capital-before (get peak-capital pos))
          }
        )
      )

      ;; Update LP profile IL aggregates
      (map-set lp-profiles { lp: lp }
        (merge profile
          {
            il-event-count:       (+ (get il-event-count profile) u1),
            total-il-absorbed-bp: (+ (get total-il-absorbed-bp profile) il-basis-points),
            last-active-block:    stacks-block-height
          }
        )
      )

      (var-set il-event-counter event-id)
      (var-set global-il-events (+ (var-get global-il-events) u1))

      ;; Refresh score and return event ID + new score
      (let ((new-score (refresh-lp-score lp)))
        (ok { event-id: event-id, new-score: new-score })
      )
    )
  )
)

;; Trigger a score recalculation for any registered LP
(define-public (refresh-score (lp principal))
  (begin
    (asserts! (not (var-get contract-paused)) ERR-PAUSED)
    (asserts! (is-some (map-get? lp-profiles { lp: lp })) ERR-NOT-REGISTERED)
    (let ((score (refresh-lp-score lp)))
      (ok score)
    )
  )
)

;; ============================================================
;; Read-Only Functions
;; ============================================================

(define-read-only (get-lp-profile (lp principal))
  (map-get? lp-profiles { lp: lp })
)

(define-read-only (get-position (position-id uint))
  (map-get? lp-positions { position-id: position-id })
)

(define-read-only (get-il-event (event-id uint))
  (map-get? il-events { event-id: event-id })
)

(define-read-only (get-pair-stats (lp principal) (pair-id uint))
  (map-get? pair-lp-stats { lp: lp, pair-id: pair-id })
)

(define-read-only (get-capital-snapshot (lp principal) (snapshot-id uint))
  (map-get? capital-snapshots { lp: lp, snapshot-id: snapshot-id })
)

(define-read-only (get-lp-snapshot-count (lp principal))
  (default-to u0 (get count (map-get? lp-snapshot-counter { lp: lp })))
)

(define-read-only (get-position-in-slot (lp principal) (slot uint))
  (map-get? lp-position-index { lp: lp, slot: slot })
)

(define-read-only (get-lp-composite-score (lp principal))
  (match (map-get? lp-profiles { lp: lp })
    profile (some (get composite-score profile))
    none
  )
)

(define-read-only (get-lp-tier (lp principal))
  (match (map-get? lp-profiles { lp: lp })
    profile (some (get tier profile))
    none
  )
)

(define-read-only (get-global-stats)
  {
    total-lps-registered:   (var-get total-lps-registered),
    total-positions-opened: (var-get total-positions-opened),
    total-positions-closed: (var-get total-positions-closed),
    global-il-events:       (var-get global-il-events),
    il-event-counter:       (var-get il-event-counter),
    contract-paused:        (var-get contract-paused),
    current-block:          stacks-block-height
  }
)

;; Returns in-range efficiency metrics for an LP
(define-read-only (get-range-efficiency (lp principal))
  (match (map-get? lp-profiles { lp: lp })
    profile
    (let
      (
        (in-range  (get in-range-blocks profile))
        (out-range (get out-of-range-blocks profile))
        (total     (+ in-range out-range))
      )
      (some {
        in-range-blocks:     in-range,
        out-of-range-blocks: out-range,
        total-blocks:        total,
        efficiency-bp:
          (if (is-eq total u0) u0 (/ (* in-range SCORE-PRECISION) total))
      })
    )
    none
  )
)

;; Returns IL summary statistics for an LP
(define-read-only (get-il-summary (lp principal))
  (match (map-get? lp-profiles { lp: lp })
    profile
    (let
      (
        (events   (get il-event-count profile))
        (total-il (get total-il-absorbed-bp profile))
      )
      (some {
        il-event-count:     events,
        total-il-bp:        total-il,
        avg-il-bp:          (if (is-eq events u0) u0 (/ total-il events)),
        lifetime-positions: (get lifetime-position-count profile)
      })
    )
    none
  )
)

(define-read-only (is-lp-registered (lp principal))
  (is-some (map-get? lp-profiles { lp: lp }))
)

(define-read-only (is-evaluator-approved (evaluator principal))
  (default-to false
    (get approved (map-get? approved-evaluators { evaluator: evaluator }))
  )
)

;; Simulate a composite score without persisting any state.
;; Useful for front-ends, bots, or testing scoring logic off-chain.
(define-read-only (simulate-score
  (in-range-blocks uint)
  (out-of-range-blocks uint)
  (il-event-count uint)
  (total-il-bp uint)
  (lifetime-positions uint)
  (peak-capital uint)
  (withdrawn uint)
  (last-active uint)
  (registered-at uint)
  (rebalances uint))
  (let
    (
      (total-blocks (+ in-range-blocks out-of-range-blocks))
      (range-score
        (calc-range-score in-range-blocks total-blocks u0)
      )
      (il-score
        (calc-il-score il-event-count total-il-bp lifetime-positions)
      )
      (stability-score
        (calc-stability-score
          peak-capital
          (if (>= peak-capital withdrawn) (- peak-capital withdrawn) u0)
          peak-capital
          withdrawn
        )
      )
      (activity-score
        (calc-activity-score last-active registered-at rebalances lifetime-positions)
      )
      (composite
        (compute-composite-score range-score il-score stability-score activity-score)
      )
    )
    {
      range-score:     range-score,
      il-score:        il-score,
      stability-score: stability-score,
      activity-score:  activity-score,
      composite-score: composite,
      tier:            (score-to-tier composite)
    }
  )
)
