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
(make-directory* evidence)
(define tmp (make-temporary-file "crucible-package-smoke-~a" 'directory))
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
       (build-app #:entry (build-path source "host" "main.rkt") #:name "Crucible"
                  #:version (string-trim (file->string version-file))
                  #:identifier "site.jrtx.crucible"
                  #:out-dir dist)))
   ;; A source-backed runtime path now fails rather than quietly reading
   ;; the builder's copy. Relocate the whole distribution, preserving its
   ;; platform-specific relative library and resource layout.
   (delete-directory/files source)
   (rename-file-or-directory actual relocated)
   (define candidates
     (case (system-type 'os)
       [(macosx) (list (build-path relocated "Crucible.app" "Contents" "MacOS" "Crucible"))]
       [(windows) (list (build-path relocated "Crucible.exe")
                        (build-path relocated "bin" "Crucible.exe"))]
       [else (list (build-path relocated "Crucible")
                   (build-path relocated "bin" "Crucible"))]))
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
                (= (length checks) 12)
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
   (displayln "[package-smoke] relocated packaged executable: all 12 checks passed"))
 (lambda () (delete-directory/files tmp)))
