;; credit-scorer
;; Assesses borrower creditworthiness using on-chain and off-chain data
;; Provides automated credit scoring for peer-to-peer lending platform

;; constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-authorized (err u101))
(define-constant err-invalid-amount (err u102))
(define-constant err-borrower-not-found (err u103))
(define-constant err-loan-not-found (err u104))
(define-constant err-invalid-score (err u105))
(define-constant err-already-assessed (err u106))
(define-constant err-insufficient-history (err u107))
(define-constant min-credit-score u300)
(define-constant max-credit-score u850)
(define-constant min-assessment-period u144) ;; ~24 hours in blocks

;; credit score tiers
(define-constant excellent-credit u750)
(define-constant good-credit u650)
(define-constant fair-credit u550)
(define-constant poor-credit u450)

;; data maps and vars
(define-map borrower-profiles 
    principal 
    {
        credit-score: uint,
        total-borrowed: uint,
        total-repaid: uint,
        active-loans: uint,
        defaults: uint,
        last-assessment: uint,
        assessment-count: uint,
        verified: bool
    }
)

(define-map loan-applications 
    uint 
    {
        borrower: principal,
        amount: uint,
        purpose: (string-ascii 64),
        term-blocks: uint,
        interest-rate: uint,
        collateral-amount: uint,
        requested-at: uint,
        assessed: bool,
        approved: bool,
        credit-score-at-request: uint
    }
)

(define-map credit-assessments 
    { borrower: principal, assessment-id: uint }
    {
        transaction-volume: uint,
        transaction-frequency: uint,
        account-age: uint,
        collateral-ratio: uint,
        repayment-history-score: uint,
        on-chain-activity-score: uint,
        final-score: uint,
        risk-tier: (string-ascii 20),
        assessed-at: uint,
        assessor: principal
    }
)

(define-map authorized-assessors 
    principal 
    { active: bool, added-at: uint, assessments-completed: uint }
)

(define-map loan-performance 
    uint 
    {
        loan-id: uint,
        borrower: principal,
        original-amount: uint,
        payments-made: uint,
        payments-missed: uint,
        current-balance: uint,
        status: (string-ascii 20),
        last-payment: uint
    }
)

(define-map risk-parameters 
    (string-ascii 32)
    { weight: uint, threshold: uint, enabled: bool }
)

(define-data-var next-loan-id uint u1)
(define-data-var next-assessment-id uint u1)
(define-data-var total-borrowers uint u0)
(define-data-var total-assessments uint u0)
(define-data-var platform-default-rate uint u0)

;; Initialize contract owner as first assessor
(map-set authorized-assessors contract-owner {
    active: true,
    added-at: stacks-block-height,
    assessments-completed: u0
})

;; Initialize risk parameters
(map-set risk-parameters "transaction-volume" { weight: u25, threshold: u1000000, enabled: true })
(map-set risk-parameters "account-age" { weight: u20, threshold: u1000, enabled: true })
(map-set risk-parameters "repayment-history" { weight: u30, threshold: u80, enabled: true })
(map-set risk-parameters "collateral-ratio" { weight: u15, threshold: u120, enabled: true })
(map-set risk-parameters "activity-score" { weight: u10, threshold: u50, enabled: true })

;; private functions
(define-private (is-authorized-assessor (user principal))
    (match (map-get? authorized-assessors user)
        assessor-data (get active assessor-data)
        false
    )
)

(define-private (increment-loan-id)
    (let ((current-id (var-get next-loan-id)))
        (var-set next-loan-id (+ current-id u1))
        current-id
    )
)

(define-private (increment-assessment-id)
    (let ((current-id (var-get next-assessment-id)))
        (var-set next-assessment-id (+ current-id u1))
        current-id
    )
)

(define-private (calculate-account-age-score (account-age uint))
    (if (>= account-age u5000) ;; ~1 year
        u100
        (if (>= account-age u2000) ;; ~4 months
            u75
            (if (>= account-age u500) ;; ~1 month
                u50
                u25
            )
        )
    )
)

(define-private (calculate-transaction-score (volume uint) (frequency uint))
    (let ((volume-score (if (>= volume u10000000) u100
                         (if (>= volume u5000000) u80
                          (if (>= volume u1000000) u60
                           (if (>= volume u500000) u40 u20)))))
          (frequency-score (if (>= frequency u100) u100
                            (if (>= frequency u50) u80
                             (if (>= frequency u25) u60
                              (if (>= frequency u10) u40 u20))))))
        (/ (+ volume-score frequency-score) u2)
    )
)

(define-private (calculate-repayment-score (total-borrowed uint) (total-repaid uint) (defaults uint))
    (if (is-eq total-borrowed u0)
        u50 ;; neutral score for new borrowers
        (let ((repayment-ratio (/ (* total-repaid u100) total-borrowed))
              (default-penalty (* defaults u10)))
            (if (>= repayment-ratio u95)
                (if (is-eq defaults u0) u100 (- u100 default-penalty))
                (if (>= repayment-ratio u80)
                    (- u80 default-penalty)
                    (if (>= repayment-ratio u60)
                        (- u60 default-penalty)
                        (- u40 default-penalty)
                    )
                )
            )
        )
    )
)

(define-private (determine-risk-tier (score uint))
    (if (>= score excellent-credit)
        "excellent"
        (if (>= score good-credit)
            "good"
            (if (>= score fair-credit)
                "fair"
                (if (>= score poor-credit)
                    "poor"
                    "high-risk"
                )
            )
        )
    )
)

(define-private (calculate-final-score (transaction-score uint) (age-score uint) (repayment-score uint) (collateral-score uint))
    (let ((weighted-score (+ 
                            (* transaction-score u25)
                            (* age-score u20)
                            (* repayment-score u30)
                            (* collateral-score u15)
                            u1000)) ;; base score adjustment
          (final-score (/ weighted-score u100)))
        (if (> final-score max-credit-score)
            max-credit-score
            (if (< final-score min-credit-score)
                min-credit-score
                final-score
            )
        )
    )
)

;; public functions
(define-public (add-authorized-assessor (new-assessor principal))
    (begin
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (map-set authorized-assessors new-assessor {
            active: true,
            added-at: stacks-block-height,
            assessments-completed: u0
        })
        (ok true)
    )
)

(define-public (submit-loan-application (amount uint) (purpose (string-ascii 64)) (term-blocks uint) (collateral-amount uint))
    (let ((loan-id (increment-loan-id)))
        (asserts! (> amount u0) err-invalid-amount)
        (asserts! (> term-blocks u0) err-invalid-amount)
        (map-set loan-applications loan-id {
            borrower: tx-sender,
            amount: amount,
            purpose: purpose,
            term-blocks: term-blocks,
            interest-rate: u0, ;; to be determined by assessment
            collateral-amount: collateral-amount,
            requested-at: stacks-block-height,
            assessed: false,
            approved: false,
            credit-score-at-request: u0
        })
        (ok loan-id)
    )
)

(define-public (assess-creditworthiness 
    (borrower principal) 
    (transaction-volume uint) 
    (transaction-frequency uint) 
    (account-age uint)
    (collateral-ratio uint))
    (let ((assessment-id (increment-assessment-id))
          (current-profile (default-to 
                            { credit-score: u0, total-borrowed: u0, total-repaid: u0, 
                              active-loans: u0, defaults: u0, last-assessment: u0, 
                              assessment-count: u0, verified: false }
                            (map-get? borrower-profiles borrower)))
          (transaction-score (calculate-transaction-score transaction-volume transaction-frequency))
          (age-score (calculate-account-age-score account-age))
          (repayment-score (calculate-repayment-score 
                           (get total-borrowed current-profile)
                           (get total-repaid current-profile)
                           (get defaults current-profile)))
          (final-score (calculate-final-score transaction-score age-score repayment-score collateral-ratio))
          (risk-tier (determine-risk-tier final-score)))
        
        (asserts! (is-authorized-assessor tx-sender) err-not-authorized)
        (asserts! (>= (- stacks-block-height (get last-assessment current-profile)) min-assessment-period) err-already-assessed)
        
        (map-set credit-assessments { borrower: borrower, assessment-id: assessment-id } {
            transaction-volume: transaction-volume,
            transaction-frequency: transaction-frequency,
            account-age: account-age,
            collateral-ratio: collateral-ratio,
            repayment-history-score: repayment-score,
            on-chain-activity-score: transaction-score,
            final-score: final-score,
            risk-tier: risk-tier,
            assessed-at: stacks-block-height,
            assessor: tx-sender
        })
        
        (map-set borrower-profiles borrower 
            (merge current-profile {
                credit-score: final-score,
                last-assessment: stacks-block-height,
                assessment-count: (+ (get assessment-count current-profile) u1),
                verified: true
            })
        )
        
        (if (is-eq (get assessment-count current-profile) u0)
            (var-set total-borrowers (+ (var-get total-borrowers) u1))
            true
        )
        
        (var-set total-assessments (+ (var-get total-assessments) u1))
        
        (let ((assessor-data (unwrap-panic (map-get? authorized-assessors tx-sender))))
            (map-set authorized-assessors tx-sender 
                (merge assessor-data {
                    assessments-completed: (+ (get assessments-completed assessor-data) u1)
                })
            )
        )
        
        (ok { assessment-id: assessment-id, credit-score: final-score, risk-tier: risk-tier })
    )
)

(define-public (update-loan-performance (loan-id uint) (payments-made uint) (payments-missed uint) (current-balance uint) (status (string-ascii 20)))
    (begin
        (asserts! (is-authorized-assessor tx-sender) err-not-authorized)
        (match (map-get? loan-applications loan-id)
            loan-data (begin
                (map-set loan-performance loan-id {
                    loan-id: loan-id,
                    borrower: (get borrower loan-data),
                    original-amount: (get amount loan-data),
                    payments-made: payments-made,
                    payments-missed: payments-missed,
                    current-balance: current-balance,
                    status: status,
                    last-payment: stacks-block-height
                })
                (ok true)
            )
            err-loan-not-found
        )
    )
)

(define-public (approve-loan (loan-id uint) (interest-rate uint))
    (begin
        (asserts! (is-authorized-assessor tx-sender) err-not-authorized)
        (match (map-get? loan-applications loan-id)
            loan-data (begin
                (let ((borrower-profile (unwrap-panic (map-get? borrower-profiles (get borrower loan-data)))))
                    (asserts! (get verified borrower-profile) err-insufficient-history)
                    (asserts! (>= (get credit-score borrower-profile) fair-credit) err-invalid-score)
                    (map-set loan-applications loan-id 
                        (merge loan-data {
                            assessed: true,
                            approved: true,
                            interest-rate: interest-rate,
                            credit-score-at-request: (get credit-score borrower-profile)
                        })
                    )
                    (ok true)
                )
            )
            err-loan-not-found
        )
    )
)

;; read-only functions
(define-read-only (get-borrower-profile (borrower principal))
    (map-get? borrower-profiles borrower)
)

(define-read-only (get-loan-application (loan-id uint))
    (map-get? loan-applications loan-id)
)

(define-read-only (get-credit-assessment (borrower principal) (assessment-id uint))
    (map-get? credit-assessments { borrower: borrower, assessment-id: assessment-id })
)

(define-read-only (get-loan-performance (loan-id uint))
    (map-get? loan-performance loan-id)
)

(define-read-only (get-assessor-info (assessor principal))
    (map-get? authorized-assessors assessor)
)

(define-read-only (get-risk-parameter (param-name (string-ascii 32)))
    (map-get? risk-parameters param-name)
)

(define-read-only (get-platform-stats)
    {
        total-borrowers: (var-get total-borrowers),
        total-assessments: (var-get total-assessments),
        default-rate: (var-get platform-default-rate),
        next-loan-id: (var-get next-loan-id),
        min-credit-score: min-credit-score,
        max-credit-score: max-credit-score
    }
)
