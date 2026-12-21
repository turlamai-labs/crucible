#lang racket/base
(require rackunit json racket/file racket/runtime-path "../app/domain.rkt")

(define-runtime-path examples "../examples")

(module+ test
  (define status (string->jsexpr (domain:bench-status)))
  (check-equal? (hash-ref status 'mode) "simulator")
  (check-equal? (simplify-path (string->path (hash-ref status 'fixtures)) #f)
                (simplify-path examples #f))
  (check-true (hash-ref status 'ready))
  (parameterize ([current-fixtures-directory (lambda () #f)])
    (check-equal? (hash-ref (string->jsexpr (domain:bench-status)) 'fixtures)
                  'null))
  (parameterize ([current-fixtures-directory (lambda () (error 'fixture "unavailable"))])
    (check-equal? (hash-ref (string->jsexpr (domain:bench-status)) 'fixtures)
                  'null))
  (check-true (hash-ref (string->jsexpr (domain:bench-validate)) 'ok))
  (check-true (hash-ref (string->jsexpr (domain:verify-plan
                                         (path->string (build-path examples "plan.sim.json"))))
                       'ok))
  ;; Exercise the same domain operation as the new Glaze simulator route.
  (define events '())
  (define report
    (parameterize ([current-domain-event-sink
                    (lambda (name payload)
                      (set! events (cons (cons name (string->jsexpr payload)) events)))])
      (string->jsexpr
       (domain:flash-plan (path->string (build-path examples "plan.sim.json"))))))
  (check-equal? (hash-ref report 'schema) "crucible.report/v1")
  (check-true (hash-ref report 'ok))
  (check-equal? (hash-ref report 'transport) "sim-uds (embedded bench)")
  (check-true (positive? (length (hash-ref report 'steps))))
  (check-true (pair? events))
  (check-true (andmap (lambda (e) (and (eq? (car e) 'plan-progress)
                                       (hash? (cdr e)))) events))
  (define failed
    (string->jsexpr (domain:flash-plan
                     (path->string (build-path examples "missing-simulator-plan.json")))))
  (check-false (hash-ref failed 'ok))
  (check-equal? (hash-ref failed 'schema) "crucible.report/v1")
  (check-equal? (hash-ref failed 'steps) '()))

(module+ test
  (define mismatched (make-temporary-file "crucible-mismatch-~a.json"))
  (dynamic-wind
    void
    (lambda ()
      (call-with-output-file mismatched #:exists 'truncate
        (lambda (out) (write-json (hasheq 'segments (list (hasheq 'address "0x1000" 'data "AABB"))
                  'expectedFingerprint "0000000000000000") out)))
      (define path (path->string mismatched))
      (check-false (hash-ref (string->jsexpr (domain:verify-plan path)) 'ok))
      (define blocked (string->jsexpr (domain:flash-plan path)))
      (check-false (hash-ref blocked 'ok))
      (check-equal? (hash-ref blocked 'steps) '())
      ;; The remote preflight must fail on fingerprint, not on connection.
      (define remote (string->jsexpr
                      (domain:flash-plan-remote path
                                               "{\"host\":\"127.0.0.1\",\"port\":1}")))
      (check-false (hash-ref remote 'ok))
      (check-equal? (hash-ref remote 'steps) '())
      (check-regexp-match #rx"fingerprint" (hash-ref remote 'error)))
    (lambda () (delete-file mismatched))))
