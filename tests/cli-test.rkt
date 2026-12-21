#lang racket/base

;; CLI identity contract: `--version` / `-v` / `version` print exactly one
;; JSON object on stdout and exit 0 — no channel, no device, no network.
;; The test spawns the real CLI as a subprocess (the same file CI compiles),
;; so it pins the argv contract, not an in-process function. The expected
;; version is read from VERSION — the same truth source
;; scripts/check-release-version.sh enforces across CHANGELOG, rivet.rktd,
;; racket/info.rkt, app/backend.rkt and app/cli.rkt.

(require json
         racket/file
         (only-in racket/system system*/exit-code)
         racket/port
         racket/runtime-path
         racket/string
         rackunit)

(define-runtime-path repo-root "../")
(define cli-path (path->string (build-path repo-root "app" "cli.rkt")))
(define expected-version
  (string-trim (file->string (build-path repo-root "VERSION"))))

(define (run-cli argv)
  (define out (open-output-string))
  (parameterize ([current-output-port out])
    (define code
      (apply system*/exit-code (find-system-path 'exec-file) cli-path argv))
    (values (get-output-string out) code)))

(define (check-identity argv)
  (define-values (out code) (run-cli argv))
  (check-equal? code 0 (format "~a must exit 0" argv))
  (check-true (string-prefix? out "{") (format "~a must print one JSON object" argv))
  (define j (read-json (open-input-string out)))
  (check-equal? (hash-ref j 'ok) #t (format "~a must report ok" argv))
  (check-equal? (hash-ref j 'version) expected-version
                (format "~a must report the VERSION file's version" argv))
  (check-equal? (hash-ref j 'product) "Crucible"))

(check-identity '("--version"))
(check-identity '("-v"))
(check-identity '("version"))

;; Wrong fingerprints and overlapping ranges must fail before any transport.
(define (check-rejected doc)
  (define tmp (make-temporary-file "crucible-preflight-~a.json"))
  (dynamic-wind
    void
    (lambda ()
      (call-with-output-file tmp #:exists 'truncate
        (lambda (out) (write-json doc out)))
      (for ([cmd (in-list '("validate" "verify" "flash"))])
        (define-values (out code) (run-cli (list cmd (path->string tmp))))
        (check-equal? code 1 cmd)
        (check-false (hash-ref (string->jsexpr out) 'ok) cmd)))
    (lambda () (delete-file tmp))))

(check-rejected (hasheq 'segments (list (hasheq 'address "0x1000" 'data "AABB"))
                  'expectedFingerprint "0000000000000000"))
(check-rejected
 (hasheq 'segments (list (hasheq 'address "0x1000" 'data "AABB")
                         (hasheq 'address "0x1001" 'data "CC"))))

;; Development builds fail closed before even opening the supplied file.
(for ([argv (in-list '(("update" "check" "--manifest" "missing.json")
                        ("update" "download" "--manifest" "missing.json" "--output" ".")))])
  (define-values (out code) (run-cli argv))
  (check-equal? code 1)
  (check-equal? (hash-ref (string->jsexpr out) 'code) "update_trust_unconfigured"))
(for ([argv (in-list '(("update") ("update" "check" "--manifest" "missing" "--key" "attacker")
                        ("update" "download" "--manifest" "missing")))])
  (define-values (out code) (run-cli argv))
  (check-equal? code 2)
  (check-equal? (hash-ref (string->jsexpr out) 'code) "validation"))
