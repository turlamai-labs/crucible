#lang racket/base

;; FlashPilot CLI — the agent-first interface to the flashing engine.
;; Deterministic JSON, exit codes that never lie, safe by default.

(require json
         racket/file
         racket/format
         racket/list
         racket/port
         racket/string
         "cli-update-command.rkt")

(require flashpilot/core/contracts
         (only-in flashpilot/diagnostics/flash/engine exn:fail:flash?)
         flashpilot/diagnostics/channels/sim-uds-channel
         flashpilot/diagnostics/doip/doip
         flashpilot/diagnostics/flash/odx
         flashpilot/diagnostics/flash/plans
         flashpilot/diagnostics/flash/report
         flashpilot/diagnostics/flash/validation
         flashpilot/diagnostics/channels/lin-uds-channel
         flashpilot/diagnostics/support-matrix
         flashpilot/diagnostics/uds/protocol)

;; ----------------------------------------------------------------------------
;; Output + errors
;; ----------------------------------------------------------------------------

(define (print-result jsexpr)
  (write-json jsexpr)
  (newline))

(struct cli-error (code message exit-code) #:transparent)

(define (fail code message exit-code)
  (print-result (hasheq 'ok #f 'code code 'error message))
  (exit exit-code))

;; ----------------------------------------------------------------------------
;; Args: `--opt value` pairs; bare positionals collected under 'args
;; ----------------------------------------------------------------------------

(define (args->hash argv)
  (define h (make-hasheq))
  (define pos '())
  (let loop ([rest argv])
    (cond
      [(null? rest) (hash-set! h 'args (reverse pos)) h]
      [(string-prefix? (car rest) "--")
       (define name (string->symbol (substring (car rest) 2)))
       (cond
         [(and (pair? (cdr rest)) (not (string-prefix? (cadr rest) "--")))
          (hash-set! h name (cadr rest))
          (loop (cddr rest))]
         [else (hash-set! h name #t) (loop (cdr rest))])]
      [else
       (set! pos (cons (car rest) pos))
       (loop (cdr rest))])))

(define (arg-positional args index)
  (define p (hash-ref args 'args #f))
  (and (pair? p) (< index (length p)) (list-ref p index)))

;; ----------------------------------------------------------------------------
;; Identity
;; ----------------------------------------------------------------------------

;; Product version shared with app/domain.rkt and racket/info.rkt.
;; scripts/check-release-version.sh checks these literals against
;; CHANGELOG.md and VERSION.
(define cli-version "0.2.0")

;; ----------------------------------------------------------------------------
;; Channel: sim ECU by default; DoIP with --transport doip --host H
;; ----------------------------------------------------------------------------

(define (make-channel args #:data-length [data-length 8])
  (define transport (hash-ref args 'transport "sim"))
  (define doip-keys '(host port tester ecu reconnect reconnect-delay-ms))
  (when (and (not (equal? transport "doip"))
             (ormap (lambda (key) (hash-has-key? args key)) doip-keys))
    (fail "validation" "DoIP options require --transport doip." 2))
  (cond
    [(equal? transport "sim") (make-sim-uds-channel #:data-length data-length)]
    [(equal? transport "lin") (make-lin-uds-channel)]
    [(equal? transport "doip")
     (define host (hash-ref args 'host #f))
     (define (opt-number key default minimum maximum)
       (parse-doip-integer (hash-ref args key default) key minimum maximum))
     (make-doip-uds-channel
      host
      (opt-number 'port doip-port 1 65535)
      (opt-number 'tester #x0E00 0 #xFFFF)
      (opt-number 'ecu #x0E10 0 #xFFFF)
      #:reconnect-attempts (opt-number 'reconnect 0 0 #x7FFFFFFF)
      #:reconnect-delay-ms (opt-number 'reconnect-delay-ms 1000 0 #x7FFFFFFF))]
    [else (fail "validation" "Unsupported transport; expected sim, lin or doip." 2)]))

(define (channel-request ch request)
  (cond
    [(sim-uds-channel? ch) (sim-channel-request ch request 1000 5000)]
    [(doip-uds-channel? ch) (doip-uds-channel-request ch request 1000 5000)]
    [(lin-uds-channel? ch) (lin-channel-request ch request 1000 5000)]
    [else (can-uds-channel-request ch request 1000 5000)]))

(define (channel-flash ch plan)
  (cond
    [(sim-uds-channel? ch) (sim-channel-flash ch plan)]
    [(doip-uds-channel? ch) (doip-uds-channel-flash ch plan)]
    [(lin-uds-channel? ch) (lin-channel-flash ch plan)]
    [else (can-uds-channel-flash ch plan)]))

(define (transport-label ch)
  (cond
    [(sim-uds-channel? ch) (sim-channel-transport ch)]
    [(doip-uds-channel? ch) (doip-channel-transport ch)]
    ;; The LIN channel has no accessor for its label yet; its health
    ;; payload hardcodes the same string.
    [(lin-uds-channel? ch) "iso-tp/lin (simulated)"]
    [else (channel-transport ch)]))

;; ----------------------------------------------------------------------------
;; Usage
;; ----------------------------------------------------------------------------

(define (usage)
  (displayln
   (string-append
    "FlashPilot — AI-native ECU flashing (UDS over CAN/DoIP; LIN planned)\n"
    "\n"
    "Usage:\n"
    "  flashpilot flash <plan.json>          run a declarative flash plan\n"
    "  flashpilot validate <plan.json>       lint a plan (overlap, sizes, gaps)\n"
    "  flashpilot odx-import <file.odx|.pdx> import ODX into a plan (subset)\n"
    "  flashpilot verify <plan.json>         plan + fingerprint checks only\n"
    "  flashpilot update check --manifest FILE   inspect a signed local release feed\n"
    "  flashpilot update download --manifest FILE --output DIRECTORY   download only\n"
    "  flashpilot transports                 adapter/protocol support matrix\n"
    "  flashpilot dtc [read|clear]           diagnostic trouble codes\n"
    "  flashpilot request <hex>              one raw UDS request\n"
    "  flashpilot udid <did>                 read a DID (22 XX XX)\n"
    "\n"
    "Options:\n"
    "  --transport doip --host H [--port N]  DoIP transport (default sim ECU)\n"
    "  --transport lin                       simulated LIN (UDS over LIN)\n"
    "  --version                             print the release version (one JSON line)\n"
    "  --report <path>                       write a flash report (JSON evidence artifact, failed runs included)\n"
    "  --reconnect N [--reconnect-delay-ms MS]  DoIP: retry on connection drops (ECU reboot windows)\n"
    "  sim-server [--port N] [--refuse-seconds S]  start a simulated DoIP entity (ECU reboot behavior)
"
    "\n"
    "Exit codes: 0 ok · 1 flash/assert failed · 2 usage · 3 not found · 4 transport\n")))

;; ----------------------------------------------------------------------------
;; Commands
;; ----------------------------------------------------------------------------

(define (load-plan-segments plan-path)
  (define base-dir
    (let-values ([(dir _ __)
                  (split-path (simplify-path (path->complete-path plan-path)))])
      (path->string dir)))
  (define hardening (read-flash-plan-json (file->string plan-path)))
  (values hardening (resolve-plan-segments hardening base-dir)))

(define (cmd-flash args)
  (define plan-path
    (or (arg-positional args 0) (fail "validation" "Missing plan path." 2)))
  (define-values (hardening plan*) (load-plan-segments plan-path))
  (define fingerprint (flash-plan-fingerprint (uds-flash-plan-segments plan*)))
  (define expected (uds-flash-hardening-expected-fingerprint hardening))
  (unless (plan-fingerprint-matches? hardening plan*)
    (fail "fingerprint_mismatch"
          (format "Image fingerprint ~a does not match expectedFingerprint ~a."
                  fingerprint expected)
          1))
  (define blocking (plan-blocking-errors (plan-preflight-issues hardening plan*)))
  (unless (null? blocking)
    (fail "validation" (plan-validation-issue-message (car blocking)) 1))
  (define channel (make-channel args #:data-length (uds-flash-hardening-data-length hardening)))
  ;; The report context is captured before the engine touches the ECU;
  ;; failed attempts write the same report — the failure is the evidence
  ;; that matters most. Pre-flight failures (plan/fingerprint) never reach
  ;; transport, so they print their JSON and write no report.
  (define report-ctx
    (and (hash-ref args 'report #f)
         (make-flash-report-context plan-path (transport-label channel))))
  (define result (channel-flash channel plan*))
  (when report-ctx
    (write-flash-report (hash-ref args 'report)
                        (flash-report->jsexpr report-ctx hardening plan* result)))
  (print-result (hasheq 'ok (uds-flash-result-ok result)
                        'bytes (uds-flash-result-total-bytes result)
                        'fingerprint fingerprint
                        'steps (map flash-step-summary-step
                                    (uds-flash-result-steps result))
                        'error (or (uds-flash-result-error result) 'null)))
  (if (uds-flash-result-ok result) 0 1))

;; validate: load (with file-backed segments resolved) and lint. Runs the
;; same loading path as flash so what an agent validates is what flashes.
(define (cmd-validate args)
  (define plan-path
    (or (arg-positional args 0) (fail "validation" "Missing plan path." 2)))
  (define-values (hardening plan*) (load-plan-segments plan-path))
  (define issues (plan-preflight-issues hardening plan*))
  (define errors (plan-blocking-errors issues))
  (define fingerprint (flash-plan-fingerprint (uds-flash-plan-segments plan*)))
  (print-result
   (hasheq 'ok (null? errors)
           'file plan-path
           'fingerprint fingerprint
           'valid (null? errors)
           'segments (length (uds-flash-plan-segments plan*))
           'issues (plan-issues->json issues)))
  (if (null? errors) 0 1))

;; odx-import: ODX/PDX -> plan JSON. The subset is honest: everything not
;; converted lands in `issues`, never silently dropped. Output is the plan
;; document an agent edits further and passes to `validate` / `flash`.
(define (cmd-odx-import args)
  (define path
    (or (arg-positional args 0) (fail "validation" "Missing ODX/PDX path." 2)))
  (unless (file-exists? path)
    (fail "validation" (format "ODX file not found: ~a" path) 2))
  (define result (odx-import-file path))
  (print-result (hasheq 'ok #t
                        'plan (hash-ref result 'plan)
                        'issues (hash-ref result 'issues)))
  0)

(define (cmd-verify args)
  (define plan-path
    (or (arg-positional args 0) (fail "validation" "Missing plan path." 2)))
  (define-values (hardening plan*) (load-plan-segments plan-path))
  (define fingerprint (flash-plan-fingerprint (uds-flash-plan-segments plan*)))
  (define expected (uds-flash-hardening-expected-fingerprint hardening))
  (define issues (plan-preflight-issues hardening plan*))
  (define ok? (null? (plan-blocking-errors issues)))
  (print-result (hasheq 'ok ok?
                        'fingerprint fingerprint
                        'expected (or expected 'null)
                        'match (if expected (plan-fingerprint-matches? hardening plan*) 'null)
                        'issues (plan-issues->json issues)
                        'segments (length (uds-flash-plan-segments plan*))
                        'expectedIdentity (identity-json (uds-flash-plan-expected-identity plan*))))
  (if ok? 0 1))

;; transports: the support matrix straight from code — evidence levels are
;; honest labels (ci-simulated / implemented-unverified / planned), never
;; prose that drifts from the transport modules.
(define (cmd-transports args)
  (print-result (hasheq 'ok #t
                        'transports (transports-json)
                        'evidenceLevels evidence-levels))
  0)

(define (cmd-dtc args)
  (define action
    (string->symbol (string-downcase (or (arg-positional args 0) "read"))))
  (define channel (make-channel args))
  (define request
    (if (eq? action 'clear)
        (uds-clear-dtcs #xFFFFFF)
        (uds-read-dtcs #xFF)))
  (define result (channel-request channel request))
  (unless (uds-request-result-positive result)
    (fail "negative_response" "ECU answered negatively." 1))
  (define response-hex (uds-request-result-response-hex result))
  (cond
    ;; 0x54 (clearDtc) positive answers carry no payload — nothing to parse.
    [(eq? action 'clear)
     (print-result (hasheq 'ok #t 'cleared #t))]
    [else
     ;; A read answer may also be payload-free in degenerate cases.
     (define payload (if (and response-hex (not (string=? "" (string-trim response-hex))))
                         (hex-parse response-hex)
                         (bytes->list #"")))
     (print-result (hasheq 'ok #t 'dtcs (parse-dtc-response payload)))])
  0)

(define (cmd-request args)
  (define hex (or (arg-positional args 0) (fail "validation" "Missing request hex." 2)))
  (define channel (make-channel args))
  (define result (channel-request channel (hex-parse hex)))
  (print-result (hasheq 'ok (uds-request-result-ok result)
                        'positive (uds-request-result-positive result)
                        'responseHex (or (uds-request-result-response-hex result) 'null)
                        'nrc (or (uds-request-result-nrc result) 'null)))
  (if (uds-request-result-positive result) 0 1))

(define (cmd-udid args)
  (define did-text (or (arg-positional args 0) (fail "validation" "Missing DID." 2)))
  (define did
    (or (string->number (let ([t (string-trim did-text)])
                              (if (string-prefix? (string-downcase t) "0x")
                                  (substring t 2)
                                  t)) 16)
        (fail "validation" (format "Invalid DID '~a'." did-text) 2)))
  (define channel (make-channel args))
  (define result (channel-request channel (uds-read-did did)))
  (print-result (hasheq 'ok (uds-request-result-ok result)
                        'positive (uds-request-result-positive result)
                        'responseHex (or (uds-request-result-response-hex result) 'null)))
  (if (uds-request-result-positive result) 0 1))

;; sim-server: a standalone simulated DoIP entity for benches and e2e —
;; it takes its TCP link down on EcuReset and refuses connections for a
;; window, mirroring an ECU that reboots into its boot loader. Prints the
;; listen port as one JSON line and serves until killed.
(define (cmd-sim-server args)
  (define refuse-raw (hash-ref args 'refuse-seconds #f))
  (define refuse (or (and (string? refuse-raw) (string->number refuse-raw)) 3))
  (define server
    (start-simulated-doip-server
     #:close-on-reset? #t
     #:refuse-seconds refuse
     #:enable-discovery #f))
  (print-result (hasheq 'ok #t
                        'port (simulated-doip-server-listen-port server)
                        'closeOnReset #t
                        'refuseSeconds refuse))
  (flush-output)
  (with-handlers ([exn:break? (lambda (_) (simulated-doip-server-dispose! server))])
    ;; Serve until killed; the dispose path closes the listener.
    (sleep +inf.0))
  (simulated-doip-server-dispose! server)
  0)

;; --version: identity only — no channel, no device, no network. One JSON
;; object on stdout per the CLI contract, exit 0.
(define (cmd-version)
  (print-result (hasheq 'ok #t 'product "FlashPilot" 'version cli-version))
  0)

(define (main argv)
  (cond
    [(null? argv) (usage) 0]
    [(member (car argv) '("-h" "--help" "help")) (usage) 0]
    [(member (car argv) '("-v" "--version" "version")) (cmd-version)]
    [(equal? (car argv) "update")
     (define-values (result status) (cli-update-command (cdr argv) cli-version))
     (print-result result)
     status]
    [else
     (define command (string->symbol (string-downcase (car argv))))
     (define args (args->hash (cdr argv)))
     (define exit-code
       (with-handlers
           ([cli-error? cli-error-exit-code]
            [exn:flashpilot:validation?
             (lambda (e)
               (print-result (hasheq 'ok #f 'code "validation" 'error (exn-message e)))
               2)]
            [exn:fail:flash?
             (lambda (e)
               (print-result (hasheq 'ok #f 'code "flash_failed" 'error (exn-message e)))
               1)])
         (case command
           [(flash) (cmd-flash args)]
           [(transports) (cmd-transports args)]
           [(validate) (cmd-validate args)]
           [(odx-import odx) (cmd-odx-import args)]
           [(verify) (cmd-verify args)]
           [(dtc) (cmd-dtc args)]
           [(request) (cmd-request args)]
           [(udid) (cmd-udid args)]
         [(sim-server) (cmd-sim-server args)]
           [else (fail "validation" (format "Unknown command: ~a" command) 2)])))
     exit-code]))

(module+ main
  (exit (with-handlers ([exn:fail?
                         (lambda (e)
                           (print-result (hasheq 'ok #f 'code "internal" 'error (exn-message e)))
                           4)])
          (main (vector->list (current-command-line-arguments))))))
