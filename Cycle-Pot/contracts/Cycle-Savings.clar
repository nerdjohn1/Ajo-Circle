;; title: p2p-lending-circles
;; version: 1.0.2
;; summary: Rotating savings clubs (ajo/esusu/tontine) on Stacks - periodic contributions,
;;          per-cycle pot disbursement via predetermined position or competitive bidding.

;; ============================================================
;; CONSTANTS & ERROR CODES
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)

(define-constant ERR-NOT-AUTHORIZED        (err u100))
(define-constant ERR-CIRCLE-NOT-FOUND      (err u101))
(define-constant ERR-ALREADY-MEMBER        (err u102))
(define-constant ERR-NOT-MEMBER            (err u103))
(define-constant ERR-CIRCLE-FULL           (err u104))
(define-constant ERR-INVALID-AMOUNT        (err u105))
(define-constant ERR-ALREADY-CONTRIBUTED   (err u106))
(define-constant ERR-CYCLE-NOT-ACTIVE      (err u107))
(define-constant ERR-INVALID-PARAMS        (err u108))
(define-constant ERR-CIRCLE-NOT-OPEN       (err u109))
(define-constant ERR-ALREADY-RECEIVED      (err u110))
(define-constant ERR-INSUFFICIENT-POT      (err u111))
(define-constant ERR-PROTOCOL-PAUSED       (err u112))
(define-constant ERR-BID-TOO-LOW           (err u114))
(define-constant ERR-BIDDING-CLOSED        (err u115))
(define-constant ERR-NO-WINNER             (err u116))
(define-constant ERR-MEMBER-DEFAULTED      (err u118))
(define-constant ERR-STILL-ACTIVE          (err u119))
(define-constant ERR-DEADLINE-NOT-PASSED   (err u120))
(define-constant ERR-ZERO-REFUND           (err u121))

(define-constant MAX-MEMBERS          u20)
(define-constant MAX-PENALTY-RATE     u2000)
(define-constant PROTOCOL-FEE-BPS     u50)
(define-constant BASIS-POINTS         u10000)
(define-constant MIN-CYCLE-BLOCKS     u144)
(define-constant MAX-CYCLE-BLOCKS     u52560)
(define-constant MIN-CONTRIBUTION     u1000000)
(define-constant GRACE-PERIOD-BLOCKS  u72)
(define-constant MAX-BID-RATE         u5000)

;; ============================================================
;; DATA VARS
;; ============================================================

(define-data-var circle-nonce         uint      u0)
(define-data-var protocol-paused      bool      false)
(define-data-var protocol-treasury    principal CONTRACT-OWNER)
(define-data-var total-protocol-fees  uint      u0)

;; ============================================================
;; DATA MAPS
;; ============================================================

(define-map circles
  { circle-id: uint }
  {
    admin:               principal,
    name:                (string-ascii 64),
    contribution-amount: uint,
    cycle-length-blocks: uint,
    max-members:         uint,
    member-count:        uint,
    current-cycle:       uint,
    circle-start-block:  uint,
    cycle-start-block:   uint,
    status:              (string-ascii 8),
    use-bidding:         bool,
    penalty-rate:        uint,
    pot-balance:         uint,
    total-disbursed:     uint,
  }
)

(define-map circle-members
  { circle-id: uint, member: principal }
  {
    position:                uint,
    total-contributed:       uint,
    last-contribution-cycle: uint,
    has-received-pot:        bool,
    is-active:               bool,
    joined-at-block:         uint,
    penalty-balance:         uint,
    missed-cycles:           uint,
  }
)

(define-map position-to-member
  { circle-id: uint, position: uint }
  { member: principal }
)

(define-map cycle-contributions
  { circle-id: uint, cycle: uint, member: principal }
  {
    amount:               uint,
    contributed-at-block: uint,
    is-late:              bool,
  }
)

(define-map cycle-recipients
  { circle-id: uint, cycle: uint }
  {
    recipient:         principal,
    amount-received:   uint,
    received-at-block: uint,
    via-bid:           bool,
    bid-rate:          uint,
  }
)

(define-map cycle-bids
  { circle-id: uint, cycle: uint, bidder: principal }
  {
    bid-rate:     uint,
    bid-at-block: uint,
  }
)

(define-map cycle-bid-winners
  { circle-id: uint, cycle: uint }
  {
    winner:       principal,
    winning-rate: uint,
  }
)

;; ============================================================
;; READ-ONLY
;; ============================================================

(define-read-only (get-circle (circle-id uint))
  (map-get? circles { circle-id: circle-id })
)

(define-read-only (get-member (circle-id uint) (member principal))
  (map-get? circle-members { circle-id: circle-id, member: member })
)

(define-read-only (get-contribution (circle-id uint) (cycle uint) (member principal))
  (map-get? cycle-contributions { circle-id: circle-id, cycle: cycle, member: member })
)

(define-read-only (get-cycle-recipient (circle-id uint) (cycle uint))
  (map-get? cycle-recipients { circle-id: circle-id, cycle: cycle })
)

(define-read-only (get-position-member (circle-id uint) (position uint))
  (map-get? position-to-member { circle-id: circle-id, position: position })
)

(define-read-only (get-bid (circle-id uint) (cycle uint) (bidder principal))
  (map-get? cycle-bids { circle-id: circle-id, cycle: cycle, bidder: bidder })
)

(define-read-only (get-bid-winner (circle-id uint) (cycle uint))
  (map-get? cycle-bid-winners { circle-id: circle-id, cycle: cycle })
)

(define-read-only (get-protocol-stats)
  {
    total-circles: (var-get circle-nonce),
    total-fees:    (var-get total-protocol-fees),
    paused:        (var-get protocol-paused),
    treasury:      (var-get protocol-treasury),
  }
)

(define-read-only (get-cycle-deadline (circle-id uint))
  (match (map-get? circles { circle-id: circle-id })
    circle (some (+ (get cycle-start-block circle) (get cycle-length-blocks circle)))
    none
  )
)

(define-read-only (is-contribution-window-open (circle-id uint))
  (match (map-get? circles { circle-id: circle-id })
    circle
      (and
        (is-eq (get status circle) "active")
        (<= stacks-block-height
            (+ (get cycle-start-block circle) (get cycle-length-blocks circle)))
      )
    false
  )
)

(define-read-only (estimate-pot-payout (circle-id uint))
  (match (map-get? circles { circle-id: circle-id })
    circle
      (let (
        (pot (get pot-balance circle))
        (fee (/ (* pot PROTOCOL-FEE-BPS) BASIS-POINTS))
      )
        (some { gross: pot, fee: fee, net: (- pot fee) })
      )
    none
  )
)

;; ============================================================
;; PRIVATE HELPERS
;; ============================================================

(define-private (apply-penalty (amount uint) (rate uint))
  (/ (* amount rate) BASIS-POINTS)
)

(define-private (compute-fee (amount uint))
  (/ (* amount PROTOCOL-FEE-BPS) BASIS-POINTS)
)

;; Returns plain bool - no response wrapper - so callers never need try!
(define-private (advance-cycle
    (circle-id uint)
    (circle {
      admin:               principal,
      name:                (string-ascii 64),
      contribution-amount: uint,
      cycle-length-blocks: uint,
      max-members:         uint,
      member-count:        uint,
      current-cycle:       uint,
      circle-start-block:  uint,
      cycle-start-block:   uint,
      status:              (string-ascii 8),
      use-bidding:         bool,
      penalty-rate:        uint,
      pot-balance:         uint,
      total-disbursed:     uint,
    })
    (leftover uint)
    (disbursed uint)
  )
  (let (
    (completed  (get current-cycle circle))
    (next-cycle (+ completed u1))
    (is-last    (>= completed (get member-count circle)))
  )
    (map-set circles { circle-id: circle-id }
      (merge circle {
        current-cycle:     (if is-last completed next-cycle),
        status:            (if is-last "ended" "active"),
        pot-balance:       (if is-last u0 leftover),
        total-disbursed:   (+ (get total-disbursed circle) disbursed),
        cycle-start-block: (if is-last (get cycle-start-block circle) stacks-block-height),
      })
    )
    (print {
      event:           "cycle-advanced",
      circle-id:       circle-id,
      completed-cycle: completed,
      next-cycle:      next-cycle,
      circle-ended:    is-last,
    })
    true
  )
)

;; ============================================================
;; PROTOCOL ADMIN
;; ============================================================

(define-public (set-paused (paused bool))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (var-set protocol-paused paused)
    (ok paused)
  )
)

(define-public (set-treasury (new-treasury principal))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    ;; validate: treasury must be a standard account, not a contract principal
    (asserts! (is-standard new-treasury) ERR-INVALID-PARAMS)
    (var-set protocol-treasury new-treasury)
    (ok new-treasury)
  )
)

(define-public (collect-protocol-fees)
  (let (
    (fees     (var-get total-protocol-fees))
    (treasury (var-get protocol-treasury))
  )
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (asserts! (> fees u0) ERR-INSUFFICIENT-POT)
    (var-set total-protocol-fees u0)
    (as-contract (stx-transfer? fees tx-sender treasury))
  )
)

;; ============================================================
;; CIRCLE LIFECYCLE
;; ============================================================

(define-public (create-circle
    (name                (string-ascii 64))
    (contribution-amount uint)
    (cycle-length-blocks uint)
    (max-members         uint)
    (use-bidding         bool)
    (penalty-rate        uint)
  )
  (let ((new-id (+ (var-get circle-nonce) u1)))
    (asserts! (not (var-get protocol-paused)) ERR-PROTOCOL-PAUSED)
    ;; validate name is non-empty before storing
    (asserts! (> (len name) u0) ERR-INVALID-PARAMS)
    (asserts! (>= contribution-amount MIN-CONTRIBUTION) ERR-INVALID-AMOUNT)
    (asserts! (and
                (>= cycle-length-blocks MIN-CYCLE-BLOCKS)
                (<= cycle-length-blocks MAX-CYCLE-BLOCKS))
              ERR-INVALID-PARAMS)
    (asserts! (and (>= max-members u2) (<= max-members MAX-MEMBERS)) ERR-INVALID-PARAMS)
    (asserts! (<= penalty-rate MAX-PENALTY-RATE) ERR-INVALID-PARAMS)

    (var-set circle-nonce new-id)
    (map-set circles { circle-id: new-id }
      {
        admin:               tx-sender,
        name:                name,
        contribution-amount: contribution-amount,
        cycle-length-blocks: cycle-length-blocks,
        max-members:         max-members,
        member-count:        u0,
        current-cycle:       u0,
        circle-start-block:  u0,
        cycle-start-block:   u0,
        status:              "open",
        use-bidding:         use-bidding,
        penalty-rate:        penalty-rate,
        pot-balance:         u0,
        total-disbursed:     u0,
      }
    )
    (print { event: "circle-created", circle-id: new-id, admin: tx-sender, name: name })
    (ok new-id)
  )
)

(define-public (join-circle (circle-id uint))
  (begin
    ;; validate circle-id is within the range of created circles before any map access
    (asserts! (and (> circle-id u0) (<= circle-id (var-get circle-nonce))) ERR-CIRCLE-NOT-FOUND)
    (let (
      (circle       (unwrap! (map-get? circles { circle-id: circle-id }) ERR-CIRCLE-NOT-FOUND))
      (new-position (+ (get member-count circle) u1))
    )
      (asserts! (not (var-get protocol-paused)) ERR-PROTOCOL-PAUSED)
      (asserts! (is-eq (get status circle) "open") ERR-CIRCLE-NOT-OPEN)
      (asserts! (is-none (map-get? circle-members { circle-id: circle-id, member: tx-sender }))
                ERR-ALREADY-MEMBER)
      (asserts! (<= new-position (get max-members circle)) ERR-CIRCLE-FULL)

      (map-set circle-members { circle-id: circle-id, member: tx-sender }
        {
          position:                new-position,
          total-contributed:       u0,
          last-contribution-cycle: u0,
          has-received-pot:        false,
          is-active:               true,
          joined-at-block:         stacks-block-height,
          penalty-balance:         u0,
          missed-cycles:           u0,
        }
      )
      (map-set position-to-member { circle-id: circle-id, position: new-position }
        { member: tx-sender }
      )
      (map-set circles { circle-id: circle-id } (merge circle { member-count: new-position }))
      (print { event: "member-joined", circle-id: circle-id, member: tx-sender, position: new-position })
      (ok new-position)
    )
  )
)

(define-public (start-circle (circle-id uint))
  (begin
    (asserts! (and (> circle-id u0) (<= circle-id (var-get circle-nonce))) ERR-CIRCLE-NOT-FOUND)
    (let ((circle (unwrap! (map-get? circles { circle-id: circle-id }) ERR-CIRCLE-NOT-FOUND)))
      (asserts! (not (var-get protocol-paused)) ERR-PROTOCOL-PAUSED)
      (asserts! (is-eq (get admin circle) tx-sender) ERR-NOT-AUTHORIZED)
      (asserts! (is-eq (get status circle) "open") ERR-CIRCLE-NOT-OPEN)
      (asserts! (>= (get member-count circle) u2) ERR-INVALID-PARAMS)

      (map-set circles { circle-id: circle-id }
        (merge circle {
          status:             "active",
          current-cycle:      u1,
          circle-start-block: stacks-block-height,
          cycle-start-block:  stacks-block-height,
        })
      )
      (print { event: "circle-started", circle-id: circle-id, start-block: stacks-block-height })
      (ok true)
    )
  )
)

(define-public (pause-circle (circle-id uint))
  (begin
    (asserts! (and (> circle-id u0) (<= circle-id (var-get circle-nonce))) ERR-CIRCLE-NOT-FOUND)
    (let ((circle (unwrap! (map-get? circles { circle-id: circle-id }) ERR-CIRCLE-NOT-FOUND)))
      (asserts! (is-eq (get admin circle) tx-sender) ERR-NOT-AUTHORIZED)
      (asserts! (is-eq (get status circle) "active") ERR-CYCLE-NOT-ACTIVE)
      (map-set circles { circle-id: circle-id } (merge circle { status: "paused" }))
      (print { event: "circle-paused", circle-id: circle-id })
      (ok true)
    )
  )
)

(define-public (resume-circle (circle-id uint))
  (begin
    (asserts! (and (> circle-id u0) (<= circle-id (var-get circle-nonce))) ERR-CIRCLE-NOT-FOUND)
    (let ((circle (unwrap! (map-get? circles { circle-id: circle-id }) ERR-CIRCLE-NOT-FOUND)))
      (asserts! (is-eq (get admin circle) tx-sender) ERR-NOT-AUTHORIZED)
      (asserts! (is-eq (get status circle) "paused") ERR-CYCLE-NOT-ACTIVE)
      (map-set circles { circle-id: circle-id }
        (merge circle { status: "active", cycle-start-block: stacks-block-height })
      )
      (print { event: "circle-resumed", circle-id: circle-id })
      (ok true)
    )
  )
)

;; ============================================================
;; CONTRIBUTIONS
;; ============================================================

(define-public (contribute (circle-id uint))
  (begin
    (asserts! (and (> circle-id u0) (<= circle-id (var-get circle-nonce))) ERR-CIRCLE-NOT-FOUND)
    (let (
      (caller         tx-sender)
      (circle         (unwrap! (map-get? circles { circle-id: circle-id }) ERR-CIRCLE-NOT-FOUND))
      (member         (unwrap! (map-get? circle-members { circle-id: circle-id, member: tx-sender }) ERR-NOT-MEMBER))
      (current-cycle  (get current-cycle circle))
      (contribution   (get contribution-amount circle))
      (cycle-deadline (+ (get cycle-start-block circle) (get cycle-length-blocks circle)))
      (grace-end      (+ (get cycle-start-block circle) GRACE-PERIOD-BLOCKS))
      (is-late        (> stacks-block-height grace-end))
      (late-penalty   (if is-late (apply-penalty contribution (get penalty-rate circle)) u0))
      (total-due      (+ contribution late-penalty))
    )
      (asserts! (not (var-get protocol-paused)) ERR-PROTOCOL-PAUSED)
      (asserts! (is-eq (get status circle) "active") ERR-CYCLE-NOT-ACTIVE)
      (asserts! (get is-active member) ERR-MEMBER-DEFAULTED)
      (asserts! (<= stacks-block-height cycle-deadline) ERR-CYCLE-NOT-ACTIVE)
      (asserts! (is-none (map-get? cycle-contributions
                  { circle-id: circle-id, cycle: current-cycle, member: caller }))
                ERR-ALREADY-CONTRIBUTED)

      (try! (stx-transfer? total-due caller (as-contract tx-sender)))

      (map-set cycle-contributions { circle-id: circle-id, cycle: current-cycle, member: caller }
        { amount: contribution, contributed-at-block: stacks-block-height, is-late: is-late }
      )
      (map-set circle-members { circle-id: circle-id, member: caller }
        (merge member {
          total-contributed:       (+ (get total-contributed member) contribution),
          last-contribution-cycle: current-cycle,
          penalty-balance:         (+ (get penalty-balance member) late-penalty),
        })
      )
      (map-set circles { circle-id: circle-id }
        (merge circle { pot-balance: (+ (get pot-balance circle) total-due) })
      )
      (print {
        event:     "contributed",
        circle-id: circle-id,
        cycle:     current-cycle,
        member:    caller,
        amount:    contribution,
        penalty:   late-penalty,
        is-late:   is-late,
      })
      (ok total-due)
    )
  )
)

;; ============================================================
;; BIDDING
;; ============================================================

(define-public (place-bid (circle-id uint) (bid-rate uint))
  (begin
    (asserts! (and (> circle-id u0) (<= circle-id (var-get circle-nonce))) ERR-CIRCLE-NOT-FOUND)
    (let (
      (caller             tx-sender)
      (circle             (unwrap! (map-get? circles { circle-id: circle-id }) ERR-CIRCLE-NOT-FOUND))
      (member             (unwrap! (map-get? circle-members { circle-id: circle-id, member: tx-sender }) ERR-NOT-MEMBER))
      (current-cycle      (get current-cycle circle))
      (bidding-window-end (+ (get cycle-start-block circle)
                             (/ (get cycle-length-blocks circle) u2)))
    )
      (asserts! (not (var-get protocol-paused)) ERR-PROTOCOL-PAUSED)
      (asserts! (is-eq (get status circle) "active") ERR-CYCLE-NOT-ACTIVE)
      (asserts! (get use-bidding circle) ERR-NOT-AUTHORIZED)
      (asserts! (get is-active member) ERR-MEMBER-DEFAULTED)
      (asserts! (not (get has-received-pot member)) ERR-ALREADY-RECEIVED)
      (asserts! (<= stacks-block-height bidding-window-end) ERR-BIDDING-CLOSED)
      (asserts! (and (> bid-rate u0) (<= bid-rate MAX-BID-RATE)) ERR-BID-TOO-LOW)
      (asserts! (is-some (map-get? cycle-contributions
                  { circle-id: circle-id, cycle: current-cycle, member: caller }))
                ERR-NOT-MEMBER)

      (map-set cycle-bids { circle-id: circle-id, cycle: current-cycle, bidder: caller }
        { bid-rate: bid-rate, bid-at-block: stacks-block-height }
      )
      (print { event: "bid-placed", circle-id: circle-id, cycle: current-cycle, bidder: caller, rate: bid-rate })
      (ok true)
    )
  )
)

;; Admin selects the highest-rate bidder as winner for the current cycle.
;; winning-rate must match the stored bid-rate for the chosen winner.
(define-public (select-bid-winner (circle-id uint) (winner principal) (winning-rate uint))
  (begin
    (asserts! (and (> circle-id u0) (<= circle-id (var-get circle-nonce))) ERR-CIRCLE-NOT-FOUND)
    ;; validate winner is a standard principal before using in map operations
    (asserts! (is-standard winner) ERR-INVALID-PARAMS)
    (let (
      (circle        (unwrap! (map-get? circles { circle-id: circle-id }) ERR-CIRCLE-NOT-FOUND))
      (current-cycle (get current-cycle circle))
      (bid           (unwrap! (map-get? cycle-bids
                        { circle-id: circle-id, cycle: current-cycle, bidder: winner })
                      ERR-NO-WINNER))
    )
      (asserts! (is-eq (get admin circle) tx-sender) ERR-NOT-AUTHORIZED)
      (asserts! (is-eq (get status circle) "active") ERR-CYCLE-NOT-ACTIVE)
      (asserts! (get use-bidding circle) ERR-NOT-AUTHORIZED)
      (asserts! (is-eq (get bid-rate bid) winning-rate) ERR-BID-TOO-LOW)
      (asserts! (is-none (map-get? cycle-bid-winners { circle-id: circle-id, cycle: current-cycle }))
                ERR-ALREADY-RECEIVED)

      (map-set cycle-bid-winners { circle-id: circle-id, cycle: current-cycle }
        { winner: winner, winning-rate: winning-rate }
      )
      (print {
        event:     "bid-winner-selected",
        circle-id: circle-id,
        cycle:     current-cycle,
        winner:    winner,
        rate:      winning-rate,
      })
      (ok true)
    )
  )
)

;; ============================================================
;; DISBURSEMENT - POSITION-BASED
;; ============================================================

;; Disburse pot to the member whose position matches the current cycle number.
;; Anyone can call this after the cycle deadline has passed.
(define-public (disburse-pot (circle-id uint))
  (begin
    (asserts! (and (> circle-id u0) (<= circle-id (var-get circle-nonce))) ERR-CIRCLE-NOT-FOUND)
    (let (
      (circle         (unwrap! (map-get? circles { circle-id: circle-id }) ERR-CIRCLE-NOT-FOUND))
      (current-cycle  (get current-cycle circle))
      (cycle-deadline (+ (get cycle-start-block circle) (get cycle-length-blocks circle)))
      (pos-entry      (unwrap! (map-get? position-to-member
                         { circle-id: circle-id, position: current-cycle })
                       ERR-NO-WINNER))
      (recipient      (get member pos-entry))
      (member         (unwrap! (map-get? circle-members { circle-id: circle-id, member: recipient })
                       ERR-NOT-MEMBER))
      (pot            (get pot-balance circle))
      (fee            (compute-fee pot))
      (net-payout     (- pot fee))
    )
      (asserts! (not (var-get protocol-paused)) ERR-PROTOCOL-PAUSED)
      (asserts! (is-eq (get status circle) "active") ERR-CYCLE-NOT-ACTIVE)
      (asserts! (not (get use-bidding circle)) ERR-NOT-AUTHORIZED)
      (asserts! (> stacks-block-height cycle-deadline) ERR-DEADLINE-NOT-PASSED)
      (asserts! (not (get has-received-pot member)) ERR-ALREADY-RECEIVED)
      (asserts! (> pot u0) ERR-INSUFFICIENT-POT)
      (asserts! (is-none (map-get? cycle-recipients { circle-id: circle-id, cycle: current-cycle }))
                ERR-ALREADY-RECEIVED)

      (try! (as-contract (stx-transfer? net-payout tx-sender recipient)))
      (var-set total-protocol-fees (+ (var-get total-protocol-fees) fee))

      (map-set circle-members { circle-id: circle-id, member: recipient }
        (merge member { has-received-pot: true })
      )
      (map-set cycle-recipients { circle-id: circle-id, cycle: current-cycle }
        {
          recipient:         recipient,
          amount-received:   net-payout,
          received-at-block: stacks-block-height,
          via-bid:           false,
          bid-rate:          u0,
        }
      )
      (advance-cycle circle-id circle u0 net-payout)
      (print {
        event:     "pot-disbursed",
        circle-id: circle-id,
        cycle:     current-cycle,
        recipient: recipient,
        amount:    net-payout,
        fee:       fee,
      })
      (ok net-payout)
    )
  )
)

;; ============================================================
;; DISBURSEMENT - BID-BASED
;; ============================================================

;; Disburse pot to the selected bid winner.
;; The winner's discount (bid-rate % of pot) rolls over as leftover to the next cycle.
;; Anyone can call this after the cycle deadline has passed and a winner is selected.
(define-public (disburse-pot-bid (circle-id uint))
  (begin
    (asserts! (and (> circle-id u0) (<= circle-id (var-get circle-nonce))) ERR-CIRCLE-NOT-FOUND)
    (let (
      (circle         (unwrap! (map-get? circles { circle-id: circle-id }) ERR-CIRCLE-NOT-FOUND))
      (current-cycle  (get current-cycle circle))
      (cycle-deadline (+ (get cycle-start-block circle) (get cycle-length-blocks circle)))
      (winner-entry   (unwrap! (map-get? cycle-bid-winners
                         { circle-id: circle-id, cycle: current-cycle })
                       ERR-NO-WINNER))
      (winner         (get winner winner-entry))
      (winning-rate   (get winning-rate winner-entry))
      (member         (unwrap! (map-get? circle-members { circle-id: circle-id, member: winner })
                       ERR-NOT-MEMBER))
      (pot            (get pot-balance circle))
      (discount       (/ (* pot winning-rate) BASIS-POINTS))
      (gross-payout   (- pot discount))
      (fee            (compute-fee gross-payout))
      (net-payout     (- gross-payout fee))
    )
      (asserts! (not (var-get protocol-paused)) ERR-PROTOCOL-PAUSED)
      (asserts! (is-eq (get status circle) "active") ERR-CYCLE-NOT-ACTIVE)
      (asserts! (get use-bidding circle) ERR-NOT-AUTHORIZED)
      (asserts! (> stacks-block-height cycle-deadline) ERR-DEADLINE-NOT-PASSED)
      (asserts! (not (get has-received-pot member)) ERR-ALREADY-RECEIVED)
      (asserts! (> pot u0) ERR-INSUFFICIENT-POT)
      (asserts! (is-none (map-get? cycle-recipients { circle-id: circle-id, cycle: current-cycle }))
                ERR-ALREADY-RECEIVED)

      (try! (as-contract (stx-transfer? net-payout tx-sender winner)))
      (var-set total-protocol-fees (+ (var-get total-protocol-fees) fee))

      (map-set circle-members { circle-id: circle-id, member: winner }
        (merge member { has-received-pot: true })
      )
      (map-set cycle-recipients { circle-id: circle-id, cycle: current-cycle }
        {
          recipient:         winner,
          amount-received:   net-payout,
          received-at-block: stacks-block-height,
          via-bid:           true,
          bid-rate:          winning-rate,
        }
      )
      ;; Discount stays in the pot as leftover for subsequent cycles
      (advance-cycle circle-id circle discount net-payout)
      (print {
        event:     "pot-disbursed-bid",
        circle-id: circle-id,
        cycle:     current-cycle,
        winner:    winner,
        amount:    net-payout,
        fee:       fee,
        discount:  discount,
      })
      (ok net-payout)
    )
  )
)

;; ============================================================
;; DEFAULT HANDLING
;; ============================================================

;; Admin marks a member as defaulted after the grace period expires with no contribution.
;; Defaulted members lose is-active status and cannot contribute or bid going forward.
(define-public (mark-default (circle-id uint) (defaulter principal))
  (begin
    (asserts! (and (> circle-id u0) (<= circle-id (var-get circle-nonce))) ERR-CIRCLE-NOT-FOUND)
    ;; validate defaulter is a standard principal before using in map operations
    (asserts! (is-standard defaulter) ERR-INVALID-PARAMS)
    (let (
      (circle        (unwrap! (map-get? circles { circle-id: circle-id }) ERR-CIRCLE-NOT-FOUND))
      (member        (unwrap! (map-get? circle-members { circle-id: circle-id, member: defaulter })
                      ERR-NOT-MEMBER))
      (current-cycle (get current-cycle circle))
      (grace-end     (+ (get cycle-start-block circle) GRACE-PERIOD-BLOCKS))
    )
      (asserts! (is-eq (get admin circle) tx-sender) ERR-NOT-AUTHORIZED)
      (asserts! (is-eq (get status circle) "active") ERR-CYCLE-NOT-ACTIVE)
      (asserts! (> stacks-block-height grace-end) ERR-DEADLINE-NOT-PASSED)
      (asserts! (get is-active member) ERR-MEMBER-DEFAULTED)
      (asserts! (is-none (map-get? cycle-contributions
                  { circle-id: circle-id, cycle: current-cycle, member: defaulter }))
                ERR-ALREADY-CONTRIBUTED)

      (map-set circle-members { circle-id: circle-id, member: defaulter }
        (merge member {
          is-active:     false,
          missed-cycles: (+ (get missed-cycles member) u1),
        })
      )
      (print {
        event:     "member-defaulted",
        circle-id: circle-id,
        cycle:     current-cycle,
        member:    defaulter,
      })
      (ok true)
    )
  )
)

;; ============================================================
;; REFUNDS
;; ============================================================

;; Members who contributed but whose circle ended abnormally (paused indefinitely, etc.)
;; can claim a refund of their total-contributed amount when the circle is in "ended" status
;; and they have not yet received the pot.
;;
;; NOTE: This is a best-effort safety valve. In a healthy circle every member receives
;; the pot exactly once, so has-received-pot guards against double-withdrawal.
(define-public (claim-refund (circle-id uint))
  (begin
    (asserts! (and (> circle-id u0) (<= circle-id (var-get circle-nonce))) ERR-CIRCLE-NOT-FOUND)
    (let (
      (caller  tx-sender)
      (circle  (unwrap! (map-get? circles { circle-id: circle-id }) ERR-CIRCLE-NOT-FOUND))
      (member  (unwrap! (map-get? circle-members { circle-id: circle-id, member: caller })
                 ERR-NOT-MEMBER))
      (refund  (get total-contributed member))
    )
      (asserts! (is-eq (get status circle) "ended") ERR-STILL-ACTIVE)
      (asserts! (not (get has-received-pot member)) ERR-ALREADY-RECEIVED)
      (asserts! (> refund u0) ERR-ZERO-REFUND)

      ;; Mark member as having received so they cannot claim again
      (map-set circle-members { circle-id: circle-id, member: caller }
        (merge member { has-received-pot: true, total-contributed: u0 })
      )
      (try! (as-contract (stx-transfer? refund tx-sender caller)))
      (print {
        event:     "refund-claimed",
        circle-id: circle-id,
        member:    caller,
        amount:    refund,
      })
      (ok refund)
    )
  )
)