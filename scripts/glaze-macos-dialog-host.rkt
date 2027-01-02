#lang racket/base
;; Test-only AppKit bootstrap for the standalone macOS adapter harness.
;; Mirror the Glaze webview's regular application activation policy.
;; This does not exercise a packaged GUI or change the product adapter.
(require ffi/unsafe ffi/unsafe/objc racket/runtime-path)
(define-runtime-path harness "glaze-dialog-smoke.rkt")
(unless (eq? (system-type 'os) 'macosx)
  (error 'macos-dialog-host "macOS only"))
(define appkit (ffi-lib "/System/Library/Frameworks/AppKit.framework/AppKit"))
(import-class NSApplication)
(define app (tell NSApplication sharedApplication))
(define activated? (tell #:type _bool app setActivationPolicy: #:type _int 0))
(unless activated?
  (error 'macos-dialog-host "AppKit refused regular activation policy"))
(tellv app finishLaunching)
(if (tell app respondsToSelector: #:type _SEL (selector activate))
    (tellv app activate)
    (tellv app activateIgnoringOtherApps: #:type _bool #t))
(printf "dialog-host: regular activation policy ~a\n" (tell #:type _int app activationPolicy))
(flush-output)
(dynamic-require harness #f)
