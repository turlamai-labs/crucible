#lang racket/base
(require glaze/dialogs "../app/verification-save.rkt")
(provide save-displayed-verification!)
;; Pinned Glaze returns a list of paths from the Windows save dialog,
;; and a path or #f on other platforms. Accept exactly one selection.
(define (one-destination selected)
  (cond [(not selected) #f]
        [(path-string? selected) selected]
        [(and (list? selected) (= (length selected) 1)
              (path-string? (car selected))) (car selected)]
        [else (error 'verification-export "unexpected save dialog result")]))
(define save-displayed-verification!
  (make-verification-saver dialog-supported?
    (lambda ()
      ;; Offer a meaningful filename on macOS. The pinned Windows picker
      ;; must not receive a default-name override; preserve Linux behavior.
      ;; This is a suggestion only: the native panel still selects the path.
      (one-destination
       (save-file-dialog #:title "Export verification evidence"
                         #:default-name (and (eq? (system-type 'os) 'macosx)
                                             "verification-evidence.json")
                         #:directory (current-directory)
                         #:filters '(("JSON evidence" "*.json")))))))
(module+ test
  (require rackunit)
  (define p (build-path (current-directory) "evidence.json"))
  (check-false (one-destination #f))
  (check-equal? (one-destination p) p)
  (check-equal? (one-destination (list p)) p)
  (check-exn exn:fail? (lambda () (one-destination (list p p))))
  (check-exn exn:fail? (lambda () (one-destination '()))))
