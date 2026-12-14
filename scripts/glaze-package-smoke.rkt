#lang racket/base
;; Build the production entry with Glaze, then exercise the actual executable
;; from an empty working directory after deleting its staged source tree
;; and relocating the distribution. This is packaged simulator smoke,
;; not an installed-package or physical-ECU qualification.
(require glaze/build json racket/file racket/list racket/path racket/port
         racket/runtime-path racket/string racket/system)
(define-runtime-path root "..")
(define-runtime-path version-file "../VERSION")
(define-runtime-path evidence "../.glaze/acceptance/packaged")
(define args (vector->list (current-command-line-arguments)))
(define prototype-css (build-path root "design" "prototype" "shared.css"))
(define packaged-css (build-path root "host" "web" "shared.css"))
(unless (and (file-exists? prototype-css)
             (file-exists? packaged-css)
             (bytes=? (file->bytes prototype-css) (file->bytes packaged-css)))
  (error 'package-smoke "host UI tokens drifted from design/prototype/shared.css"))
(define node (find-executable-path "node"))
(unless node (error 'package-smoke "Node.js is required to syntax-check the packaged UI controller"))
(unless (zero? (system*/exit-code node "--check"
                                 (path->string (build-path root "host" "web" "app.js"))))
  (error 'package-smoke "host/web/app.js failed Node.js syntax validation"))
(define platform (case (system-type 'os) [(unix) "linux"] [(windows) "windows"] [(macosx) "macos"] [else "unsupported"]))
(define interactive? (equal? args (list (string-append "--interactive-" platform))))
(unless (or (null? args) (and interactive? (not (equal? platform "unsupported"))))
  (error 'package-smoke "expected no args or platform-specific --interactive flag"))
(make-directory* evidence)
(define tmp (make-temporary-file "flashpilot-package-smoke-~a" 'directory))
;; WebView child processes may release their cache files shortly after
;; the native application exits. Keep cleanup bounded and fail if it
;; cannot complete; do not convert a failed test into a successful one.
(define (remove-disposable-tree! p)
  (when (directory-exists? p)
    (if (eq? (system-type 'os) 'windows)
        (let ([ps (or (find-executable-path "pwsh.exe")
                      (error 'package-smoke "PowerShell unavailable for cleanup"))]
              [env (environment-variables-copy (current-environment-variables))])
          (environment-variables-set! env #"FLASH_PILOT_TEST_CLEANUP" (path->bytes p))
          (define status
            (parameterize ([current-environment-variables env] [current-directory root])
              (system*/exit-code ps "-NoProfile" "-NonInteractive" "-Command"
                (string-append
                 "$p = $env:FLASH_PILOT_TEST_CLEANUP; "
                 "for ($i=0; $i -lt 12; $i++) { "
                 "try { if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Recurse -Force -ErrorAction Stop }; "
                 "if (-not (Test-Path -LiteralPath $p)) { exit 0 } } "
                 "catch { if ($i -eq 11) { Write-Error $_; exit 1 } }; Start-Sleep -Milliseconds 500 }; exit 1"))))
          (unless (and (zero? status) (not (directory-exists? p)))
            (error 'package-smoke "Windows disposable directory cleanup failed: ~a" p)))
        (let loop ([attempt 0])
          (with-handlers ([exn:fail:filesystem?
                           (lambda (e)
                             (cond [(not (directory-exists? p)) (void)]
                                   [(< attempt 11) (sleep 0.5) (loop (add1 attempt))]
                                   [else (raise e)]))])
            (delete-directory/files p))))))
(define (stop-native! child)
  (when (eq? (subprocess-status child) 'running)
    (when (eq? (system-type 'os) 'windows)
      ;; WebView2 browser processes are descendants of this isolated
      ;; test app. Stop only that launched process tree, never by name.
      (define taskkill (find-executable-path "taskkill.exe"))
      (when taskkill
        (void (system*/exit-code taskkill "/PID" (number->string (subprocess-pid child)) "/T" "/F"))))
    (when (eq? (subprocess-status child) 'running)
      (subprocess-kill child #t)))
  (subprocess-wait child))
(dynamic-wind
 void
 (lambda ()
   (define source (build-path tmp "build-source"))
   (define dist (build-path tmp "dist"))
   (define relocated (build-path tmp "relocated distribution"))
   (define cwd (build-path tmp "clean-cwd"))
   (make-directory source)
   (make-directory cwd)
   ;; Copy only the application sources and bundled fixtures, not the
   ;; checkout or installed collection. The latter is needed at build time.
   (for ([name (in-list '("host" "app" "examples"))])
     (copy-directory/files (build-path root name) (build-path source name)))
   (for ([name '("native-report.json" "bench.png" "launch.log" "isolation.json")])
     (define p (build-path evidence name))
     (when (file-exists? p) (delete-file p)))
   (define actual
     (parameterize ([current-directory source])
       (build-app #:entry (build-path source "host" "main.rkt") #:name "FlashPilot"
                  #:version (string-trim (file->string version-file))
                  #:identifier "site.jrtx.flashpilot"
                  #:out-dir dist)))
   ;; A source-backed runtime path now fails rather than quietly reading
   ;; the builder's copy. Relocate the whole distribution, preserving its
   ;; platform-specific relative library and resource layout.
   (delete-directory/files source)
   (rename-file-or-directory actual relocated)
   (define candidates
     (case (system-type 'os)
       [(macosx) (list (build-path relocated "FlashPilot.app" "Contents" "MacOS" "FlashPilot"))]
       [(windows) (list (build-path relocated "FlashPilot.exe")
                        (build-path relocated "bin" "FlashPilot.exe"))]
       [else (list (build-path relocated "FlashPilot")
                   (build-path relocated "bin" "FlashPilot"))]))
   (define executable (findf file-exists? candidates))
   (unless executable (error 'package-smoke "packaged executable missing"))
   (define log-path (build-path evidence "launch.log"))
   (dynamic-wind
     void
     (lambda ()
       (call-with-output-file log-path #:exists 'truncate/replace
         (lambda (log)
           (parameterize ([current-directory cwd])
             (define-values (child stdout stdin stderr)
               (subprocess log #f 'stdout executable "--verify" (path->string evidence)))
             (close-output-port stdin)
             (unless (sync/timeout 120 child)
               (subprocess-kill child #t)
               (subprocess-wait child)
               (error 'package-smoke "packaged verification timed out"))
             (unless (equal? (subprocess-status child) 0)
               (error 'package-smoke "packaged verifier failed: ~a" (subprocess-status child)))))))
     (lambda ()
       ;; Keep the full artifact, but surface diagnostics immediately in CI.
       (when (file-exists? log-path)
         (call-with-input-file log-path
           (lambda (in) (copy-port in (current-error-port)))))))
   (define report (call-with-input-file (build-path evidence "native-report.json") read-json))
   (define checks (hash-ref report 'checks))
   (unless (and (equal? (hash-ref report 'hardware) "simulator-only")
                (= (length checks) 22)
                (andmap (lambda (c) (eq? #t (hash-ref c 'passed #f))) checks)
                (positive? (file-size (build-path evidence "bench.png"))))
     (error 'package-smoke "missing or failed packaged evidence"))
   (call-with-output-file (build-path evidence "isolation.json") #:exists 'truncate/replace
     (lambda (out)
       (write-json (hasheq 'stagedSourceRemoved (not (directory-exists? source))
                           'distributionRelocated (and (directory-exists? relocated)
                                                       (not (directory-exists? dist)))
                           'launchWorkingDirectory "empty"
                           'scope "staged-source-isolation; build-time engine collection remains installed")
                   out)))
   (displayln "[package-smoke] relocated packaged executable: all 22 checks passed")
   (when interactive?
     ;; Normal production launch, no test-only flag. Copy a separate user
     ;; plan outside the deleted build source to exercise explicit path entry.
     (define user-plans (build-path tmp "user-plans"))
     (copy-directory/files (build-path root "examples") user-plans)
     (define plan (build-path user-plans "plan.sim.json"))
     (define invalid-plan (string->path (string-append (path->string plan) ".invalid")))
     (call-with-output-file invalid-plan #:exists 'truncate/replace
       (lambda (out) (display "[]" out)))
     (define interaction (build-path evidence (string-append platform "-interaction")))
     (when (directory-exists? interaction) (delete-directory/files interaction))
     (make-directory* interaction)
     (define home (build-path tmp "isolated-home"))
     (make-directory home)
     (define env (environment-variables-copy (current-environment-variables)))
     (environment-variables-set! env #"HOME" (path->bytes home))
     (environment-variables-set! env #"XDG_CONFIG_HOME" (path->bytes home))
     (environment-variables-set! env #"NO_AT_BRIDGE" #"0")
     (call-with-output-file (build-path interaction "launch.log") #:exists 'truncate/replace
       (lambda (log)
         (parameterize ([current-directory cwd]
                        [current-environment-variables env])
           (define-values (child _stdout stdin _stderr)
             (subprocess log #f 'stdout executable))
           (close-output-port stdin)
           (dynamic-wind
             void
             (lambda ()
               (define driver-args
                 (case (system-type 'os)
                   [(unix)
                    (list "/usr/bin/python3"
                          (path->string (build-path root "scripts" "glaze-linux-interaction.py"))
                          "--output" (path->string interaction) "--plan" (path->string plan))]
                   [(windows)
                    (list (or (find-executable-path "pwsh.exe") (error 'package-smoke "pwsh unavailable"))
                          "-NoProfile" "-NonInteractive" "-File"
                          (path->string (build-path root "scripts" "glaze-windows-interaction.ps1"))
                          "-AppPid" (number->string (subprocess-pid child))
                          "-Output" (path->string interaction) "-Plan" (path->string plan))]
                   [(macosx)
                    ;; Use a compiled accessibility driver, matching the
                    ;; existing macOS qualification approach. Record the
                    ;; exact executable path for LaunchServices resolution.
                    (define driver (build-path tmp "glaze-macos-ax"))
                    (unless (system* "/usr/bin/swiftc"
                                     (path->string (build-path root "scripts" "glaze-macos-interaction.swift"))
                                     "-o" (path->string driver)
                                     "-framework" "AppKit" "-framework" "ApplicationServices")
                      (error 'package-smoke "macOS accessibility driver compilation failed"))
                    (list (path->string driver)
                          (number->string (subprocess-pid child))
                          (path->string interaction) (path->string plan)
                          (path->string executable))]))
               (define-values (driver _out driver-in _err)
                 (apply subprocess log #f 'stdout driver-args))
               (close-output-port driver-in)
               (unless (sync/timeout 240 driver)
                 (subprocess-kill driver #t)
                 (subprocess-wait driver)
                 (error 'package-smoke "native interaction driver timed out"))
               (unless (equal? (subprocess-status driver) 0)
                 (flush-output log)
                 (call-with-input-file (build-path interaction "launch.log")
                   (lambda (in) (copy-port in (current-error-port))))
                 (error 'package-smoke "native interaction failed: ~a"
                        (subprocess-status driver))))
             (lambda ()
               (stop-native! child))))))
     (define trace (call-with-input-file (build-path interaction "interaction-trace.json") read-json))
     (define expected-actions (if (member platform '("windows" "linux")) 16 9))
     (unless (and (eq? #t (hash-ref trace 'completed #f))
                  (= expected-actions (length (hash-ref trace 'actions '()))))
       (error 'package-smoke "incomplete native interaction trace"))
     (when (member platform '("windows" "linux"))
       ;; The driver's displayed JSON is obtained through native accessibility.
       ;; Compare all domain fields, not just a fingerprint or success flag.
       (define displayed
         (call-with-input-file (build-path interaction "displayed-verification.json") read-json))
       (define exported
         (call-with-input-file (build-path interaction "packaged-verification.json") read-json))
       (unless (and (equal? (hash-ref exported 'schema #f) "flashpilot.verification/v1")
                    (equal? (hash-ref exported 'mode #f) "offline-verification")
                    (eq? (hash-ref exported 'ecuContacted #t) #f)
                    (equal? (hash-ref exported 'verification #f)
                            (hash-remove displayed 'verificationId)))
         (error 'package-smoke "native export differs from the displayed verification")))
     (printf "[package-smoke] ~a native ~a accessibility actions verified~n" expected-actions platform)))
 (lambda () (remove-disposable-tree! tmp)))
