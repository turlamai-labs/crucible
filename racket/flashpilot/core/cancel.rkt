#lang racket/base

;; Time + cooperative cancellation primitives shared by the transport and
;; protocol layers. A cancel token is a zero-count semaphore: posting it
;; fires every waiter's cancel-evt and requests cooperative abort.

(require racket/format)

(require flashpilot/core/contracts)

(provide make-cancel-token
         cancel-token!
         cancel-token-cancelled?
         cancel-evt)

(struct cancel-token (sema))

(define (make-cancel-token) (cancel-token (make-semaphore 0)))

(define (cancel-token! t)
  (semaphore-post (cancel-token-sema t)))

;; Observation must not consume the signal. Every subsequent state query
;; and every transport waiter must still see cancellation.
(define (cancel-token-cancelled? t)
  (and t (sync/timeout 0 (semaphore-peek-evt (cancel-token-sema t))) #t))

;; A synchronizable event that fires when the token is cancelled.
(define (cancel-evt t)
  (if t
      (handle-evt (semaphore-peek-evt (cancel-token-sema t)) (lambda (_) (void)))
      never-evt))


(module+ test
  (require rackunit)
  (test-case "cancellation remains visible after state queries and waits"
    (define token (make-cancel-token))
    (check-false (cancel-token-cancelled? #f))
    (check-false (sync/timeout 0 (cancel-evt #f)))
    (check-false (cancel-token-cancelled? token))
    (check-false (sync/timeout 0 (cancel-evt token)))
    (cancel-token! token)
    (check-true (cancel-token-cancelled? token))
    (check-true (cancel-token-cancelled? token))
    (check-not-false (sync/timeout 0 (cancel-evt token)))
    (check-not-false (sync/timeout 0 (cancel-evt token)))
    (check-true (cancel-token-cancelled? token)))
  (test-case "one cancellation wakes every registered waiter"
    (define token (make-cancel-token))
    (define ready (make-semaphore 0))
    (define result (make-channel))
    (define workers
      (for/list ([i (in-range 2)])
        (thread
         (lambda ()
           (semaphore-post ready)
           (channel-put result (and (sync/timeout 2 (cancel-evt token)) #t))))))
    (dynamic-wind
      void
      (lambda ()
        (for ([i (in-range 2)])
          (check-not-false (sync/timeout 2 ready)))
        (cancel-token! token)
        (check-true (cancel-token-cancelled? token))
        (for ([i (in-range 2)])
          (check-true (sync/timeout 2 result)))
        (check-true (cancel-token-cancelled? token)))
      (lambda ()
        (for ([worker (in-list workers)])
          (unless (sync/timeout 0 worker) (kill-thread worker)))))))
