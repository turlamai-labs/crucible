#lang racket/base
;; Bounded, host-owned evidence association. No client JSON is accepted by
;; the save operation: callers can reference only an actual verified result.
(require json "verification-evidence.rkt")
(provide make-verification-session session-verify! session-save!)
(struct verification-session (lock generation current saver))
(struct retained (generation evidence))
(define (make-verification-session saver)
  (verification-session (make-semaphore 1) (box 0) (box #f) saver))

;; A new request invalidates the previous selection immediately, before
;; doing any verification. Late results cannot replace a newer selection.
;; 'verify is a trusted domain function, not supplied by the browser.
(define (session-verify! session verify . args)
  (define lock (verification-session-lock session))
  (define current (verification-session-current session))
  (define generation (verification-session-generation session))
  (define id
    (call-with-semaphore lock
      (lambda ()
        (define next (add1 (unbox generation)))
        (set-box! generation next)
        (set-box! current #f)
        next)))
  (define raw (apply verify args))
  (define evidence (capture-verification-evidence raw))
  (define result (string->jsexpr raw))
  (call-with-semaphore lock
    (lambda ()
      (if (= id (unbox generation))
          (begin
            (set-box! current (retained id evidence))
            (hash-set result 'verificationId (number->string id)))
          ;; Explicitly label a late response so it cannot be shown as the
          ;; current verification or offered for export.
          (hasheq 'ok #f 'status "verification-superseded" 'verificationId 'null)))))

(define (session-save! session id)
  (define-values (snapshot status)
    (call-with-semaphore (verification-session-lock session)
      (lambda ()
        (define item (unbox (verification-session-current session)))
        (cond
          [(not item) (values #f "no-verification")]
          [(not (and (string? id) (equal? id (number->string (retained-generation item)))))
           (values #f "verification-stale")]
          [else (values (retained-evidence item) #f)]))))
  ;; A save action captures the matching immutable snapshot before opening
  ;; the modal dialog. A subsequent selection cannot change its contents.
  (if snapshot
      ((verification-session-saver session) snapshot)
      (hasheq 'ok #f 'status status 'file 'null)))

(module+ test
  (require rackunit racket/file racket/runtime-path
           "domain.rkt" "verification-save.rkt")
  (define-runtime-path examples "../examples")
  (define valid-path (path->string (build-path examples "plan.sim.json")))
  (define temp (make-temporary-file "flashpilot-verification-session-~a" 'directory))
  (dynamic-wind
    void
    (lambda ()
      (define target (build-path temp "saved.json"))
      (define dialog-count 0)
      (define session
        (make-verification-session
         (make-verification-saver (lambda () #t)
           (lambda () (set! dialog-count (add1 dialog-count)) target))))
      (check-equal? (hash-ref (session-save! session "1") 'status) "no-verification")
      (define first (session-verify! session domain:verify-plan valid-path))
      (check-true (hash-ref first 'ok))
      (define first-id (hash-ref first 'verificationId))
      (define second (session-verify! session domain:verify-plan (string-append valid-path ".missing")))
      (define second-id (hash-ref second 'verificationId))
      (check-false (hash-ref second 'ok))
      (check-not-equal? first-id second-id)
      (check-equal? (hash-ref (session-save! session first-id) 'status) "verification-stale")
      (check-equal? (hash-ref (session-save! session second) 'status) "verification-stale")
      (check-equal? dialog-count 0)
      (check-equal? (hash-ref (session-save! session second-id) 'status) "saved")
      (check-equal? dialog-count 1)
      (check-equal? (hash-ref (call-with-input-file target read-json) 'verification)
                    (hash-remove second 'verificationId))
      (check-equal? (hash-ref (session-save! session second-id) 'status) "destination-exists")
      ;; A crashed verification must clear the prior exportable result.
      (check-exn exn:fail? (lambda () (session-verify! session (lambda () (error 'verify "failed")))))
      (check-equal? (hash-ref (session-save! session second-id) 'status) "no-verification")
      ;; A late completion must not replace a newer response.
      (define started (make-semaphore 0))
      (define resume (make-semaphore 0))
      (define late (box #f))
      (define older
        (thread
         (lambda ()
           (set-box! late
             (session-verify! session
               (lambda () (semaphore-post started) (semaphore-wait resume)
                 (domain:verify-plan valid-path)))))))
      (unless (sync/timeout 5 started) (error 'test "verification did not start"))
      (define newest (session-verify! session domain:verify-fixture "sim-can"))
      (semaphore-post resume)
      (unless (sync/timeout 5 older) (error 'test "late verification did not finish"))
      (check-equal? (hash-ref (unbox late) 'status) "verification-superseded")
      (check-true (hash-ref newest 'ok))
      (check-equal? (hash-ref (session-save! session (hash-ref newest 'verificationId)) 'status)
                    "destination-exists")
      ;; A new verification during the dialog must not change what is saved.
      (define during-target (build-path temp "during-dialog.json"))
      (define during #f)
      (set! during
        (make-verification-session
          (make-verification-saver (lambda () #t)
            (lambda ()
              (session-verify! during domain:verify-plan (string-append valid-path ".missing"))
              during-target))))
      (define before-dialog (session-verify! during domain:verify-plan valid-path))
      (check-equal? (hash-ref (session-save! during (hash-ref before-dialog 'verificationId)) 'status) "saved")
      (check-equal? (hash-ref (call-with-input-file during-target read-json) 'verification)
                    (hash-remove before-dialog 'verificationId)))
    (lambda () (delete-directory/files temp))))
