#lang racket/base
;; Dialog-independent controller for the explicit local Save action.
;; The trusted host supplies the picker, never the web page. A request
;; carries a captured snapshot rather than a destination or fresh plan.
(require racket/file racket/path "verification-evidence.rkt")
(provide make-verification-saver)

(define (reply status [path #f])
  (hasheq 'ok (equal? status "saved") 'status status
          'file (if path (path->string path) 'null)))

(define (make-verification-saver supported? choose-file)
  (define busy (make-semaphore 1))
  (lambda (snapshot)
    (cond
      [(not (verification-evidence? snapshot)) (reply "no-verification")]
      [(not (semaphore-try-wait? busy)) (reply "save-in-progress")]
      [else
       (dynamic-wind
         void
         (lambda ()
           (with-handlers ([exn:fail? (lambda (_) (reply "dialog-failed"))])
             (cond
               [(not (supported?)) (reply "dialog-unavailable")]
               [else
                (define selected (choose-file))
                (cond
                  [(not selected) (reply "cancelled")]
                  [(not (and (path-string? selected) (absolute-path? selected)))
                   (reply "invalid-destination")]
                  [else
                   (define target (path->complete-path selected))
                   (define (occupied?)
                     (or (file-exists? target) (directory-exists? target)
                         (link-exists? target)))
                   (if (occupied?)
                       (reply "destination-exists")
                       (with-handlers ([exn:fail? (lambda (_)
                                                   (reply (if (occupied?)
                                                              "destination-exists"
                                                              "write-failed")))])
                         (reply "saved" (export-verification-evidence! snapshot target))))])])))
         (lambda () (semaphore-post busy)))])))

(module+ test
  (require rackunit json racket/runtime-path "domain.rkt")
  (define-runtime-path examples "../examples")
  (define raw (domain:verify-plan (path->string (build-path examples "plan.sim.json"))))
  (define snapshot (capture-verification-evidence raw))
  (define temp (make-temporary-file "flashpilot-save-dialog-~a" 'directory))
  (dynamic-wind
    void
    (lambda ()
      (define target (build-path temp "evidence.json"))
      (define picked 0)
      (define (saver support destination)
        (make-verification-saver support
          (lambda () (set! picked (add1 picked)) destination)))
      (define save (saver (lambda () #t) target))
      (check-equal? (hash-ref (save #f) 'status) "no-verification")
      (check-equal? picked 0)
      (check-equal? (hash-ref ((saver (lambda () #f) target) snapshot) 'status)
                    "dialog-unavailable")
      (check-equal? picked 0)
      (check-equal? (hash-ref ((saver (lambda () #t) #f) snapshot) 'status)
                    "cancelled")
      (check-false (file-exists? target))
      (check-equal? (hash-ref ((saver (lambda () #t) "relative.json") snapshot) 'status)
                    "invalid-destination")
      (check-equal? (hash-ref ((make-verification-saver
                               (lambda () #t) (lambda () (error 'dialog "failure")))
                              snapshot) 'status)
                    "dialog-failed")
      (check-equal? (hash-ref ((saver (lambda () #t) (build-path temp "missing" "out.json"))
                              snapshot) 'status)
                    "write-failed")
      (check-equal? (hash-ref (save snapshot) 'status) "saved")
      (check-equal? (file->bytes target) (verification-evidence-bytes snapshot))
      (check-equal? (hash-ref (save snapshot) 'status) "destination-exists")
      (check-equal? (file->bytes target) (verification-evidence-bytes snapshot))
      ;; Reentrant save attempt must not open a second native dialog.
      (define nested #f)
      (define guarded
        (make-verification-saver (lambda () #t)
          (lambda () (set! nested (guarded snapshot)) #f)))
      (check-equal? (hash-ref (guarded snapshot) 'status) "cancelled")
      (check-equal? (hash-ref nested 'status) "save-in-progress")
      ;; Cancellation releases the guard for the next explicit action.
      (check-equal? (hash-ref (guarded snapshot) 'status) "cancelled")
      (check-equal? (map path->string (directory-list temp)) '("evidence.json")))
    (lambda () (delete-directory/files temp))))
