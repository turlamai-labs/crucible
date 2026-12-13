#lang racket/base
(require rackunit json racket/file racket/runtime-path "../app/domain.rkt"
         flashpilot/diagnostics/doip/doip)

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
  (check-equal? (hash-ref report 'schema) "flashpilot.report/v1")
  (check-true (hash-ref report 'ok))
  (check-equal? (hash-ref report 'transport) "sim-uds (embedded bench)")
  (define expected-steps '("identity" "diagnostic-session" "security-access" "erase" "download" "verify" "ecu-reset"))
  (check-equal? (map (lambda (s) (hash-ref s 'step)) (hash-ref report 'steps)) expected-steps)
  (check-equal? (map (lambda (e) (hash-ref (cdr e) 'step)) (reverse events)) expected-steps)
  (check-true (hash-ref (string->jsexpr (domain:dtc-read)) 'ok))
  (check-true (pair? events))
  (check-true (andmap (lambda (e) (and (eq? (car e) 'plan-progress)
                                       (hash? (cdr e)))) events))
  (define failed
    (string->jsexpr (domain:flash-plan
                     (path->string (build-path examples "missing-simulator-plan.json")))))
  (check-false (hash-ref failed 'ok))
  (check-equal? (hash-ref failed 'schema) "flashpilot.report/v1")
  (check-equal? (hash-ref failed 'steps) '()))

(module+ test
  (define mismatched (make-temporary-file "flashpilot-mismatch-~a.json"))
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

(module+ test
  (define catalog (string->jsexpr (domain:fixture-catalog)))
  (check-equal? (hash-ref catalog 'mode) "simulator")
  (define entries (hash-ref catalog 'fixtures))
  (check-equal? (map (lambda (x) (hash-ref x 'id)) entries)
                '("sim-can" "sim-can-fd" "sim-missing-image"))
  (check-true (andmap (lambda (x) (hash-ref x 'available)) entries))
  (for ([id (in-list '("sim-can" "sim-can-fd"))])
    (define result (string->jsexpr (domain:verify-fixture id)))
    (check-true (hash-ref result 'ok))
    (check-equal? (hash-ref result 'fixtureId) id))
  (define negative (string->jsexpr (domain:verify-fixture "sim-missing-image")))
  (check-false (hash-ref negative 'ok))
  (check-equal? (hash-ref (hash-ref negative 'error) 'kind) "segment-unavailable")
  (for ([id (in-list '("../plan.sim.json" "plan.sim.json" "/etc/passwd" "unknown"))])
    (define result (string->jsexpr (domain:verify-fixture id)))
    (check-false (hash-ref result 'ok))
    (check-equal? (hash-ref (hash-ref result 'error) 'kind) "fixture-unknown"))
  (parameterize ([current-fixtures-directory (lambda () #f)])
    (check-true
     (andmap (lambda (x) (not (hash-ref x 'available)))
             (hash-ref (string->jsexpr (domain:fixture-catalog)) 'fixtures)))
    (define result (string->jsexpr (domain:verify-fixture "sim-can")))
    (check-false (hash-ref result 'ok))
    (check-equal? (hash-ref (hash-ref result 'error) 'kind) "fixture-unavailable")))

(module+ test
  ;; A failed explicit selection with the same basename as a valid bundled
  ;; plan must not silently execute that other plan, or publish progress.
  (define empty-dir (make-temporary-file "flashpilot-exact-selection-~a" 'directory))
  (dynamic-wind
    void
    (lambda ()
      (define progress-count 0)
      (parameterize ([current-directory empty-dir]
                     [current-fixtures-directory (lambda () examples)]
                     [current-domain-event-sink
                      (lambda (_name _payload)
                        (set! progress-count (add1 progress-count)))])
        (define path "missing-parent/plan.sim.json")
        (define checked (string->jsexpr (domain:verify-plan path)))
        (define report (string->jsexpr (domain:flash-plan-explicit path)))
        (check-false (hash-ref checked 'ok))
        (check-false (hash-ref report 'ok))
        (check-equal? (hash-ref report 'plan) path)
        (check-equal? (hash-ref report 'steps) '())
        (check-equal? (hash-ref report 'bytes) 0)
        (check-equal? progress-count 0)
        (check-regexp-match #rx"plan-unreadable|open-input-file" (hash-ref report 'error))))
    (lambda () (delete-directory/files empty-dir))))

(module+ test
  ;; These are structurally valid real-bench plans. The isolated simulator
  ;; must reject them before a provider, ECU operation or progress event.
  (define fixture (call-with-input-file (build-path examples "plan.sim.json") read-json))
  (define inline-plan (hash-set fixture 'segments
                                (list (hasheq 'address "0x08000000" 'data "AABBCCDD"))))
  (define guard
    (hasheq 'minMa 5 'maxMa 1500 'pollMs 200
            'provider (hasheq 'kind "command" 'command "must-not-be-launched")))
  (define plans
    (list (hash-set inline-plan 'powerGuard guard)
          (hash-set inline-plan 'keyDeriver "untrusted-external-provider")))
  (define path (make-temporary-file "flashpilot-isolated-provider-~a.json"))
  (dynamic-wind
    void
    (lambda ()
      (for ([plan (in-list plans)])
        (call-with-output-file path #:exists 'truncate
          (lambda (out) (write-json plan out)))
        (define progress '())
        (define report
          (parameterize ([current-domain-event-sink
                          (lambda (name data) (set! progress (cons name progress)))])
            (string->jsexpr (domain:flash-plan-explicit (path->string path)))))
        (check-false (hash-ref report 'ok))
        (check-regexp-match #rx"simulator-provider-denied" (hash-ref report 'error))
        (check-equal? (hash-ref report 'steps) '())
        (check-equal? progress '())
        (check-equal? (hash-ref report 'bytes) 0))
      ;; Built-in simulated power is still supported.
      (call-with-output-file path #:exists 'truncate
        (lambda (out)
          (write-json (hash-set inline-plan 'powerGuard
                               (hash-set guard 'provider (hasheq 'kind "sim" 'ma 500)))
                      out)))
      (check-true (hash-ref (string->jsexpr (domain:flash-plan-explicit (path->string path))) 'ok)))
    (lambda () (delete-file path))))

(module+ test
  ;; Preserve loopback DoIP reset/reconnect coverage without adding
  ;; a real-target route to the desktop host.
  (define server (start-simulated-doip-server #:close-on-reset? #t
                                             #:refuse-seconds 2
                                             #:enable-discovery #f))
  (dynamic-wind
    void
    (lambda ()
      (define port (simulated-doip-server-listen-port server))
      (define connection
        (jsexpr->string (hasheq 'host "127.0.0.1" 'port port
                               'tester "0x0E00" 'ecu "0x0E10"
                               'reconnectAttempts 6 'reconnectDelayMs 300)))
      (define report
        (string->jsexpr
         (domain:flash-plan-remote (path->string (build-path examples "plan.sim.json"))
                                   connection)))
      (check-true (hash-ref report 'ok))
      (check-equal? (hash-ref report 'schema) "flashpilot.report/v1")
      (check-equal? (hash-ref report 'transport) (string-append "doip 127.0.0.1:" (number->string port)))
      (check-equal? (map (lambda (s) (hash-ref s 'step)) (hash-ref report 'steps))
                    '("identity" "diagnostic-session" "security-access" "erase" "download" "verify" "ecu-reset")))
    (lambda () (simulated-doip-server-dispose! server))))
