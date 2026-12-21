#lang racket/base
(require racket/port racket/file
         "update-trust-root.rkt" "cli-update-manifest.rkt"
         "update-policy.rkt" "cli-update-download.rkt")
(provide cli-update-command)
;; Return JSON and an exit status; caller prints one line. The manifest is
;; deliberately supplied as a local file in this slice (no discovery yet).
;; The only root consulted is the compiled release root.
(define (cli-update-command argv current-version)
  (define (failure code message [status 1])
    (values (hasheq 'ok #f 'code code 'error message) status))
  (define action
    (cond [(and (= (length argv) 3) (equal? (car argv) "check")
                (equal? (cadr argv) "--manifest")) 'check]
          [(and (= (length argv) 5) (equal? (car argv) "download")
                (equal? (cadr argv) "--manifest")
                (equal? (list-ref argv 3) "--output")) 'download]
          [else #f]))
  (cond
    [(not action)
     (failure "validation" "Use update check --manifest FILE or update download --manifest FILE --output DIRECTORY." 2)]
    [(not embedded-update-public-key-der)
     (failure "update_trust_unconfigured" "This build has no embedded official update trust root.")]
    [else
     (with-handlers ([exn:break? (lambda (_) (failure "update_cancelled" "Update cancelled."))]
                     [exn:fail? (lambda (_) (failure "update_rejected" "Update could not be authenticated or completed; no installation performed."))])
       (define key (decode-ed25519-public-key embedded-update-public-key-der))
       (define manifest-path (list-ref argv 2))
       (define feed
         (call-with-input-file manifest-path #:mode 'binary
           (lambda (in) (read-bytes (add1 crucible-update-manifest-byte-limit) in))))
       (unless (and (bytes? feed) (<= (bytes-length feed) crucible-update-manifest-byte-limit))
         (error 'update "manifest exceeds byte limit or is empty"))
       (define candidate
         (preview-signed-cli-update feed #:user-initiated? #t
                                    #:trusted-public-key key
                                    #:expected-key-id embedded-update-key-id
                                    #:current-version current-version))
       (cond
         [(not candidate) (values (hasheq 'ok #t 'available #f 'installed #f) 0)]
         [else
          (define asset (update-candidate-artifact candidate))
          (define result
            (hasheq 'ok #t 'available #t 'installed #f
                    'version (update-manifest-version (update-candidate-manifest candidate))
                    'size (update-artifact-size asset)
                    'sha256 (update-artifact-sha256 asset)
                    'url (update-artifact-url asset)))
          (if (eq? action 'check)
              (values result 0)
              (let ([path (download-signed-cli-update! feed (list-ref argv 4)
                                      #:user-initiated? #t
                                      #:trusted-public-key key
                                      #:expected-key-id embedded-update-key-id
                                      #:current-version current-version)])
                (values (hash-set result 'downloaded (path->string path)) 0)))]))]))
