#lang racket/base

;; Synthetic signing keys only: offline signed-release and attacker-negative
;; tests. No GitHub access, ECU, installed binary, or release secret is needed.

(require crypto
         (only-in crypto/libcrypto libcrypto-factory)
         rackunit
         json
         waybill/manifest/envelope
         "../app/cli-update-manifest.rkt"
         "../app/update-policy.rkt")

(crypto-factories (list libcrypto-factory))
(define signer (generate-private-key 'eddsa '((curve ed25519))))
(define wrong-signer (generate-private-key 'eddsa '((curve ed25519))))
(define pub (datum->pk-key (pk-key->datum signer 'rkt-public) 'rkt-public))
(define key-id "crucible-test-2026")
(define canonical-url
  "https://github.com/turlamai-labs/crucible/releases/download/v0.2.0/crucible-0.2.0-linux-x64.zip")
(define cli-asset
  (update-artifact 'linux 'x64 canonical-url (make-string 64 #\a)
                   100000 'zip '() 'cli))
(define feed
  (update-manifest crucible-update-application-id "0.2.0" 2 'stable
                   "2026-11-01T00:00:00Z" "0.0.0"
                   #f #t 100 (list cli-asset)))
(define (signed manifest [key signer] [id key-id])
  (define out (open-output-bytes))
  (write-signed-manifest manifest key id out)
  (get-output-bytes out))
(define real-feed (signed feed))
(define (preview payload
                 #:consent? [consent? #t]
                 #:version [version "0.1.0"]
                 #:key-id [expected-key-id key-id]
                 #:platform [platform 'linux]
                 #:arch [arch 'x64])
  (preview-signed-cli-update
   payload #:user-initiated? consent?
   #:trusted-public-key pub #:expected-key-id expected-key-id
   #:current-version version #:platform platform #:architecture arch))

(check-exn #rx"explicit user or agent request"
           (lambda () (preview real-feed #:consent? #f)))
(check-exn #rx"embedded update signing key ID"
           (lambda () (preview real-feed #:key-id "")))
(check-exn #rx"metadata exceeds byte limit"
           (lambda ()
             (preview (make-bytes (add1 crucible-update-manifest-byte-limit) 42))))
(define candidate (preview real-feed))
(check-true (update-candidate? candidate))
(check-equal? (update-artifact-component
               (update-candidate-artifact candidate)) 'cli)
(check-equal? (update-artifact-url
               (update-candidate-artifact candidate)) canonical-url)

;; Already current, downgrade, wrong OS or CPU cannot trigger an update.
(check-false (preview real-feed #:version "0.2.0"))
(check-false (preview real-feed #:version "0.3.0"))
(check-false (preview real-feed #:platform 'windows))
(check-false (preview real-feed #:arch 'arm64))
(check-exn #rx"signature verification failed"
           (lambda () (preview (signed feed wrong-signer))))
(check-exn #rx"unexpected key"
           (lambda () (preview (signed feed signer "attacker-key"))))
(check-exn #rx"application identity mismatch"
           (lambda ()
             (preview (signed (struct-copy update-manifest feed
                                [application-id "site.jrtx.another"])))) )

;; Even a validly signed feed cannot substitute a moving release alias,
;; foreign GitHub owner, wrong archive, or query/fragment-bearing path.
(for ([url (in-list
            (list
             "https://github.com/turlamai-labs/crucible/releases/latest/download/crucible-linux-x64.zip"
             "https://github.com/other/crucible/releases/download/v0.2.0/crucible-0.2.0-linux-x64.zip"
             "https://github.com/turlamai-labs/crucible/releases/download/v0.2.0/crucible-0.2.0-linux-x64.exe"
             (string-append canonical-url "?download=1")
             (string-append canonical-url "#fragment")))])
  (define altered
    (struct-copy update-manifest feed
      [artifacts (list (struct-copy update-artifact cli-asset [url url]))]))
  (check-exn #rx"exact official release URL"
             (lambda () (preview (signed altered)))))

;; Signed app payloads are not CLI updates, and no unsigned sidecar is
;; permitted to stand in for the real ZIP's signed hash and exact size.
(check-false
 (preview (signed (struct-copy update-manifest feed
                    [artifacts (list (struct-copy update-artifact cli-asset
                                        [component 'app]))]))))
(check-exn #rx"maximum download bytes"
           (lambda ()
             (preview (signed (struct-copy update-manifest feed
                                [artifacts
                                 (list (struct-copy update-artifact cli-asset
                                        [size (add1 crucible-update-artifact-byte-limit)]))])))))

;; An independently constructed schema-1 payload (not the new serializer)
;; proves the existing wire contract can still be consumed.
(define (fixture-bytes doc)
  (define payload (string->bytes/utf-8 (jsexpr->string doc)))
  (define out (open-output-bytes))
  (write-signed-envelope payload key-id (lambda (p) (pk-sign signer p)) out)
  (get-output-bytes out))
(define fixture-asset
  (hasheq 'platform "linux" 'architecture "x64" 'url canonical-url
          'sha256 (make-string 64 #\a) 'size 100000
          'installer "zip" 'arguments '() 'component "cli"))
(define fixture
  (hasheq 'schema 1 'application_id "site.jrtx.crucible" 'version "0.2.0"
          'build 2 'channel "stable" 'published_at "2026-11-01T00:00:00Z"
          'minimum_version "0.0.0" 'previous_version 'null
          'rollback_allowed #f 'rollout 100 'artifacts (list fixture-asset)))
(check-equal? (update-artifact-url (update-candidate-artifact (preview (fixture-bytes fixture))))
              canonical-url)
(check-false (preview (fixture-bytes (hash-set fixture 'rollout 0))))
(check-false (preview (fixture-bytes (hash-set fixture 'minimum_version "0.1.1"))))
(check-exn #rx"duplicate artifact identity"
           (lambda () (preview (fixture-bytes (hash-set fixture 'artifacts (list fixture-asset fixture-asset))))))
(check-exn #rx"invalid schema fields"
           (lambda () (preview (fixture-bytes (hash-set fixture 'unexpected #t)))))
(check-false (preview (fixture-bytes (hash-set fixture 'artifacts (list (hash-remove fixture-asset 'component))))))

(displayln "Crucible signed CLI update preview tests passed")
