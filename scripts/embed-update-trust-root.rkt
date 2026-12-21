#lang racket/base
(require net/base64 racket/file
         "../app/cli-update-manifest.rkt")
;; Public-key input only. The caller has already authenticated the release
;; configuration; this generator never needs the signing private key.
(define args (vector->list (current-command-line-arguments)))
(unless (= (length args) 1)
  (error 'embed-update-trust-root "expected output module path"))
(define encoded (getenv "UPDATE_ED25519_PUBLIC_KEY_B64"))
(unless (and encoded (regexp-match? #px"^[A-Za-z0-9+/]{59}=$" encoded))
  (error 'embed-update-trust-root "configured Ed25519 public root is missing or malformed"))
(define raw (base64-decode (string->bytes/utf-8 encoded)))
(define prefix (bytes #x30 #x2a #x30 #x05 #x06 #x03 #x2b #x65 #x70 #x03 #x21 #x00))
(unless (and (= (bytes-length raw) 44)
             (bytes=? (subbytes raw 0 12) prefix)
             (string=? encoded (bytes->string/utf-8 (base64-encode raw #""))))
  (error 'embed-update-trust-root "public root must be canonical Ed25519 SPKI DER"))
(void (decode-ed25519-public-key raw))
(call-with-output-file (car args) #:exists 'truncate/replace
  (lambda (out)
    (displayln "#lang racket/base" out)
    (displayln "(provide embedded-update-public-key-der embedded-update-key-id)" out)
    (write (list 'define 'embedded-update-public-key-der raw) out)
    (newline out)
    (displayln "(define embedded-update-key-id \"crucible-release-2026\")" out)))
