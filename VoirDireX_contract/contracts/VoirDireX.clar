;; VoirDireX
;; Impartial jury selection through on-chain randomization and bias-resistant paneling mechanics.
;; Each case defines a jury pool, candidates register, and a verifiable random draw
;; selects the final panel after the voir-dire challenge phase.

;; ---------------------------------------------------------------------------
;; Constants
;; ---------------------------------------------------------------------------

(define-constant CONTRACT-OWNER tx-sender)

(define-constant ERR-NOT-OWNER             (err u100))
(define-constant ERR-CASE-NOT-FOUND        (err u101))
(define-constant ERR-CASE-ALREADY-EXISTS   (err u102))
(define-constant ERR-CASE-NOT-OPEN         (err u103))
(define-constant ERR-CASE-NOT-IN-CHALLENGE (err u104))
(define-constant ERR-CASE-NOT-DRAWABLE     (err u105))
(define-constant ERR-ALREADY-REGISTERED    (err u106))
(define-constant ERR-NOT-REGISTERED        (err u107))
(define-constant ERR-CANDIDATE-EXCUSED     (err u108))
(define-constant ERR-CANDIDATE-CHALLENGED  (err u109))
(define-constant ERR-CHALLENGE-LIMIT       (err u110))
(define-constant ERR-POOL-TOO-SMALL        (err u111))
(define-constant ERR-UNAUTHORIZED          (err u112))
(define-constant ERR-INVALID-PARAM         (err u113))
(define-constant ERR-ALREADY-DRAWN         (err u114))

;; Case status codes
(define-constant STATUS-OPEN       u1)  ;; accepting candidate registrations
(define-constant STATUS-CHALLENGE  u2)  ;; voir-dire challenge phase
(define-constant STATUS-DRAWABLE   u3)  ;; ready for random draw
(define-constant STATUS-CLOSED     u4)  ;; jury selected, case locked

;; Hard limits
(define-constant MAX-JURY-SIZE   u24)
(define-constant MAX-PEREMPTORY  u12)   ;; max peremptory challenges per side
(define-constant MAX-POOL-SIZE   u200)  ;; max candidates per case
(define-constant MAX-CASES       u1000)

;; ---------------------------------------------------------------------------
;; Data maps and vars
;; ---------------------------------------------------------------------------

;; Core case record
(define-map cases
  { case-id: uint }
  {
    title:               (string-ascii 128),
    judge:               principal,
    jury-size:           uint,        ;; number of jurors to seat
    peremptory-limit:    uint,        ;; peremptory challenges allowed per side
    pool-count:          uint,        ;; total registered candidates
    excused-count:       uint,        ;; candidates removed for cause
    challenged-count:    uint,        ;; candidates removed by peremptory
    status:              uint,
    created-at-block:    uint,
    challenge-end-block: uint,        ;; block at which challenge phase closes
    seed-block:          uint,        ;; block whose hash seeds the draw
    jury-drawn:          bool
  }
)

;; Candidate record per case
(define-map candidates
  { case-id: uint, candidate: principal }
  {
    index:      uint,   ;; registration order (1-based)
    excused:    bool,   ;; removed for cause by judge
    challenged: bool,   ;; removed by peremptory challenge
    seated:     bool    ;; selected as juror in final draw
  }
)

;; Ordered candidate list (index -> principal) for deterministic enumeration
(define-map candidate-by-index
  { case-id: uint, index: uint }
  { candidate: principal }
)

;; Peremptory challenge tracking per side (prosecution = true, defense = false)
(define-map peremptory-used
  { case-id: uint, prosecution: bool }
  { count: uint }
)

;; Global case counter
(define-data-var case-counter uint u0)

;; Pending ownership transfer target
(define-data-var pending-owner (optional principal) none)

;; ---------------------------------------------------------------------------
;; Read-only helpers
;; ---------------------------------------------------------------------------

(define-read-only (get-case (case-id uint))
  (map-get? cases { case-id: case-id })
)

(define-read-only (get-candidate (case-id uint) (who principal))
  (map-get? candidates { case-id: case-id, candidate: who })
)

(define-read-only (get-candidate-by-index (case-id uint) (index uint))
  (map-get? candidate-by-index { case-id: case-id, index: index })
)

(define-read-only (get-peremptory-used (case-id uint) (prosecution bool))
  (default-to
    { count: u0 }
    (map-get? peremptory-used { case-id: case-id, prosecution: prosecution })
  )
)

(define-read-only (get-case-count)
  (var-get case-counter)
)

;; Returns true when a candidate is registered and neither excused nor challenged
(define-read-only (is-eligible (case-id uint) (who principal))
  (match (map-get? candidates { case-id: case-id, candidate: who })
    rec (and (not (get excused rec)) (not (get challenged rec)))
    false
  )
)

;; Returns true when a candidate was ultimately seated as a juror
(define-read-only (is-juror (case-id uint) (who principal))
  (match (map-get? candidates { case-id: case-id, candidate: who })
    rec (get seated rec)
    false
  )
)

;; Rich summary of a case
(define-read-only (get-case-summary (case-id uint))
  (match (map-get? cases { case-id: case-id })
    c (some {
        title:            (get title c),
        judge:            (get judge c),
        jury-size:        (get jury-size c),
        peremptory-limit: (get peremptory-limit c),
        pool-count:       (get pool-count c),
        excused-count:    (get excused-count c),
        challenged-count: (get challenged-count c),
        eligible-count:   (- (- (get pool-count c) (get excused-count c)) (get challenged-count c)),
        status:           (get status c),
        jury-drawn:       (get jury-drawn c),
        seed-block:       (get seed-block c)
      })
    none
  )
)

;; Rich status of a single candidate
(define-read-only (get-candidate-status (case-id uint) (who principal))
  (match (map-get? candidates { case-id: case-id, candidate: who })
    rec (some {
          index:      (get index rec),
          excused:    (get excused rec),
          challenged: (get challenged rec),
          seated:     (get seated rec),
          eligible:   (and (not (get excused rec)) (not (get challenged rec)))
        })
    none
  )
)

;; ---------------------------------------------------------------------------
;; Private utilities
;; ---------------------------------------------------------------------------

;; Derive a pseudo-random uint from the committed seed block hash plus case entropy.
;; We fold the first 16 bytes of the block id-header-hash into a uint and XOR
;; with case-specific values so different cases on the same block get different seeds.
(define-private (derive-seed (seed-blk uint) (case-id uint) (pool-count uint))
  (let
    (
      (bh       (unwrap-panic (get-stacks-block-info? id-header-hash seed-blk)))
      (hash-u   (buff-to-uint-be (unwrap-panic (as-max-len? (unwrap-panic (slice? bh u0 u16)) u16))))
    )
    (bit-xor (bit-xor hash-u (* case-id u999983)) (* pool-count u100003))
  )
)

;; One step of a linear congruential generator (Knuth multiplier / increment).
(define-private (lcg-next (state uint))
  (mod
    (+ (* state u6364136223846793005) u1442695040888963407)
    u340282366920938463463374607431768211455
  )
)

;; ---------------------------------------------------------------------------
;; Reservoir-sampling draw fold helper
;;
;; Accumulator: {
;;   seed: uint,
;;   seats-left: uint,        -- seats still to fill
;;   eligible-left: uint,     -- eligible candidates not yet visited
;;   case-id: uint,
;;   pool-count: uint
;; }
;;
;; For each candidate index we:
;;   1. Skip if beyond pool or no seats remain.
;;   2. Skip ineligible (excused / challenged) candidates.
;;   3. For eligible candidates apply reservoir sampling:
;;      pick = seed mod eligible-left
;;      if pick < seats-left  => seat this candidate
;; ---------------------------------------------------------------------------

(define-private (draw-step
    (idx uint)
    (acc {
      seed:          uint,
      seats-left:    uint,
      eligible-left: uint,
      case-id:       uint,
      pool-count:    uint
    }))
  (let
    (
      (case-id       (get case-id acc))
      (pool-count    (get pool-count acc))
      (seats-left    (get seats-left acc))
      (eligible-left (get eligible-left acc))
      (seed          (get seed acc))
    )
    ;; Short-circuit: nothing left to do, or index is out of range
    (if (or (> idx pool-count) (is-eq seats-left u0))
      acc
      (match (map-get? candidate-by-index { case-id: case-id, index: idx })
        entry
        (let ((candidate (get candidate entry))
              (new-seed  (lcg-next seed)))
          (match (map-get? candidates { case-id: case-id, candidate: candidate })
            rec
            (if (or (get excused rec) (get challenged rec))
              ;; Ineligible - advance seed only
              (merge acc { seed: new-seed })
              ;; Eligible - reservoir sample decision
              (let ((pick (mod new-seed eligible-left)))
                (if (< pick seats-left)
                  ;; Select this candidate as a juror
                  (begin
                    (map-set candidates
                      { case-id: case-id, candidate: candidate }
                      (merge rec { seated: true })
                    )
                    {
                      seed:          new-seed,
                      seats-left:    (- seats-left u1),
                      eligible-left: (- eligible-left u1),
                      case-id:       case-id,
                      pool-count:    pool-count
                    }
                  )
                  ;; Not selected this round
                  (merge acc { seed: new-seed, eligible-left: (- eligible-left u1) })
                )
              )
            )
            ;; No candidate record found (should not happen) - advance seed
            (merge acc { seed: new-seed })
          )
        )
        ;; No index entry - skip
        acc
      )
    )
  )
)

;; ---------------------------------------------------------------------------
;; Public functions - case lifecycle
;; ---------------------------------------------------------------------------

;; Create a new case. Only the contract owner may call this.
;;   title             - human-readable case name
;;   judge             - principal who administers challenges
;;   jury-size         - jurors to seat (2-24)
;;   peremptory-limit  - max peremptory strikes per side (1-12)
;;   challenge-duration - blocks the challenge phase remains open (10-10000)
(define-public (create-case
    (title             (string-ascii 128))
    (judge             principal)
    (jury-size         uint)
    (peremptory-limit  uint)
    (challenge-duration uint))
  (let ((new-id (+ (var-get case-counter) u1)))
    (asserts! (is-eq tx-sender CONTRACT-OWNER)                          ERR-NOT-OWNER)
    (asserts! (and (>= jury-size u2) (<= jury-size MAX-JURY-SIZE))      ERR-INVALID-PARAM)
    (asserts! (and (>= peremptory-limit u1)
                   (<= peremptory-limit MAX-PEREMPTORY))                ERR-INVALID-PARAM)
    (asserts! (and (>= challenge-duration u10)
                   (<= challenge-duration u10000))                      ERR-INVALID-PARAM)
    (asserts! (<= new-id MAX-CASES)                                     ERR-INVALID-PARAM)
    (map-set cases { case-id: new-id }
      {
        title:               title,
        judge:               judge,
        jury-size:           jury-size,
        peremptory-limit:    peremptory-limit,
        pool-count:          u0,
        excused-count:       u0,
        challenged-count:    u0,
        status:              STATUS-OPEN,
        created-at-block:    stacks-block-height,
        challenge-end-block: u0,
        seed-block:          u0,
        jury-drawn:          false
      }
    )
    (var-set case-counter new-id)
    (ok new-id)
  )
)

;; Advance an OPEN case into the challenge phase.
;; Only the case judge may call this.
(define-public (open-challenge-phase (case-id uint) (challenge-duration uint))
  (let ((case (unwrap! (map-get? cases { case-id: case-id }) ERR-CASE-NOT-FOUND)))
    (asserts! (is-eq tx-sender (get judge case))          ERR-UNAUTHORIZED)
    (asserts! (is-eq (get status case) STATUS-OPEN)       ERR-CASE-NOT-OPEN)
    (asserts! (and (>= challenge-duration u10)
                   (<= challenge-duration u10000))         ERR-INVALID-PARAM)
    (map-set cases { case-id: case-id }
      (merge case {
        status:              STATUS-CHALLENGE,
        challenge-end-block: (+ stacks-block-height challenge-duration)
      })
    )
    (ok true)
  )
)

;; After the challenge window has elapsed the judge calls this to commit a
;; future seed block and transition the case to DRAWABLE status.
;; The seed block is set 1 block ahead so its hash is unpredictable at call time.
(define-public (finalize-challenge-phase (case-id uint))
  (let
    (
      (case     (unwrap! (map-get? cases { case-id: case-id }) ERR-CASE-NOT-FOUND))
      (eligible (- (- (get pool-count case) (get excused-count case))
                   (get challenged-count case)))
    )
    (asserts! (is-eq tx-sender (get judge case))                   ERR-UNAUTHORIZED)
    (asserts! (is-eq (get status case) STATUS-CHALLENGE)           ERR-CASE-NOT-IN-CHALLENGE)
    (asserts! (>= stacks-block-height (get challenge-end-block case)) ERR-INVALID-PARAM)
    (asserts! (>= eligible (get jury-size case))                   ERR-POOL-TOO-SMALL)
    (map-set cases { case-id: case-id }
      (merge case {
        status:     STATUS-DRAWABLE,
        seed-block: (+ stacks-block-height u1)
      })
    )
    (ok true)
  )
)

;; Emergency close - only the contract owner. Useful for mistrials.
;; Forces STATUS-CLOSED without performing a draw.
(define-public (close-case-emergency (case-id uint))
  (let ((case (unwrap! (map-get? cases { case-id: case-id }) ERR-CASE-NOT-FOUND)))
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-OWNER)
    (map-set cases { case-id: case-id }
      (merge case { status: STATUS-CLOSED })
    )
    (ok true)
  )
)

;; ---------------------------------------------------------------------------
;; Public functions - candidate registration
;; ---------------------------------------------------------------------------

;; Any principal may register as a candidate while the case is OPEN.
;; Returns the 1-based pool index assigned to the caller.
(define-public (register-candidate (case-id uint))
  (let
    (
      (case      (unwrap! (map-get? cases { case-id: case-id }) ERR-CASE-NOT-FOUND))
      (new-index (+ (get pool-count case) u1))
    )
    (asserts! (is-eq (get status case) STATUS-OPEN)                  ERR-CASE-NOT-OPEN)
    (asserts! (< (get pool-count case) MAX-POOL-SIZE)                ERR-INVALID-PARAM)
    (asserts! (is-none (map-get? candidates
                { case-id: case-id, candidate: tx-sender }))         ERR-ALREADY-REGISTERED)
    (map-set candidates
      { case-id: case-id, candidate: tx-sender }
      { index: new-index, excused: false, challenged: false, seated: false }
    )
    (map-set candidate-by-index
      { case-id: case-id, index: new-index }
      { candidate: tx-sender }
    )
    (map-set cases { case-id: case-id }
      (merge case { pool-count: new-index })
    )
    (ok new-index)
  )
)

;; ---------------------------------------------------------------------------
;; Public functions - voir-dire challenges
;; ---------------------------------------------------------------------------

;; Judge removes a candidate for cause (no limit).
;; Must be called during STATUS-CHALLENGE.
(define-public (excuse-for-cause (case-id uint) (candidate principal))
  (let
    (
      (case (unwrap! (map-get? cases { case-id: case-id })                       ERR-CASE-NOT-FOUND))
      (rec  (unwrap! (map-get? candidates { case-id: case-id, candidate: candidate }) ERR-NOT-REGISTERED))
    )
    (asserts! (is-eq tx-sender (get judge case))            ERR-UNAUTHORIZED)
    (asserts! (is-eq (get status case) STATUS-CHALLENGE)    ERR-CASE-NOT-IN-CHALLENGE)
    (asserts! (not (get excused rec))                        ERR-CANDIDATE-EXCUSED)
    (asserts! (not (get challenged rec))                     ERR-CANDIDATE-CHALLENGED)
    (map-set candidates
      { case-id: case-id, candidate: candidate }
      (merge rec { excused: true })
    )
    (map-set cases { case-id: case-id }
      (merge case { excused-count: (+ (get excused-count case) u1) })
    )
    (ok true)
  )
)

;; A side exercises a peremptory challenge against a candidate.
;;   prosecution - true for the prosecution side, false for the defense side
;; The judge principal records challenges on behalf of each side.
;; Each side is limited to peremptory-limit strikes.
(define-public (peremptory-challenge
    (case-id     uint)
    (candidate   principal)
    (prosecution bool))
  (let
    (
      (case     (unwrap! (map-get? cases { case-id: case-id })                       ERR-CASE-NOT-FOUND))
      (rec      (unwrap! (map-get? candidates { case-id: case-id, candidate: candidate }) ERR-NOT-REGISTERED))
      (used-rec (get-peremptory-used case-id prosecution))
      (used     (get count used-rec))
    )
    (asserts! (is-eq tx-sender (get judge case))            ERR-UNAUTHORIZED)
    (asserts! (is-eq (get status case) STATUS-CHALLENGE)    ERR-CASE-NOT-IN-CHALLENGE)
    (asserts! (not (get excused rec))                        ERR-CANDIDATE-EXCUSED)
    (asserts! (not (get challenged rec))                     ERR-CANDIDATE-CHALLENGED)
    (asserts! (< used (get peremptory-limit case))          ERR-CHALLENGE-LIMIT)
    (map-set candidates
      { case-id: case-id, candidate: candidate }
      (merge rec { challenged: true })
    )
    (map-set peremptory-used
      { case-id: case-id, prosecution: prosecution }
      { count: (+ used u1) }
    )
    (map-set cases { case-id: case-id }
      (merge case { challenged-count: (+ (get challenged-count case) u1) })
    )
    (ok true)
  )
)

;; ---------------------------------------------------------------------------
;; Public functions - random jury draw
;; ---------------------------------------------------------------------------

;; Execute the random jury draw using reservoir sampling seeded by the committed
;; block hash. Anyone may call this once the seed block has been mined.
;; The function iterates over all 200 possible pool slots via fold and marks
;; winners with seated = true in their candidate record.
(define-public (draw-jury (case-id uint))
  (let
    (
      (case       (unwrap! (map-get? cases { case-id: case-id }) ERR-CASE-NOT-FOUND))
      (seed-blk   (get seed-block case))
      (pool-count (get pool-count case))
      (jury-size  (get jury-size case))
      (eligible   (- (- pool-count (get excused-count case)) (get challenged-count case)))
      (seed       (derive-seed seed-blk case-id pool-count))
    )
    (asserts! (is-eq (get status case) STATUS-DRAWABLE)          ERR-CASE-NOT-DRAWABLE)
    (asserts! (not (get jury-drawn case))                         ERR-ALREADY-DRAWN)
    ;; Seed block must already be mined so its hash is available
    (asserts! (> stacks-block-height seed-blk)                   ERR-INVALID-PARAM)
    (asserts! (>= eligible jury-size)                             ERR-POOL-TOO-SMALL)
    ;; Run reservoir sampling across all possible pool indices (u1..u200)
    (fold draw-step
      (list
        u1   u2   u3   u4   u5   u6   u7   u8   u9   u10
        u11  u12  u13  u14  u15  u16  u17  u18  u19  u20
        u21  u22  u23  u24  u25  u26  u27  u28  u29  u30
        u31  u32  u33  u34  u35  u36  u37  u38  u39  u40
        u41  u42  u43  u44  u45  u46  u47  u48  u49  u50
        u51  u52  u53  u54  u55  u56  u57  u58  u59  u60
        u61  u62  u63  u64  u65  u66  u67  u68  u69  u70
        u71  u72  u73  u74  u75  u76  u77  u78  u79  u80
        u81  u82  u83  u84  u85  u86  u87  u88  u89  u90
        u91  u92  u93  u94  u95  u96  u97  u98  u99  u100
        u101 u102 u103 u104 u105 u106 u107 u108 u109 u110
        u111 u112 u113 u114 u115 u116 u117 u118 u119 u120
        u121 u122 u123 u124 u125 u126 u127 u128 u129 u130
        u131 u132 u133 u134 u135 u136 u137 u138 u139 u140
        u141 u142 u143 u144 u145 u146 u147 u148 u149 u150
        u151 u152 u153 u154 u155 u156 u157 u158 u159 u160
        u161 u162 u163 u164 u165 u166 u167 u168 u169 u170
        u171 u172 u173 u174 u175 u176 u177 u178 u179 u180
        u181 u182 u183 u184 u185 u186 u187 u188 u189 u190
        u191 u192 u193 u194 u195 u196 u197 u198 u199 u200
      )
      {
        seed:          seed,
        seats-left:    jury-size,
        eligible-left: eligible,
        case-id:       case-id,
        pool-count:    pool-count
      }
    )
    ;; Lock the case
    (map-set cases { case-id: case-id }
      (merge case { status: STATUS-CLOSED, jury-drawn: true })
    )
    (ok true)
  )
)

;; ---------------------------------------------------------------------------
;; Ownership management
;; ---------------------------------------------------------------------------

;; Record a pending ownership transfer. The new owner must be accepted in a
;; separate transaction (pattern provided for safety; full enforcement requires
;; migrating CONTRACT-OWNER to a data-var in a future version).
(define-public (propose-owner (new-owner principal))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-OWNER)
    (var-set pending-owner (some new-owner))
    (ok true)
  )
)

(define-read-only (get-pending-owner)
  (var-get pending-owner)
)
