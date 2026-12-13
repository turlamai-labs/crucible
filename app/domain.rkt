#lang racket/base

;; FlashPilot Studio backend — the Racket domain core serving the native
;; shells. FlashPilot's value, on Rivet: one typed RPC surface
;; over the flashing engine, plans, readiness and evidence.

(require
         racket/runtime-path
         json
         racket/file
         racket/format
         racket/list
         racket/path
         racket/string)

(require flashpilot/core/contracts
         flashpilot/diagnostics/flash/engine
         flashpilot/diagnostics/flash/report
         flashpilot/diagnostics/channels/sim-uds-channel
         flashpilot/diagnostics/doip/doip
         flashpilot/diagnostics/flash/plans
         flashpilot/diagnostics/flash/validation
         flashpilot/diagnostics/uds/protocol)

(provide current-domain-event-sink current-fixtures-directory domain:bench-status
         domain:bench-validate
         domain:verify-plan
         domain:fixture-catalog
         domain:verify-fixture
         domain:flash-plan
         domain:flash-plan-explicit
         domain:flash-plan-remote
         domain:dtc-read)

(define current-domain-event-sink (make-parameter (lambda (name data) (void))))
(define (publish-domain-event! name data)
  ((current-domain-event-sink) name data))


(define sim-channel (make-sim-uds-channel))

;; Read-only: the simulated bench identity + capability surface. Real
;; transports (DoIP/CAN) attach where this state is created today. `mode`
;; is the honest target label the native shells must render; `fixtures`
;; points at the simulator plans shipped inside the package (null when
;; running outside a packaged or staged app layout).
(define-runtime-path source-fixtures "../examples")

;; The host supplies its packaged resource resolver. The domain never
;; imports a desktop transport and source checkouts work without one.
(define current-fixtures-directory
  (make-parameter (lambda () source-fixtures)))

(define (bundled-fixtures-dir)
  (with-handlers ([exn:fail? (lambda (_) #f)])
    (define dir ((current-fixtures-directory)))
    (and (path-string? dir) (directory-exists? dir)
         (path->string (if (path? dir) dir (string->path dir))))))

;; Only named, product-shipped fixtures appear in the catalog. Do not
;; enumerate a user directory or turn an arbitrary identifier into a path.
;; The negative fixture is deliberately broken, for verification training.
(define fixture-specs
  (list (list "sim-can" "plan.sim.json" "CAN simulator" "valid")
        (list "sim-can-fd" "plan.sim-fd.json" "CAN FD simulator" "valid")
        (list "sim-missing-image" "plan.sim-missing-image.json"
              "Missing image (negative example)" "segment-unavailable")))

(define (fixture-file dir spec)
  (and dir
       (let ([p (build-path dir (cadr spec))])
         (and (not (link-exists? p))
              (file-exists? p)
              (path->string (path->complete-path p))))))

(define (domain:fixture-catalog)
  (define dir (bundled-fixtures-dir))
  (jsexpr->string
   (hasheq 'ok #t 'mode "simulator"
           'fixtures
           (for/list ([spec (in-list fixture-specs)])
             (hasheq 'id (car spec) 'file (cadr spec)
                     'label (caddr spec) 'expected (cadddr spec)
                     'available (and (fixture-file dir spec) #t))))))

(define (domain:verify-fixture id)
  (define spec (assoc id fixture-specs))
  (define path (and spec (fixture-file (bundled-fixtures-dir) spec)))
  (cond
    [path
     (jsexpr->string
      (hash-set (string->jsexpr (domain:verify-plan path)) 'fixtureId id))]
    [else
     (jsexpr->string
      (hasheq 'ok #f 'fixtureId id 'file 'null 'findings '()
              'error (hasheq 'kind (if spec "fixture-unavailable" "fixture-unknown")
                             'message (if spec "Bundled fixture is unavailable."
                                          "Unknown bundled fixture identifier."))))]))

(define (domain:bench-status)
  (jsexpr->string
   (hasheq 'product "FlashPilot"
           'version "0.2.0"
           'mode "simulator"
           'transport "sim-uds"
           'ecu "FlashPilot sim-ecu v1.0.4"
           'fixtures (or (bundled-fixtures-dir) 'null)
           'ready #t)))

;; Readiness: the plan-less preflight — transports configured, ECU alive.
(define (domain:bench-validate)
  (define probe (sim-channel-request sim-channel (uds-read-dtcs #xFF) 1000 5000))
  (jsexpr->string
   (hasheq 'ok (uds-request-result-ok probe)
           'positive (uds-request-result-positive probe)
           'checks
           (list (hasheq 'code "transport.alive"
                         'passed (uds-request-result-ok probe)
                         'severity "error"
                         'summary "Simulated ECU answers UDS requests.")))))

;; Plan verification without ECU contact. Mirrors the CLI (`flashpilot
;; validate`/`verify`): segment files resolve relative to the plan's own
;; directory, structural lint runs on file-backed segments, and the
;; fingerprint gate is checked against expectedFingerprint. Every expected
;; failure returns a distinct recovery kind — plan-unreadable,
;; plan-invalid, segment-unavailable — instead of a cross-wire exception,
;; so shells can render honest recovery instead of a dead screen.
(struct exn:verify-abort exn:fail (kind message) #:transparent)

(define (verify-abort kind message)
  (raise (exn:verify-abort (format "~a: ~a" kind message)
                           (current-continuation-marks)
                           kind
                           message)))

(define (plan-base-directory plan-path)
  (path->string
   (path-only (simplify-path (path->complete-path plan-path)))))

;; Loads a plan (JSON + file-backed segments resolved) with the shared
;; recovery semantics; returns (values hardening plan*). Both the verify
;; surface and the flash surface consume it — what a host verifies is
;; what a host flashes.
(define (load-plan plan-path)
  (define text
    (with-handlers ([exn:verify-abort? raise]
                    [exn:fail? (lambda (e)
                                 (verify-abort "plan-unreadable" (exn-message e)))])
      (file->string plan-path)))
  (define hardening
    (with-handlers ([exn:verify-abort? raise]
                    [exn:flashpilot:validation?
                     (lambda (e) (verify-abort "plan-invalid" (exn-message e)))])
      (read-flash-plan-json text)))
  (define loaded
    (with-handlers
        ([exn:flashpilot:validation?
          (lambda (e)
            (define message (exn-message e))
            (if (string-prefix? message "Flash plan segment file not found")
                (verify-abort "segment-unavailable" message)
                (verify-abort "plan-invalid" message)))])
      (resolve-plan-segments hardening (plan-base-directory plan-path))))
  (values hardening loaded))

(define (require-plan-preflight! hardening plan)
  (define blocking (plan-blocking-errors (plan-preflight-issues hardening plan)))
  (unless (null? blocking)
    (verify-abort "plan-invalid" (plan-validation-issue-message (car blocking)))))

(define (verify-plan-result plan-path)
  (define-values (hardening plan*) (load-plan plan-path))
  (define issues (plan-preflight-issues hardening plan*))
  (define blocking (plan-blocking-errors issues))
  (define fingerprint (flash-plan-fingerprint (uds-flash-plan-segments plan*)))
  (define expected (uds-flash-hardening-expected-fingerprint hardening))
  (define match (and expected (plan-fingerprint-matches? hardening plan*)))
  (hasheq 'ok (and (null? blocking) (if expected match #t))
          'file plan-path
          'error 'null
          'findings (plan-issues->json issues)
          'segments (length (uds-flash-plan-segments plan*))
          'segmentDetails
          (for/list ([seg (in-list (uds-flash-plan-segments plan*))])
            (hasheq 'address (uds-flash-segment-address seg)
                    'bytes (length (uds-flash-segment-data seg))
                    'source (or (uds-flash-segment-file seg) "inline")))
          'session (or (uds-flash-plan-session plan*) 'null)
          'securityLevel (or (uds-flash-plan-security-level plan*) 'null)
          'dataLength (uds-flash-hardening-data-length hardening)
          'fingerprint fingerprint
          'expected (or expected 'null)
          'match (if expected match 'null)
          'onFail (or (let ([of (uds-flash-plan-on-fail plan*)])
                        (and of (symbol->string of)))
                      'null)
          'powerGuard (if (uds-flash-plan-power-guard plan*) 'configured 'null)
          'expectedIdentity (identity-json (uds-flash-plan-expected-identity plan*))))

(define (domain:verify-plan planPath)
  (with-handlers ([exn:verify-abort?
                   (lambda (e)
                     (jsexpr->string
                      (hasheq 'ok #f
                              'file planPath
                              'error (hasheq 'kind (exn:verify-abort-kind e)
                                             'message (exn:verify-abort-message e))
                              'findings '())))])
    (jsexpr->string (verify-plan-result planPath))))

;; DTC read against the attached ECU.
;; The desktop simulator accepts the exact selected plan and only built-in
;; providers. No external command or real ECU operation is permitted here.
(define (require-isolated-simulator! plan)
  (define guard (uds-flash-plan-power-guard plan))
  (when (and guard
             (not (eq? 'sim (power-provider-kind (flash-power-guard-provider guard)))))
    (verify-abort "simulator-provider-denied"
                  "simulator-provider-denied: external power provider is not allowed in the isolated simulator."))
  (define deriver (uds-flash-plan-key-deriver plan))
  (when (and (uds-flash-plan-security-level plan)
             (not (and (string? deriver)
                       (or (hash-has-key? (key-derivers-builtin) deriver)
                           (regexp-match? #px"^constant:(?:[0-9a-fA-F]{2})+$" deriver)))))
    (verify-abort "simulator-provider-denied"
                  "simulator-provider-denied: only built-in or inline constant key derivers are allowed in the isolated simulator.")))

(define (flash-plan-result plan-path)
  (define resolved plan-path)
  (define-values (hardening plan*) (load-plan resolved))
  (require-plan-preflight! hardening plan*)
  (require-isolated-simulator! plan*)
  ;; Stream the audited workflow to the hosts as it happens; the final
  ;; result still arrives through the RPC completion.
  (define result
    (sim-channel-flash sim-channel plan*
                       #:on-step
                       (lambda (step)
                         (publish-domain-event! 'plan-progress
                                      (jsexpr->string (flash-step-summary->jsexpr step))))))
  ;; The hosts receive the full flashpilot.report/v1 shape — what the CLI
  ;; --report writes to disk is what the GUI surfaces, so a report is one
  ;; JSON dump away from traceability.
  (define report-ctx
    (make-flash-report-context resolved "sim-uds (embedded bench)"))
  (jsexpr->string
   (flash-report->jsexpr report-ctx hardening plan* result)))

(define (report-error-shape plan-path message [transport "sim-uds (embedded bench)"])
  (hasheq 'schema "flashpilot.report/v1"
          'startedAt (utc-now)
          'durationMs 0
          'ok #f
          'transport transport
          'plan plan-path
          'fingerprint 'null
          'expectedFingerprint 'null
          'expectedIdentity '()
          'bytes 0
          'segments 0
          'steps '()
          'error message))

(define (domain:flash-plan planPath)
  (with-handlers
      ([exn:verify-abort?
        (lambda (e)
          (jsexpr->string
           (report-error-shape planPath (exn:verify-abort-message e))))]
       [exn:fail:flash?
        (lambda (e)
          (define execution (exn:fail:flash-execution e))
          (jsexpr->string
           (hasheq 'schema "flashpilot.report/v1"
                   'startedAt 'null
                   'durationMs (uds-flash-result-duration-ms execution)
                   'ok (uds-flash-result-ok execution)
                   'transport "sim-uds (embedded bench)"
                   'plan planPath
                   'fingerprint 'null
                   'expectedFingerprint 'null
                   'expectedIdentity '()
                   'bytes (uds-flash-result-total-bytes execution)
                   'segments (uds-flash-result-segment-count execution)
                   'steps (map flash-step-summary->jsexpr
                               (uds-flash-result-steps execution))
                   'error (or (uds-flash-result-error execution) (exn-message e)))))]
       [exn:fail?
        (lambda (e)
          (jsexpr->string
           (report-error-shape planPath (exn-message e))))])
    (flash-plan-result planPath)))

;; Descriptive alias for the sole exact-selection policy.
(define domain:flash-plan-explicit domain:flash-plan)

;; Runs the plan over DoIP against a configured target — the real-target
;; path that mirrors the CLI (--transport doip --host H --reconnect N).
;; The connection object is one JSON string: {host, port, tester, ecu,
;; reconnectAttempts, reconnectDelayMs}. Same engine, same report shape,
;; same live plan-progress events as the embedded bench.
(define (flash-plan-remote-result plan-path connection)
  (define doc
    (with-handlers ([exn:fail? (lambda (e)
                                 (verify-abort "connection-invalid" (exn-message e)))])
      (let ([parsed (read-json (open-input-string connection))])
        (unless (hash? parsed)
          (raise (verify-abort "connection-invalid"
                               "connection must be a JSON object.")))
        parsed)))
  (define host (hash-ref doc 'host #f))
  (define-values (port tester ecu reconnect-attempts reconnect-delay)
    (with-handlers ([exn:flashpilot:validation?
                     (lambda (e) (verify-abort "connection-invalid" (exn-message e)))])
      (define (number-field key default minimum maximum #:radix [radix 10])
        (parse-doip-integer (hash-ref doc key default) key minimum maximum #:radix radix))
      (define port (number-field 'port doip-port 1 65535))
      (define tester (number-field 'tester #x0E00 0 #xFFFF #:radix 16))
      (define ecu (number-field 'ecu #x0E10 0 #xFFFF #:radix 16))
      (define attempts (number-field 'reconnectAttempts 0 0 #x7FFFFFFF))
      (define delay (number-field 'reconnectDelayMs 1000 0 #x7FFFFFFF))
      (validate-doip-target! host port tester ecu attempts delay)
      (values port tester ecu attempts delay)))
  (define transport-label (string-append "doip " host ":" (number->string port)))
  (define-values (hardening plan*)
    (with-handlers ([exn:verify-abort? raise])
      (load-plan plan-path)))
  (require-plan-preflight! hardening plan*)
  (define channel
    (make-doip-uds-channel host port tester ecu
                           #:reconnect-attempts reconnect-attempts
                           #:reconnect-delay-ms reconnect-delay))
  (define result
    (doip-uds-channel-flash channel plan*
                            #:on-step
                            (lambda (step)
                              (publish-domain-event! 'plan-progress
                                           (jsexpr->string
                                            (flash-step-summary->jsexpr step))))))
  (define report-ctx (make-flash-report-context plan-path transport-label))
  (jsexpr->string (flash-report->jsexpr report-ctx hardening plan* result)))

(define (domain:flash-plan-remote planPath connection)
  (with-handlers
      ([exn:verify-abort?
        (lambda (e)
          (jsexpr->string
           (report-error-shape planPath (exn:verify-abort-message e)
                               "doip")))]
       [exn:fail:flash?
        (lambda (e)
          (define execution (exn:fail:flash-execution e))
          (jsexpr->string
           (hasheq 'schema "flashpilot.report/v1"
                   'startedAt 'null
                   'durationMs (uds-flash-result-duration-ms execution)
                   'ok (uds-flash-result-ok execution)
                   'transport "doip"
                   'plan planPath
                   'fingerprint 'null
                   'expectedFingerprint 'null
                   'expectedIdentity '()
                   'bytes (uds-flash-result-total-bytes execution)
                   'segments (uds-flash-result-segment-count execution)
                   'steps (map flash-step-summary->jsexpr
                               (uds-flash-result-steps execution))
                   'error (or (uds-flash-result-error execution) (exn-message e)))))]
       [exn:fail?
        (lambda (e)
          (jsexpr->string
           (report-error-shape planPath (exn-message e) "doip")))])
    (flash-plan-remote-result planPath connection)))

(define (domain:dtc-read)
  (define result (sim-channel-request sim-channel (uds-read-dtcs #xFF) 1000 5000))
  (if (uds-request-result-positive result)
      (jsexpr->string (hasheq 'ok #t
                              'dtcs (parse-dtc-response
                                     (hex-parse (uds-request-result-response-hex result)))))
      (jsexpr->string (hasheq 'ok #f 'error "Negative response."))))

