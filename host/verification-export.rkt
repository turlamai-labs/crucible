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
      ;; Avoid a default-name override with the pinned Windows picker.
      (one-destination
       (save-file-dialog #:title "Export verification evidence"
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
