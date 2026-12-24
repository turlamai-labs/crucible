#lang racket/base

;; Explicit download boundary for a future installed CLI update command.
;; Authenticate the original feed again at download time, not an exported
;; candidate struct. This module neither discovers a feed nor installs it.
(require racket/file racket/path racket/string
         (only-in waybill download-artifact! verify-artifact!)
         "update-policy.rkt" "cli-update-manifest.rkt")
(provide download-signed-cli-update!)
(provide artifact-url-on-edge)

;; dl.jrtx.site is a Cloudflare worker in front of the GitHub release: the
;; same asset, served from a node that is reachable from mainland China. The
;; signed URL stays the identity the policy checked; the transfer goes to
;; the edge first and to GitHub when the edge cannot deliver. Size and
;; SHA-256 are verified from the signed manifest whichever host answered.
(define edge-release-base "https://dl.jrtx.site/turlamai-labs/crucible/releases/download")
(define github-release-base "https://github.com/turlamai-labs/crucible/releases/download")
(define (artifact-url-on-edge url)
  (if (string-prefix? url github-release-base)
      (string-append edge-release-base (substring url (string-length github-release-base)))
      url))

(define (download-with! transfer signed-bytes output-directory
                        #:user-initiated? consent?
                        #:trusted-public-key trusted-key
                        #:expected-key-id key-id
                        #:current-version version
                        #:platform platform
                        #:architecture architecture
                        #:on-progress progress)
  (unless (eq? consent? #t)
    (error 'download-signed-cli-update! "explicit download authorization required"))
  (define candidate
    (preview-signed-cli-update signed-bytes
                              #:user-initiated? #t
                              #:trusted-public-key trusted-key
                              #:expected-key-id key-id
                              #:current-version version
                              #:platform platform #:architecture architecture))
  (cond
    [(not candidate) #f]
    [else
     (unless (directory-exists? output-directory)
       (error 'download-signed-cli-update! "choose an existing download directory"))
     (define dir (path->complete-path output-directory))
     (define asset (update-candidate-artifact candidate))
     (define name
       (format "crucible-~a-~a-~a.zip"
               (update-manifest-version (update-candidate-manifest candidate))
               platform architecture))
     (define target (build-path dir name))
     ;; Do not overwrite a previous download (including a symlink).
     (when (or (file-exists? target) (directory-exists? target) (link-exists? target))
       (error 'download-signed-cli-update! "download target already exists"))
     (define staging #f)
     (dynamic-wind
       void
       (lambda ()
         (parameterize-break #f
           (set! staging (make-temporary-file "crucible-download-~a" 'directory dir)))
         (define staged (build-path staging "verified.zip"))
         (define (fetch! source)
           (transfer source staged
                     #:size (update-artifact-size asset)
                     #:sha256 (update-artifact-sha256 asset)
                     #:maximum-bytes crucible-update-artifact-byte-limit
                     #:on-progress progress))
         (with-handlers
             ([exn:fail?
               (lambda (_)
                 ;; A partial file from the edge attempt must not be handed to
                 ;; the second transfer.
                 (when (file-exists? staged) (delete-file staged))
                 (fetch! (update-artifact-url asset)))])
           (fetch! (artifact-url-on-edge (update-artifact-url asset))))
         ;; Recheck before publication and never replace a destination that
         ;; appeared while transfer was in progress.
         (verify-artifact! staged (update-artifact-size asset) (update-artifact-sha256 asset))
         (rename-file-or-directory staged target #f)
         target)
       (lambda ()
         (when (and staging (directory-exists? staging))
           (delete-directory/files staging))))]))

(define (download-signed-cli-update! signed-bytes output-directory
                                     #:user-initiated? consent?
                                     #:trusted-public-key trusted-key
                                     #:expected-key-id key-id
                                     #:current-version version
                                     #:platform [platform (platform-symbol)]
                                     #:architecture [architecture (architecture-symbol)]
                                     #:on-progress [progress void])
  (download-with! download-artifact! signed-bytes output-directory
                  #:user-initiated? consent? #:trusted-public-key trusted-key
                  #:expected-key-id key-id #:current-version version
                  #:platform platform #:architecture architecture
                  #:on-progress progress))

(module+ test
  (require rackunit
           (only-in crypto crypto-factories generate-private-key datum->pk-key pk-key->datum)
           (only-in crypto/libcrypto libcrypto-factory)
           (only-in file/sha1 bytes->hex-string)
           (only-in waybill receive-artifact!))
  (crypto-factories (list libcrypto-factory))
  (define signer (generate-private-key 'eddsa '((curve ed25519))))
  (define other (generate-private-key 'eddsa '((curve ed25519))))
  (define pub (datum->pk-key (pk-key->datum signer 'rkt-public) 'rkt-public))
  (define payload #"synthetic zip bytes")
  (define digest (bytes->hex-string (sha256-bytes payload)))
  (define url "https://github.com/turlamai-labs/crucible/releases/download/v0.2.0/crucible-0.2.0-linux-x64.zip")
  (define asset (update-artifact 'linux 'x64 url digest (bytes-length payload) 'zip '() 'cli))
  (define manifest
    (update-manifest crucible-update-application-id "0.2.0" 2 'stable
                     "2026-11-01T00:00:00Z" "0.0.0" #f #f 100 (list asset)))
  (define (sign [key signer] [m manifest])
    (define out (open-output-bytes))
    (write-signed-manifest m key "test" out)
    (get-output-bytes out))
  (define dir (make-temporary-file "crucible-download-test-~a" 'directory))
  (define calls 0)
  (define target (build-path dir "crucible-0.2.0-linux-x64.zip"))
  (define (transfer-for data #:before [before void])
    (lambda (source dest #:size size #:sha256 sha #:maximum-bytes max #:on-progress progress)
      (set! calls (add1 calls))
      ;; The edge is tried first; GitHub is the fallback. Both carry the same
      ;; signed size and digest.
      (check-true (or (equal? source (artifact-url-on-edge url))
                      (equal? source url)))
      (before)
      (receive-artifact! (open-input-bytes data) dest
                         #:size size #:sha256 sha #:maximum-bytes max
                         #:on-progress progress)))
  (define (run transfer [feed (sign)] #:consent? [consent? #t] #:version [version "0.1.0"])
    (download-with! transfer feed dir
                    #:user-initiated? consent? #:trusted-public-key pub
                    #:expected-key-id "test" #:current-version version
                    #:platform 'linux #:architecture 'x64 #:on-progress void))
  (dynamic-wind
    void
    (lambda ()
      (check-exn #rx"authorization" (lambda () (run (transfer-for payload) #:consent? #f)))
      (check-exn #rx"signature verification failed" (lambda () (run (transfer-for payload) (sign other))))
      (check-false (run (transfer-for payload) #:version "0.2.0"))
      (define bad-url (struct-copy update-artifact asset [url (string-append url "?other")]))
      (check-exn #rx"exact official release URL"
                 (lambda () (run (transfer-for payload) (sign signer (struct-copy update-manifest manifest [artifacts (list bad-url)])))))
      (check-equal? calls 0)
      (check-equal? (directory-list dir) '())
      (for ([bad (in-list (list #"short" (make-bytes (bytes-length payload) 0)
                                (bytes-append payload #"extra")))])
        (check-exn exn:fail? (lambda () (run (transfer-for bad))))
        (check-equal? (directory-list dir) '()))
      (check-exn exn:fail?
                 (lambda () (run (transfer-for payload #:before (lambda () (error 'fixture "interrupted"))))))
      (check-equal? (directory-list dir) '())
      (check-equal? (run (transfer-for payload)) target)
      (check-equal? (file->bytes target) payload)
      (define completed calls)
      (check-exn #rx"already exists" (lambda () (run (transfer-for payload))))
      (check-equal? calls completed)
      ;; When the edge cannot deliver, the signed GitHub URL is used.
      (define dir2 (make-temporary-file "crucible-download-test-~a" 'directory))
      (dynamic-wind
        void
        (lambda ()
          (define before calls)
          (define (flaky source dest #:size size #:sha256 sha #:maximum-bytes max #:on-progress progress)
            (set! calls (add1 calls))
            (when (equal? source (artifact-url-on-edge url))
              (error 'fixture "edge unavailable"))
            (receive-artifact! (open-input-bytes payload) dest
                               #:size size #:sha256 sha #:maximum-bytes max
                               #:on-progress progress))
          (check-equal? (download-with! flaky (sign) dir2
                                        #:user-initiated? #t #:trusted-public-key pub
                                        #:expected-key-id "test" #:current-version "0.1.0"
                                        #:platform 'linux #:architecture 'x64 #:on-progress void)
                        (build-path dir2 "crucible-0.2.0-linux-x64.zip"))
          (check-equal? calls (+ before 2))
          (check-equal? (file->bytes (build-path dir2 "crucible-0.2.0-linux-x64.zip")) payload))
        (lambda () (delete-directory/files dir2)))
      (delete-file target)
      ;; Simulate another process publishing a file during transfer.
      (check-exn exn:fail?
                 (lambda ()
                   (run (transfer-for payload #:before
                          (lambda () (call-with-output-file target
                                       (lambda (out) (write-bytes #"existing" out))))))))
      (check-equal? (file->bytes target) #"existing")
      (check-equal? (directory-list dir) (list (file-name-from-path target))))
    (lambda () (delete-directory/files dir))))
