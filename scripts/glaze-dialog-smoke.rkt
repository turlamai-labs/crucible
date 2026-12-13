#lang racket/base
;; Exercise the real Glaze native save adapter. A separate accessibility
;; driver dismisses the first dialog and chooses a file in the second.
;; This is a dialog integration test, not a packaged UI journey.
(require json racket/file racket/path racket/runtime-path
         "../app/domain.rkt" "../app/verification-evidence.rkt"
         "../host/verification-export.rkt")
(define-runtime-path examples "../examples")
(define args (current-command-line-arguments))
(unless (= 1 (vector-length args)) (error 'dialog-smoke "expected absolute output directory"))
(define output (path->complete-path (vector-ref args 0)))
(make-directory* output)
(define target (build-path output (if (eq? (system-type 'os) 'macosx)
                                      "verification-evidence.json"
                                      "native-evidence.json")))
(when (file-exists? target) (error 'dialog-smoke "test destination already exists"))
(define raw (domain:verify-plan (path->string (build-path examples "plan.sim.json"))))
(unless (hash-ref (string->jsexpr raw) 'ok) (error 'dialog-smoke "fixture must verify"))
(define snapshot (capture-verification-evidence raw))
(define (mark s) (displayln s) (flush-output))
(parameterize ([current-directory output])
  (mark "dialog-case: cancel")
  (define cancelled (save-displayed-verification! snapshot))
  (unless (and (equal? (hash-ref cancelled 'status) "cancelled")
               (not (file-exists? target)))
    (error 'dialog-smoke "cancel did not preserve filesystem: ~a" cancelled))
  (mark "dialog-case: save")
  (define saved (save-displayed-verification! snapshot))
  (unless (and (equal? (hash-ref saved 'status) "saved")
               (file-exists? target)
               (equal? (file->bytes target) (verification-evidence-bytes snapshot)))
    (error 'dialog-smoke "actual save did not publish the selected immutable snapshot: ~a" saved))
  (call-with-output-file (build-path output "dialog-report.json")
    #:exists 'error
    (lambda (out)
      (write-json (hasheq 'scope "native-dialog-adapter-integration"
                          'platform (case (system-type 'os)
                                      [(windows) "windows"]
                                      [(macosx) "macos"]
                                      [else "linux"]) 'hardware "none"
                          'cancel cancelled 'save saved
                          'exactSnapshot #t) out)))
  (mark "dialog-case: complete"))
