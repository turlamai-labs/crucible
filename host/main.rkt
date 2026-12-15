#lang racket/base

;; Glaze desktop API: initial read-only/simulator integration.
;; Real ECU writes remain unavailable here until the reviewed execution
;; confirmation and target binding are implemented in the new desktop UI.
(require glaze/app
         glaze/api
         glaze/api-macros
         glaze/types
         glaze/events
         glaze/dialogs
         racket/runtime-path
         racket/path
         json
         "verify.rkt"
         "verification-export.rkt"
         "../app/verification-session.rkt"
         "../app/domain.rkt")

;; Keep the resource directory private: glaze's generated packaging
;; wrapper imports its own public-dir binding.
(provide api event-bus)

(define event-bus (make-event-bus))
;; The simulator starts its persistent CAN/ECU workers lazily. Execute
;; every domain operation on this application-owned thread, never under
;; the web server's per-connection custodian. A disconnected HTTP client
;; must not kill the shared simulator or strand a response producer.
;; The synchronous inbox also prevents an unbounded queued job backlog.
(struct domain-job (operation args reply ready) #:transparent)
(struct domain-failure (exception) #:transparent)
(define domain-inbox (make-channel))
(define domain-worker
  (thread
   (lambda ()
     (let loop ()
       (define job (channel-get domain-inbox))
       (define reply
         (with-handlers ([exn:fail? domain-failure])
           (parameterize ([current-domain-event-sink
                           (lambda (name data)
                             (bus-broadcast! event-bus name (string->jsexpr data)))])
             (string->jsexpr (apply (domain-job-operation job) (domain-job-args job))))))
       ;; No reply-channel manager thread belongs to the HTTP custodian.
       ;; Publishing into a box + semaphore remains nonblocking even when
       ;; the original request has been abandoned.
       (set-box! (domain-job-reply job) reply)
       (semaphore-post (domain-job-ready job))
       (loop)))))
(define (call-domain operation . args)
  (define reply (box #f))
  (define ready (make-semaphore 0))
  (channel-put domain-inbox (domain-job operation args reply ready))
  (semaphore-wait ready)
  (define result (unbox reply))
  (if (domain-failure? result) (raise (domain-failure-exception result)) result))

;; Verification results are retained by the host, not reconstructed from
;; caller-supplied JSON. The save route accepts only a verification ID;
;; destination selection remains exclusively in the native dialog.
(define evidence-session (make-verification-session save-displayed-verification!))
(define (verify-with-evidence operation . args)
  (jsexpr->string (apply session-verify! evidence-session operation args)))
(define (save-evidence id)
  (session-save! evidence-session id))

;; Native selection is an explicit user action. Cancellation leaves the
;; current selection untouched; this route never reads or executes the file.
(define (plan-choice-result selected)
  (cond
    [(not selected) (hasheq 'ok #f 'status "cancelled" 'path 'null)]
    [(path-string? selected)
     (hasheq 'ok #t 'status "selected"
             'path (path->string (path->complete-path selected)))]
    [else (hasheq 'ok #f 'status "invalid-selection" 'path 'null)]))

(define (choose-plan)
  (cond
    [(not (dialog-supported?))
     (hasheq 'ok #f 'status "dialog-unavailable" 'path 'null)]
    [else
     (with-handlers
         ([exn:fail?
           (lambda (e)
             (hasheq 'ok #f 'status "dialog-failed" 'path 'null
                     'error (exn-message e)))])
       (plan-choice-result
        (pick-file #:title "Choose a FlashPilot plan"
                   ;; Bundled Racket resources need not be a browsable
                   ;; OS directory after packaging. The catalog owns them;
                   ;; the native picker is for files on the local disk.
                   #:directory (current-directory)
                   #:filters '(("Flash plan" "*.json")))))]))

(define-api-routes api
  [(GET "api/health" #:returns GValue)
   (health)
   (hasheq 'ok #t 'carrier "glaze" 'mode "simulator")]
  [(POST "api/bench/status" #:returns GValue)
   (benchStatus)
   (call-domain domain:bench-status)]
  [(POST "api/bench/validate" #:returns GValue)
   (benchValidate)
   (call-domain domain:bench-validate)]
  [(POST "api/bench/dtc-read" #:returns GValue)
   (dtcRead)
   (call-domain domain:dtc-read)]
  [(POST "api/fixtures/catalog" #:returns GValue)
   (fixtureCatalog)
   (call-domain domain:fixture-catalog)]
  [(POST "api/fixtures/verify" #:returns GValue)
   (verifyFixture [fixtureId GString])
   (call-domain verify-with-evidence domain:verify-fixture fixtureId)]
  [(POST "api/plan/verify" #:returns GValue)
   (verifyPlan [planPath GString])
   (call-domain verify-with-evidence domain:verify-plan planPath)]
  [(POST "api/plan/choose" #:returns GValue)
   (choosePlan)
   (choose-plan)]
  [(POST "api/evidence/save-verification" #:returns GValue)
   (saveVerification [verificationId GString])
   (save-evidence verificationId)]
  ;; Explicit simulation only: no transport or target argument is accepted.
  [(POST "api/simulator/execute" #:returns GValue)
   (executeSimulator [planPath GString])
   (call-domain domain:flash-plan-explicit planPath)])

(define-runtime-path public-dir "web")
(define-runtime-path examples-dir "../examples")

(module+ main
  (define args (vector->list (current-command-line-arguments)))
  (cond
    [(and (= (length args) 2) (equal? (car args) "--verify"))
     ;; CI launches the real distribution in this explicit simulator-only
     ;; mode. It uses the same routes, assets and bundled examples.
     (verify-host! api event-bus public-dir examples-dir
                   (path->complete-path (cadr args)))]
    [(null? args)
     (define-values (_kind stop)
       (run-app #:public-dir public-dir
                #:api api
                #:events event-bus
                #:transport 'http
                #:api-token #t
                #:app-id "flashpilot"
                #:title "FlashPilot"
                #:width 1200
                #:height 800))
     (stop)]
    [else (error 'flashpilot "expected no arguments or --verify OUTPUT-DIR")]))

(module+ test
  (require rackunit)
  (check-equal? (hash-ref (save-evidence "1") 'status) "no-verification")
  (check-equal? (hash-ref (plan-choice-result #f) 'status) "cancelled")
  (define selected-test-plan (build-path examples-dir "plan.sim.json"))
  (check-equal? (hash-ref (plan-choice-result selected-test-plan) 'path)
                (path->string (path->complete-path selected-test-plan)))
  (define first-verification (call-domain verify-with-evidence domain:verify-fixture "sim-can"))
  (check-true (hash-ref first-verification 'ok))
  (define later-verification (call-domain verify-with-evidence domain:verify-fixture "unknown"))
  (check-false (hash-ref later-verification 'ok))
  (check-not-equal? (hash-ref first-verification 'verificationId) (hash-ref later-verification 'verificationId))
  (check-equal? (hash-ref (save-evidence (hash-ref first-verification 'verificationId)) 'status) "verification-stale")
  ;; Reproduce the HTTP lifecycle without opening a native window: the
  ;; first caller and all resources owned by its custodian are destroyed.
  ;; The application-owned simulator must still answer the next request.
  (define first-request (make-custodian))
  (define result
    (parameterize ([current-custodian first-request])
      (call-domain domain:bench-validate)))
  (custodian-shutdown-all first-request)
  (check-true (hash-ref result 'ok))
  (define second-request (make-custodian))
  (define report
    (parameterize ([current-custodian second-request])
      (call-domain domain:flash-plan-explicit
                   (path->string (build-path examples-dir "plan.sim.json")))))
  (custodian-shutdown-all second-request)
  (check-true (hash-ref report 'ok))
  (check-equal? (hash-ref report 'schema) "flashpilot.report/v1")
  (check-true (pair? (hash-ref report 'steps)))
  (check-true (hash-ref (call-domain domain:bench-validate) 'ok))

  ;; An abandoned caller must not block delivery or poison the next job.
  (define started (make-semaphore 0))
  (define resume (make-semaphore 0))
  (define abandoned (make-custodian))
  (parameterize ([current-custodian abandoned])
    (thread
     (lambda ()
       (call-domain (lambda ()
                      (semaphore-post started)
                      (semaphore-wait resume)
                      "{\"ok\":true}")))))
  (unless (sync/timeout 5 started)
    (error 'test "domain worker did not receive abandoned job"))
  (custodian-shutdown-all abandoned)
  (semaphore-post resume)
  (check-true (hash-ref (call-domain domain:bench-validate) 'ok)))
