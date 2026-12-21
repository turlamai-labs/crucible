#lang racket/base
;; Development builds deliberately have no official trust root.
;; Release CI replaces this module before compilation with the separately
;; configured, validated public SPKI DER bytes. Runtime flags, environment
;; and release metadata cannot replace the compiled trust root.
(provide embedded-update-public-key-der embedded-update-key-id)
(define embedded-update-public-key-der #f)
(define embedded-update-key-id "crucible-release-2026")
