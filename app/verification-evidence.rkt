#lang racket/base
;; Offline verification evidence, not an execution report. Capture once
;; and export the exact immutable result after an explicit local save action.
;; No ECU access, rereading the plan, network or HTTP file-write endpoint.
(require json racket/file racket/path racket/port
         (only-in flashpilot/core/contracts utc-now))
(provide capture-verification-evidence verification-evidence?
         verification-evidence-bytes export-verification-evidence!)
(struct verification-evidence (bytes))
(define (capture-verification-evidence verification-json)
  (unless (string? verification-json)
    (raise-argument-error 'capture-verification-evidence "string?" verification-json))
  (define in (open-input-string verification-json))
  (define result (read-json in))
  (unless (and (hash? result)
               (boolean? (hash-ref result 'ok 'missing))
               (or (string? (hash-ref result 'file #f))
                   ;; An unavailable fixture has no resolved file.
                   (and (eq? #f (hash-ref result 'ok))
                        (eq? 'null (hash-ref result 'file #f))
                        (string? (hash-ref result 'fixtureId #f))
                        (hash? (hash-ref result 'error #f))
                        (member (hash-ref (hash-ref result 'error) 'kind #f)
                                '("fixture-unknown" "fixture-unavailable"))))
               (list? (hash-ref result 'findings #f))
               (or (eq? (hash-ref result 'error #f) 'null)
                   (hash? (hash-ref result 'error #f)))
               (eof-object? (read-json in)))
    (error 'capture-verification-evidence "expected exactly one domain verification result"))
  (define out (open-output-bytes))
  (write-json (hasheq 'schema "flashpilot.verification/v1"
                     'capturedAt (utc-now)
                     'mode "offline-verification" 'ecuContacted #f
                     'verification result) out)
  (newline out)
  (verification-evidence (bytes->immutable-bytes (get-output-bytes out))))
(define (occupied? path)
  (or (file-exists? path) (directory-exists? path) (link-exists? path)))
;; Destination comes from an explicit local save action. Stage beside it,
;; publish without replacement, and remove staging if publication fails.
(define (export-verification-evidence! snapshot destination)
  (unless (verification-evidence? snapshot)
    (raise-argument-error 'export-verification-evidence! "verification-evidence?" snapshot))
  (unless (path-string? destination)
    (raise-argument-error 'export-verification-evidence! "path-string?" destination))
  (define target (path->complete-path destination))
  (define parent (path-only target))
  (unless (and parent (directory-exists? parent) (file-name-from-path target))
    (error 'export-verification-evidence! "choose a file in an existing directory"))
  (when (occupied? target)
    (error 'export-verification-evidence! "destination already exists"))
  (define stage #f)
  (dynamic-wind
    void
    (lambda ()
      ;; Register the stage inside the protected extent, without a break
      ;; between file creation and storing its cleanup handle.
      (parameterize-break #f
        (set! stage (make-temporary-file "flashpilot-verification-~a.tmp" #f parent)))
      (call-with-output-file stage #:exists 'truncate #:mode 'binary
        (lambda (out) (write-bytes (verification-evidence-bytes snapshot) out)))
      (rename-file-or-directory stage target #f)
      target)
    (lambda ()
      (parameterize-break #f
        (when (and stage (file-exists? stage)) (delete-file stage))))))
(module+ test
  (require rackunit racket/runtime-path "domain.rkt")
  (define-runtime-path examples "../examples")
  (define temp (make-temporary-file "flashpilot-verification-export-~a" 'directory))
  (dynamic-wind
    void
    (lambda ()
      (define plan (build-path temp "plan.json"))
      (copy-file (build-path examples "plan.sim.json") plan)
      (copy-file (build-path examples "fw.bin") (build-path temp "fw.bin"))
      (define source-result (domain:verify-plan (path->string plan)))
      (define result (string->jsexpr source-result))
      (check-true (hash-ref result 'ok))
      (define evidence (capture-verification-evidence source-result))
      (check-true (immutable? (verification-evidence-bytes evidence)))
      (delete-file plan)
      (define changed (domain:verify-plan (path->string plan)))
      (check-false (hash-ref (string->jsexpr changed) 'ok))
      (define target (build-path temp "verified.json"))
      (check-equal? (export-verification-evidence! evidence target) target)
      (define exported (call-with-input-file target read-json))
      (check-equal? (hash-ref exported 'schema) "flashpilot.verification/v1")
      (check-equal? (hash-ref exported 'mode) "offline-verification")
      (check-false (hash-ref exported 'ecuContacted))
      (check-equal? (hash-ref exported 'verification) result)
      (check-true (string? (hash-ref exported 'capturedAt)))
      (define original (file->bytes target))
      (define failed (capture-verification-evidence changed))
      (check-exn exn:fail? (lambda () (export-verification-evidence! failed target)))
      (check-equal? (file->bytes target) original)
      (define failure-target (build-path temp "failure.json"))
      (export-verification-evidence! failed failure-target)
      (define failure (hash-ref (call-with-input-file failure-target read-json) 'verification))
      (check-false (hash-ref failure 'ok))
      (check-equal? (hash-ref (hash-ref failure 'error) 'kind) "plan-unreadable")
      (check-exn exn:fail? (lambda () (export-verification-evidence! evidence (build-path temp "missing" "report.json"))))
      (check-exn exn:fail? (lambda () (export-verification-evidence! evidence temp)))
      ;; Occupied directories must remain directories, with their contents
      ;; untouched; publication failures must not leave a staging file.
      (define occupied-directory (build-path temp "occupied.json"))
      (make-directory occupied-directory)
      (define sentinel (build-path occupied-directory "keep"))
      (call-with-output-file sentinel (lambda (out) (display "keep" out)))
      (check-exn exn:fail?
                 (lambda () (export-verification-evidence! evidence occupied-directory)))
      (check-equal? (file->string sentinel) "keep")
      (delete-directory/files occupied-directory)
      (when (eq? (system-type 'os) 'unix)
        ;; A dangling symlink is occupied even though file-exists? is false.
        (define dangling (build-path temp "dangling.json"))
        (define missing (build-path temp "must-not-be-created.json"))
        (make-file-or-directory-link missing dangling)
        (check-exn exn:fail?
                   (lambda () (export-verification-evidence! evidence dangling)))
        (check-true (link-exists? dangling))
        (check-false (file-exists? missing))
        (delete-file dangling))
      (for ([bad (in-list '("{}" "[]" "{\"ok\":true}" "not-json"))])
        (check-exn exn:fail? (lambda () (capture-verification-evidence bad))))
      (check-exn exn:fail? (lambda () (capture-verification-evidence (string-append source-result " {}"))))
      (define fixture-failure
        (parameterize ([current-fixtures-directory (lambda () #f)])
          (domain:verify-fixture "sim-can")))
      (define fixture-evidence (capture-verification-evidence fixture-failure))
      (define fixture-target (build-path temp "fixture-unavailable.json"))
      (export-verification-evidence! fixture-evidence fixture-target)
      (check-equal? (hash-ref (call-with-input-file fixture-target read-json) 'verification)
                    (string->jsexpr fixture-failure))
      (define unknown (domain:verify-fixture "../plan.sim.json"))
      (check-equal? (hash-ref (bytes->jsexpr
                               (verification-evidence-bytes
                                (capture-verification-evidence unknown)))
                              'verification)
                    (string->jsexpr unknown))
      ;; A successful result cannot claim a missing file.
      (check-exn exn:fail?
                 (lambda ()
                   (capture-verification-evidence
                    (jsexpr->string (hash-set result 'file 'null)))))
      (check-equal? (sort (map path->string (directory-list temp)) string<?)
                    '("failure.json" "fixture-unavailable.json" "fw.bin" "verified.json")))
    (lambda () (delete-directory/files temp))))
