#lang racket/base

;; Crucible MCP server — the agent-facing surface over stdio JSON-RPC 2.0
;; (MCP stdio transport). Exposes the same engine the CLI drives:
;; validate plans, run flashes, send raw UDS requests, import ODX.
;; One process, sequential requests, exits 0 on EOF. Nothing may be
;; written to stdout except protocol responses.

(require (prefix-in mcp: mcp-stdio)
         json
         racket/file
         racket/path
         racket/port
         racket/string)

(require crucible/core/contracts
         (only-in crucible/diagnostics/flash/engine exn:fail:flash?)
         crucible/diagnostics/channels/sim-uds-channel
         crucible/diagnostics/doip/doip
         crucible/diagnostics/flash/odx
         crucible/diagnostics/flash/plans
         crucible/diagnostics/flash/validation
         crucible/diagnostics/uds/protocol)


;; ---- plan loading (same path the CLI uses) --------------------------------

(define (load-plan-from-string text)
  (define hardening (read-flash-plan-json text))
  (values hardening (resolve-plan-segments hardening (current-directory))))

;; Fail closed before opening a channel. Simulation is the only MCP
;; programming mode until a target-bound approval contract is available.
(define (selected-transport args)
  (define transport (hash-ref args 'transport "sim"))
  (define host (hash-ref args 'host #f))
  (cond
    [(equal? transport "sim")
     (when (hash-has-key? args 'host)
       (error 'transport "host is only valid with transport=doip"))
     'sim]
    [(equal? transport "doip")
     (unless (and (string? host) (not (string-blank? host)))
       (error 'transport "DoIP requires an explicit host"))
     'doip]
    [else (error 'transport "unsupported transport; expected sim or doip")]))

(define (require-sim-flash! args)
  (unless (eq? (selected-transport args) 'sim)
    (error 'crucible_flash
           "real ECU flashing via MCP is disabled until target-bound authorization is implemented; use the operator CLI")))

(define (guard-raw-request! args request)
  (when (eq? (selected-transport args) 'doip)
    ;; Allow only a well-formed ReadDataByIdentifier request. Unknown,
    ;; vendor-specific and state-changing services are denied by default.
    (unless (and (list? request)
                 (>= (length request) 3)
                 (= (car request) #x22)
                 (odd? (length request))
                 (andmap byte? request))
      (error 'crucible_request "real DoIP raw requests are restricted to UDS ReadDataByIdentifier (0x22)"))))

(define (channel-for args)
  (case (selected-transport args)
    [(doip)
     (make-doip-uds-channel
      (hash-ref args 'host)
      (doip-port)
      #x0E00
      #x0E10)]
    [(sim) (make-sim-uds-channel)]))

(define (channel-request ch request)
  (cond
    [(sim-uds-channel? ch) (sim-channel-request ch request 1000 5000)]
    [(doip-uds-channel? ch) (doip-uds-channel-request ch request 1000 5000)]
    [else (can-uds-channel-request ch request 1000 5000)]))

(define (channel-flash ch plan)
  (if (sim-uds-channel? ch)
      (sim-channel-flash ch plan)
      (can-uds-channel-flash ch plan)))

;; ---- tool schemas -----------------------------------------------------------

(define (schema-of properties required)
  (hasheq 'type "object"
          'properties properties
          'required required
          'additionalProperties #f))

(define (str-schema desc)
  (hasheq 'type "string" 'description desc))

(define (tool-def name desc schema)
  (hasheq 'name name 'description desc 'inputSchema schema))

(define TOOL-DEFS
  (list
   (tool-def
    "crucible_validate"
    "Lint a flash plan (JSON text): segment overlap, empty segments, missing data/file, gaps. Run this before flashing; errors mean the plan must not flash."
    (schema-of (hasheq 'plan_json (str-schema "Flash plan as a JSON string"))
               '("plan_json")))
   (tool-def
    "crucible_flash"
    "Run a declarative flash plan against the simulated ECU only. Real ECU flashing requires an operator-controlled path until target-bound authorization is implemented."
    (schema-of (hasheq 'plan_json (str-schema "Flash plan as a JSON string")
                       'transport (hasheq 'type "string" 'enum '("sim")))
               '("plan_json")))
   (tool-def
    "crucible_request"
    "Send one raw UDS request as hex bytes and get the response plus NRC name. On real DoIP, only well-formed ReadDataByIdentifier (0x22) requests are permitted; other services are simulator-only."
    (schema-of (hasheq 'request_hex (str-schema "UDS request bytes as hex, e.g. 22f195")
                       'transport (str-schema "\"doip\" for real ECUs; omit for the simulated ECU")
                       'host (str-schema "DoIP gateway host (transport=doip only)"))
               '("request_hex")))
   (tool-def
    "crucible_udid"
    "Read one data identifier (UDS 22 XX XX) and return its hex payload."
    (schema-of (hasheq 'did (str-schema "DID as hex text, e.g. F195")
                       'transport (str-schema "\"doip\" for real ECUs; omit for the simulated ECU")
                       'host (str-schema "DoIP gateway host (transport=doip only)"))
               '("did")))
   (tool-def
    "crucible_odx_import"
    "Import an ODX/.pdx file into a flash plan (supported subset: MEMORY-SEGMENT ranges, inline base64 DATA, DATAFILE references). Unconverted constructs come back in `issues` — never silently dropped."
    (schema-of (hasheq 'path (str-schema "Path to the .odx, .odx-f or .pdx file"))
               '("path")))))

;; ---- tool dispatch -----------------------------------------------------------

(define (call-tool name args)
  (case name
    [("crucible_validate")
     (define-values (hardening plan*) (load-plan-from-string (hash-ref args 'plan_json)))
     (define issues (plan-preflight-issues hardening plan*))
     (define errors (plan-blocking-errors issues))
     (hasheq 'ok (null? errors)
             'valid (null? errors)
             'fingerprint (flash-plan-fingerprint (uds-flash-plan-segments plan*))
             'segments (length (uds-flash-plan-segments plan*))
             'issues (plan-issues->json issues))]
    [("crucible_flash")
     (require-sim-flash! args)
     (define-values (hardening plan*) (load-plan-from-string (hash-ref args 'plan_json)))
     (define issues (plan-blocking-errors (plan-preflight-issues hardening plan*)))
     (unless (null? issues)
       (error "plan failed validation; run crucible_validate first: ~a"
              (plan-validation-issue-message (car issues))))
     (define fingerprint (flash-plan-fingerprint (uds-flash-plan-segments plan*)))
     (define result (channel-flash (channel-for args) plan*))
     (hasheq 'ok (uds-flash-result-ok result)
             'bytes (uds-flash-result-total-bytes result)
             'fingerprint fingerprint
             'steps (map flash-step-summary-step (uds-flash-result-steps result))
             'error (or (uds-flash-result-error result) 'null))]
    [("crucible_request")
     (define request (hex-parse (hash-ref args 'request_hex)))
     (guard-raw-request! args request)
     (define result (channel-request (channel-for args) request))
     (hasheq 'ok (uds-request-result-ok result)
             'positive (uds-request-result-positive result)
             'responseHex (or (uds-request-result-response-hex result) 'null)
             'nrc (or (uds-request-result-nrc result) 'null))]
    [("crucible_udid")
     (define did-text (hash-ref args 'did))
     (define did
       (string->number
        (let ([t (string-trim did-text)])
          (if (string-prefix? (string-downcase t) "0x") (substring t 2) t))
        16))
     (unless (and (exact-integer? did) (<= 0 did #xFFFF))
       (error "invalid DID '~a'" did-text))
     (define result (channel-request (channel-for args) (uds-read-did did)))
     (hasheq 'ok (uds-request-result-ok result)
             'positive (uds-request-result-positive result)
             'responseHex (or (uds-request-result-response-hex result) 'null))]
    [("crucible_odx_import")
     (define path (hash-ref args 'path))
     (unless (file-exists? path) (error "ODX file not found: ~a" path))
     (odx-import-file path)]
    [else (error "unknown tool: ~a" name)]))

;; ---- shared MCP transport ---------------------------------------------------

(define (serve)
  (mcp:serve #:name "crucible" #:version "0.1.0"
             #:tools
             (for/list ([definition (in-list TOOL-DEFS)])
               (define name (hash-ref definition 'name))
               (mcp:tool name
                         (hash-ref definition 'description)
                         (hash-ref definition 'inputSchema)
                         (lambda (args)
                           (hasheq 'content
                                   (list (hasheq 'type "text"
                                                 'text (jsexpr->string (call-tool name args))))))))))

(module+ main (serve))

(module+ test
  (require rackunit)
  (define real (hasheq 'transport "doip" 'host "127.0.0.1"))
  (check-eq? (selected-transport (hasheq)) 'sim)
  (check-eq? (selected-transport real) 'doip)
  (check-exn #rx"unsupported transport"
             (lambda () (selected-transport (hasheq 'transport "DOIP"))))
  (check-exn #rx"explicit host"
             (lambda () (selected-transport (hasheq 'transport "doip"))))
  (check-exn #rx"host is only valid"
             (lambda () (selected-transport (hasheq 'host "127.0.0.1"))))
  ;; No sockets or external ECU are used by these negative tests.
  (check-exn #rx"real ECU flashing via MCP is disabled"
             (lambda () (call-tool "crucible_flash" real)))
  (check-not-exn (lambda () (guard-raw-request! real '(#x22 #xF1 #x95))))
  (for ([request (in-list '((#x14 #xFF #xFF #xFF)
                            (#x2E #xF1 #x95 0)
                            (#x31 1 0 0)
                            (#x11 1)
                            (#x27 1)
                            (#x22 #xF1)
                            (#x22 #xF1 #x95 0)
                            ()))])
    (check-exn #rx"restricted"
               (lambda () (guard-raw-request! real request))))
  (check-exn #rx"restricted"
             (lambda () (call-tool "crucible_request"
                                   (hash-set real 'request_hex "3101ff00"))))
  (check-not-exn
   (lambda () (guard-raw-request! (hasheq) '(#x31 1 0 0)))))

;; Loopback-only integration: the agent read path must dispatch to DoIP,
;; not the unrelated CAN channel interface. No external ECU is contacted.
(module+ test
  (define server (start-simulated-doip-server #:enable-discovery #f))
  (define loopback (make-doip-uds-channel "127.0.0.1"
                                         (simulated-doip-server-listen-port server)
                                         #x0E00 #x0E10))
  (dynamic-wind
    void
    (lambda ()
      (define response (channel-request loopback (uds-read-did #xFD00)))
      (check-true (uds-request-result-positive response)))
    (lambda ()
      (doip-channel-disconnect! loopback)
      (simulated-doip-server-dispose! server))))

(module+ test
  (define bad-plan-args
    (hasheq 'plan_json (jsexpr->string (hasheq 'segments (list (hasheq 'address "0x1000" 'data "AABB"))
                  'expectedFingerprint "0000000000000000"))))
  (check-false (hash-ref (call-tool "crucible_validate" bad-plan-args) 'ok))
  (check-exn #rx"fingerprint"
             (lambda () (call-tool "crucible_flash" bad-plan-args))))
