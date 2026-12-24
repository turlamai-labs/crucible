#lang racket/base
;; Exercise the real trust-root generator and actual CLI argv dispatch
;; with disposable signing keys in an isolated source copy. No network,
;; physical ECU, release credentials, or mutation of checkout sources.
(require rackunit json racket/file racket/path racket/port racket/runtime-path
         racket/system racket/string net/base64
         (only-in crypto crypto-factories generate-private-key pk-key->datum)
         (only-in crypto/libcrypto libcrypto-factory)
         "../app/cli-update-manifest.rkt"
         "../app/update-policy.rkt")

(define-runtime-path root "..")
(define racket-exe (find-system-path 'exec-file))
(define sandbox (make-temporary-file "crucible-trust-test-~a" 'directory))
(define app (build-path sandbox "app"))
(define scripts (build-path sandbox "scripts"))
(define cli (build-path app "cli.rkt"))
(define generator (build-path scripts "embed-update-trust-root.rkt"))
(define root-module (build-path app "update-trust-root.rkt"))
(define feed (build-path sandbox "manifest.json"))
(define output (build-path sandbox "downloads"))
(define key-env #"UPDATE_ED25519_PUBLIC_KEY_B64")
(define key-id "crucible-release-2026")
(crypto-factories (list libcrypto-factory))
(define signer (generate-private-key 'eddsa '((curve ed25519))))
(define other (generate-private-key 'eddsa '((curve ed25519))))
(define (public-env key)
  (base64-encode (pk-key->datum key 'SubjectPublicKeyInfo) #""))
(define current (string-trim (file->string (build-path root "VERSION"))))
(define next "999.0.0")
(define os (platform-symbol))
(define arch (architecture-symbol))
(define (manifest version)
  (define url (format "https://github.com/turlamai-labs/crucible/releases/download/v~a/crucible-~a-~a-~a.zip"
                      version version os arch))
  (update-manifest crucible-update-application-id version 1 'stable
                   "2026-11-01T00:00:00Z" "0.0.0" #f #f 100
                   (list (update-artifact os arch url (make-string 64 #\a) 123 'zip '() 'cli))))
(define (write-feed! key version [id key-id])
  (call-with-output-file feed #:exists 'truncate/replace #:mode 'binary
    (lambda (out) (write-signed-manifest (manifest version) key id out))))
(define packaged-cli #f)
(define (run path argv #:key-env [public-value #f] #:native? [native? #f])
  (define out (open-output-string))
  (define err (open-output-string))
  (define environment (environment-variables-copy (current-environment-variables)))
  (environment-variables-set! environment key-env public-value)
  (define status
    (parameterize ([current-environment-variables environment]
                   [current-directory sandbox]
                   [current-output-port out]
                   [current-error-port err])
      (if native?
          (apply system*/exit-code path argv)
          (apply system*/exit-code racket-exe (path->string path) argv))))
  (values status (get-output-string out) (get-output-string err)))
;; The released Windows ZIP smoke already uses PowerShell's native
;; Remove-Item -LiteralPath -Recurse -Force. Racket's recursive delete
;; failed after relocation with win_err=5 even after permission changes.
;; Use the same native cleanup for our disposable package tree, with
;; bounded retries for transient DLL/scanner locks. Never suppress failure.
(define (remove-disposable-tree! p)
  (when (directory-exists? p)
    (cond
      [(eq? (system-type 'os) 'windows)
       (define ps (or (find-executable-path "pwsh.exe")
                      (find-executable-path "powershell.exe")
                      (error 'cli-update-test "PowerShell not found for package cleanup")))
       (define environment (environment-variables-copy (current-environment-variables)))
       (environment-variables-set! environment #"FLASH_PILOT_TEST_CLEANUP"
                                   (path->bytes (path->complete-path p)))
       (define status
         (parameterize ([current-environment-variables environment]
                        [current-directory root])
           (system*/exit-code
            ps "-NoProfile" "-NonInteractive" "-Command"
            (string-append
             "$p = $env:FLASH_PILOT_TEST_CLEANUP; "
             "for ($i=0; $i -lt 8; $i++) { "
             "try { if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Recurse -Force -ErrorAction Stop }; "
             "if (-not (Test-Path -LiteralPath $p)) { exit 0 } } "
             "catch { if ($i -eq 7) { Write-Error $_; exit 1 } }; Start-Sleep -Milliseconds 250 }; exit 1"))))
       (unless (and (zero? status) (not (directory-exists? p)))
         (error 'cli-update-test "disposable Windows package cleanup failed: ~a" p))]
      [else (delete-directory/files p)])))
(define (invoke args #:key-env [value #f])
  (define-values (status stdout stderr)
    (run (or packaged-cli cli) args #:key-env value #:native? (and packaged-cli #t)))
  (define in (open-input-string stdout))
  (define doc (read-json in))
  (unless (hash? doc)
    (error 'cli-update-test "CLI returned no JSON (exit ~a): ~a" status stderr))
  (check-true (eof-object? (read-json in)) "expected one JSON result")
  (values status doc))
(define check-args (list "update" "check" "--manifest" (path->string feed)))
(define download-args (list "update" "download" "--manifest" (path->string feed)
                            "--output" (path->string output)))
(define (check-rejected args code [env #f])
  (define-values (status doc) (invoke args #:key-env env))
  (check-equal? status 1)
  (check-false (hash-ref doc 'ok))
  (check-equal? (hash-ref doc 'code) code))
(dynamic-wind
  void
  (lambda ()
    (for ([dir (in-list (list app scripts output))]) (make-directory dir))
    (for ([p (in-list (directory-list (build-path root "app")))]
          #:when (equal? (path-get-extension p) #".rkt"))
      (copy-file (build-path root "app" p) (build-path app p)))
    (copy-file (build-path root "scripts" "embed-update-trust-root.rkt") generator)
    (write-feed! signer next)
    ;; Runtime environment cannot configure a development build.
    (check-rejected check-args "update_trust_unconfigured" (public-env signer))
    (define initial (file->bytes root-module))
    (for ([invalid (in-list (list #f #"bad" (base64-encode (make-bytes 44 0) #"")))])
      (define-values (status out err)
        (run generator (list (path->string root-module)) #:key-env invalid))
      (check-not-equal? status 0)
      (check-equal? (file->bytes root-module) initial))
    (define-values (generated stdout stderr)
      (run generator (list (path->string root-module)) #:key-env (public-env signer)))
    (check-equal? generated 0 stderr)
    ;; Correctly signed update is detected even with an attacker key in env.
    (define-values (status doc) (invoke check-args #:key-env (public-env other)))
    (check-equal? status 0)
    (check-true (hash-ref doc 'available))
    (check-equal? (hash-ref doc 'version) next)
    (check-false (hash-ref doc 'installed))
    (check-equal? (hash-ref doc 'size) 123)
    ;; The other signer, wrong key ID, oversize and malformed feeds cannot
    ;; initiate download; there is deliberately no valid network request.
    (write-feed! other next)
    (check-rejected check-args "update_rejected" (public-env other))
    (check-rejected download-args "update_rejected" (public-env other))
    (write-feed! signer next "wrong-id")
    (check-rejected check-args "update_rejected")
    (call-with-output-file feed #:exists 'truncate/replace
      (lambda (out) (write-bytes (make-bytes (add1 crucible-update-manifest-byte-limit) 65) out)))
    (check-rejected check-args "update_rejected")
    (check-rejected download-args "update_rejected")
    (call-with-output-file feed #:exists 'truncate/replace
      (lambda (out) (display "{}" out)))
    (check-rejected check-args "update_rejected")
    (write-feed! signer current)
    (define-values (stale-status stale-doc) (invoke download-args))
    (check-equal? stale-status 0)
    (check-false (hash-ref stale-doc 'available))
    (check-false (hash-ref stale-doc 'installed))
    (check-equal? (directory-list output) '())
    ;; Use the same executable/distribution mechanism as the release build.
    ;; Build in the disposable source tree, move the complete distribution,
    ;; and remove the source before running the native executable.
    (define raco (or (find-executable-path "raco")
                     (find-executable-path "raco.exe")
                     (error 'cli-update-test "raco executable not found")))
    (define windows? (eq? (system-type 'os) 'windows))
    (define build (build-path sandbox "build"))
    (define stage (build-path sandbox "stage"))
    (define relocated (build-path sandbox "relocated distribution"))
    (define exe-name (if windows? "crucible.exe" "crucible"))
    (define exe (build-path build exe-name))
    (make-directory build)
    (make-directory stage)
    (define dist (if windows? (build-path stage "bin") stage))
    (define (build-command! . args)
      (parameterize ([current-directory sandbox])
        (unless (zero? (apply system*/exit-code raco args))
          (error 'cli-update-test "distribution build failed: ~a" (car args)))))
    (build-command! "exe" "-o" (path->string exe) (path->string cli))
    (file-or-directory-permissions exe
      (bitwise-ior #o200 (file-or-directory-permissions exe 'bits)))
    (displayln "[update-package] executable built")
    (build-command! "distribute" (path->string dist) (path->string exe))
    (displayln "[update-package] distribution built")
    (remove-disposable-tree! app)
    (remove-disposable-tree! scripts)
    (remove-disposable-tree! build)
    (rename-file-or-directory stage relocated)
    (displayln "[update-package] source removed and distribution relocated")
    (set! packaged-cli (build-path relocated "bin" exe-name))
    (unless (file-exists? packaged-cli)
      (error 'cli-update-test "missing packaged executable"))
    (write-feed! signer next)
    (define-values (package-status package-doc) (invoke check-args #:key-env (public-env other)))
    (check-equal? package-status 0)
    (check-true (hash-ref package-doc 'available))
    (check-equal? (hash-ref package-doc 'version) next)
    (check-false (hash-ref package-doc 'installed))
    (write-feed! other next)
    (check-rejected download-args "update_rejected" (public-env other))
    (write-feed! signer current)
    (define-values (package-current-status package-current-doc) (invoke download-args))
    (check-equal? package-current-status 0)
    (check-false (hash-ref package-current-doc 'available))
    (check-equal? (directory-list output) '())
    ;; No release trust material in the checkout was modified.
    (check-equal? (file->bytes (build-path root "app" "update-trust-root.rkt")) initial)
    (displayln "[update-package] native signature and rejection assertions completed")
    (flush-output))
  (lambda ()
    (remove-disposable-tree! sandbox)
    (displayln "[update-package] disposable source and distribution removed")))
