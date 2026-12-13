#lang racket/base
;; Real native window + actual loopback API smoke. Only synthetic ECU
;; traffic; no external network, physical ECU or user files.
(require glaze/app glaze/webview/main
         net/http-client net/url json racket/file racket/port racket/runtime-path
         racket/path racket/list)

(provide verify-host!)

(define (verify-host! api event-bus public-dir examples evidence-dir)
(unless (complete-path? evidence-dir)
  (raise-argument-error 'verify-host! "absolute output directory" evidence-dir))
(make-directory* evidence-dir)
(define report-path (build-path evidence-dir "native-report.json"))
(define screenshot-path (build-path evidence-dir "bench.png"))
(for ([p (in-list (list report-path screenshot-path))])
  (when (file-exists? p) (delete-file p)))
(define checks '())
(define (record! name passed?)
  (set! checks (cons (hasheq 'name name 'passed (and passed? #t)) checks))
  (printf "[verify] ~a = ~a\n" name (and passed? #t)))
(define (call-route port token path #:body [body #f])
  (define-values (status headers in)
    (http-sendrecv "127.0.0.1" path #:port port
                   #:method (if body #"POST" #"GET")
                   #:headers (append (if token (list (string-append "X-Glaze-Token: " token)) '())
                                     (if body '("Content-Type: application/json") '()))
                   #:data (and body (jsexpr->bytes body))))
  (dynamic-wind void
                (lambda ()
                  ;; A 200 response is not necessarily JSON: unknown HTTP
                  ;; paths can fall through to the SPA's static index.
                  (values status
                          (and (regexp-match? #rx#" 200 " status)
                               (for/or ([h (in-list headers)])
                                 (regexp-match? #px#"(?i:^content-type:[ ]*application/json(?:[; ]|$))" h))
                               (read-json in))))
                (lambda () (close-input-port in))))
(define (ok-status? status) (regexp-match? #rx#" 200 " status))
(define (check-route port token path body name pred)
  (define-values (status doc) (call-route port token path #:body body))
  (record! name (and (ok-status? status) (hash? doc) (pred doc)))
  doc)

(define-values (_kind stop)
  (run-app #:public-dir public-dir #:api api #:events event-bus
           #:transport 'http #:api-token #t #:title "FlashPilot"
           #:width 1200 #:height 800 #:window-state #f
           #:on-ready
           (lambda (wv base-url)
             (dynamic-wind
               void
               (lambda ()
                 (define deadline (+ (current-inexact-milliseconds) 20000))
                 (define loaded?
                   (let loop ()
                     (cond [(equal? (webview-title wv) "FlashPilot — Bench") #t]
                           [(>= (current-inexact-milliseconds) deadline) #f]
                           [else (sleep 0.1) (loop)])))
                 (record! "native-page-loaded" loaded?)
                 (record! "native-url" (equal? (webview-url wv) base-url))
                 (when loaded? (sleep 0.5))
                 (define shot (and loaded? (webview-capture! wv screenshot-path)))
                 (record! "native-screenshot" (and shot (file-exists? screenshot-path)
                                                    (positive? (file-size screenshot-path))))
                 (define port (url-port (string->url base-url)))
                 (define token (current-api-token))
                 (define plan (path->string (build-path examples "plan.sim.json")))
                 (define missing (path->string (build-path examples "missing-simulator-plan.json")))
                 (define-values (denied-status denied-doc)
                   (call-route port #f "/api/health"))
                 (record! "unauthenticated-api-denied" (regexp-match? #rx#" 401 " denied-status))
                 ;; Exercise evidence before any verification has been
                 ;; retained. None of these negative cases may open a dialog.
                 (define-values (save-denied-status _save-denied)
                   (call-route port #f "/api/evidence/save-verification"
                               #:body (hasheq 'verificationId "1")))
                 (record! "unauthenticated-evidence-save-denied"
                          (regexp-match? #rx#" 401 " save-denied-status))
                 (check-route port token "/api/evidence/save-verification"
                              (hasheq 'verificationId "1") "save-before-verification-denied"
                              (lambda (d) (and (eq? #f (hash-ref d 'ok #t))
                                               (equal? (hash-ref d 'status #f) "no-verification")
                                               (eq? 'null (hash-ref d 'file #f)))))
                 (define-values (bad-save-status bad-save)
                   (call-route port token "/glaze/invoke"
                               #:body (hasheq 'glz 1 'id "bad-save"
                                              'path "api/evidence/save-verification"
                                              'method "POST"
                                              'args (hasheq 'verificationId (hasheq 'ok #t)
                                                            'destination "forged.json"))))
                 (record! "malformed-evidence-save-denied"
                          (and (ok-status? bad-save-status)
                               (hash? bad-save)
                               (equal? (hash-ref bad-save 'id #f) "bad-save")
                               (eq? #f (hash-ref bad-save 'ok #t))
                               (equal? (hash-ref (hash-ref bad-save 'error (hasheq)) 'code #f)
                                       "invalid-args")))
                 (define-values (picker-denied-status _picker-denied)
                   (call-route port #f "/api/plan/choose" #:body (hasheq)))
                 (record! "unauthenticated-plan-picker-denied"
                          (regexp-match? #rx#" 401 " picker-denied-status))
                 (check-route port token "/api/health" #f "simulator-health"
                              (lambda (d) (and (eq? #t (hash-ref d 'ok #f))
                                               (equal? (hash-ref d 'carrier #f) "glaze")
                                               (equal? (hash-ref d 'mode #f) "simulator"))))
                 (check-route port token "/api/bench/status" (hasheq) "bench-status"
                              (lambda (d) (and (equal? (hash-ref d 'mode #f) "simulator")
                                               (eq? #t (hash-ref d 'ready #f)))))
                 (check-route port token "/api/bench/validate" (hasheq) "bench-validation"
                              (lambda (d) (eq? #t (hash-ref d 'ok #f))))
                 (check-route port token "/api/fixtures/catalog" (hasheq) "fixture-catalog"
                              (lambda (d)
                                (define entries (hash-ref d 'fixtures '()))
                                (and (equal? (map (lambda (x) (hash-ref x 'id #f)) entries)
                                             '("sim-can" "sim-can-fd" "sim-missing-image"))
                                     (andmap (lambda (x) (eq? #t (hash-ref x 'available #f))) entries))))
                 (define first-verification
                   (check-route port token "/api/fixtures/verify" (hasheq 'fixtureId "sim-can") "verify-fixture"
                              (lambda (d) (and (eq? #t (hash-ref d 'ok #f))
                                               (equal? (hash-ref d 'fixtureId #f) "sim-can")
                                               (string? (hash-ref d 'verificationId #f))))))
                 (check-route port token "/api/fixtures/verify" (hasheq 'fixtureId "../plan.sim.json") "fixture-id-traversal-denied"
                              (lambda (d) (and (eq? #f (hash-ref d 'ok #t))
                                               (equal? (hash-ref (hash-ref d 'error (hasheq)) 'kind #f)
                                                       "fixture-unknown"))))
                 (check-route port token "/api/plan/verify" (hasheq 'planPath plan) "verify-explicit-path"
                              (lambda (d) (eq? #t (hash-ref d 'ok #f))))
                 (check-route port token "/api/plan/verify" (hasheq 'planPath missing) "unreadable-plan-recovery"
                              (lambda (d) (and (eq? #f (hash-ref d 'ok #t))
                                               (equal? (hash-ref (hash-ref d 'error (hasheq)) 'kind #f)
                                                       "plan-unreadable"))))
                 (define invalid-plan (build-path evidence-dir "invalid-plan.json"))
                 (call-with-output-file invalid-plan #:exists 'truncate/replace
                   (lambda (out) (display "{\"segments\":\"not-an-array\"}" out)))
                 (check-route port token "/api/plan/verify"
                              (hasheq 'planPath (path->string invalid-plan))
                              "invalid-plan-recovery"
                              (lambda (d) (and (eq? #f (hash-ref d 'ok #t))
                                               (equal? (hash-ref (hash-ref d 'error (hasheq)) 'kind #f)
                                                       "plan-invalid"))))
                 (delete-file invalid-plan)
                 ;; An old verification ID must be rejected without a dialog,
                 ;; and without exposing a caller-chosen destination.
                 (check-route port token "/api/evidence/save-verification"
                              (hasheq 'verificationId (hash-ref first-verification 'verificationId "invalid"))
                              "stale-verification-export-denied"
                              (lambda (d) (and (eq? #f (hash-ref d 'ok #t))
                                               (equal? (hash-ref d 'status #f) "verification-stale")
                                               (eq? 'null (hash-ref d 'file #f)))))
                 (check-route port token "/api/simulator/execute" (hasheq 'planPath plan) "simulation-evidence"
                              (lambda (d) (and (eq? #t (hash-ref d 'ok #f))
                                               (equal? (hash-ref d 'schema #f) "flashpilot.report/v1")
                                               (equal? (hash-ref d 'transport #f) "sim-uds (embedded bench)")
                                               (pair? (hash-ref d 'steps '())))))
                 (check-route port token "/api/simulator/execute" (hasheq 'planPath missing) "simulation-failure-evidence"
                              (lambda (d) (and (eq? #f (hash-ref d 'ok #t))
                                               (equal? (hash-ref d 'steps #f) '()))))
                 (check-route port token "/api/simulator/execute"
                              (hasheq 'planPath "missing-parent/plan.sim.json")
                              "exact-plan-selection-no-fallback"
                              (lambda (d) (and (eq? #f (hash-ref d 'ok #t))
                                               (equal? (hash-ref d 'plan #f) "missing-parent/plan.sim.json")
                                               (equal? (hash-ref d 'steps #f) '())
                                               (equal? (hash-ref d 'bytes #f) 0))))
                 ;; Assert the exact exposed API allowlist, not the HTTP
                 ;; status of a missing static path. Then exercise GLZ1's
                 ;; authenticated dispatcher against the absent real route.
                 (define-values (hello-status hello)
                   (call-route port token "/glaze/hello"))
                 (define expected-routes
                   (list (hasheq 'method "GET" 'path "/api/health")
                         (hasheq 'method "POST" 'path "/api/bench/status")
                         (hasheq 'method "POST" 'path "/api/bench/validate")
                         (hasheq 'method "POST" 'path "/api/bench/dtc-read")
                         (hasheq 'method "POST" 'path "/api/fixtures/catalog")
                         (hasheq 'method "POST" 'path "/api/fixtures/verify")
                         (hasheq 'method "POST" 'path "/api/plan/verify")
                         (hasheq 'method "POST" 'path "/api/plan/choose")
                         (hasheq 'method "POST" 'path "/api/evidence/save-verification")
                         (hasheq 'method "POST" 'path "/api/simulator/execute")))
                 (define actual-routes
                   (and (hash? hello) (hash-ref hello 'routes #f)))
                 (define-values (bridge-status denied)
                   (call-route port token "/glaze/invoke"
                               #:body (hasheq 'glz 1 'id "deny-remote"
                                              'path "api/flash/remote"
                                              'method "POST" 'args (hasheq))))
                 (record! "real-execution-route-absent"
                          (and (ok-status? hello-status)
                               (list? actual-routes)
                               (= (length actual-routes) (length expected-routes))
                               (andmap (lambda (r) (member r actual-routes)) expected-routes)
                               (ok-status? bridge-status)
                               (hash? denied)
                               (equal? (hash-ref denied 'id #f) "deny-remote")
                               (eq? #f (hash-ref denied 'ok #t))
                               (equal? (hash-ref (hash-ref denied 'error (hasheq)) 'code #f)
                                       "unknown-command"))))
               (lambda () (webview-close wv))))))
(void (stop))
(call-with-output-file report-path #:exists 'truncate/replace
  (lambda (out) (write-json (hasheq 'scope "desktop-executable-window-and-loopback-api-smoke"
                                    'hardware "simulator-only"
                                    'checks (reverse checks)) out)))
(unless (and (= (length checks) 22)
             (andmap (lambda (c) (hash-ref c 'passed)) checks))
  (error 'verify "Glaze native window / API smoke failed")))
