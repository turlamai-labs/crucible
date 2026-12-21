#lang racket/base

(require rackunit
         crucible/core/contracts
         crucible/diagnostics/doip/doip)

(module+ test
  (check-equal? (parse-doip-integer "0x0E10" 'ecu 0 #xFFFF) #x0E10)
  (check-equal? (parse-doip-integer "0E10" 'ecu 0 #xFFFF #:radix 16) #x0E10)
  (check-equal? (parse-doip-integer "13400" 'port 1 65535) 13400)
  (check-equal? (parse-doip-integer 13400 'port 1 65535) 13400)
  (for ([bad (in-list '(#f #t "" "0x" "oops" "1.5" "1e3" -1 0 65536))])
    (check-exn exn:crucible:validation?
               (lambda () (parse-doip-integer bad 'port 1 65535))))
  ;; Construction is lazy; no network access takes place in these cases.
  (define good (make-doip-uds-channel "127.0.0.1" 13400 #x0E00 #x0E10))
  (check-equal? (doip-uds-channel-ecu-address good) #x0E10)
  (for ([bad (in-list '(#f "" " " "localhost " "a b"))])
    (check-exn exn:crucible:validation?
               (lambda () (make-doip-uds-channel bad 13400 #x0E00 #x0E10))))
  (check-exn exn:crucible:validation?
             (lambda () (make-doip-uds-channel "localhost" 65536 #x0E00 #x0E10)))
  (check-exn exn:crucible:validation?
             (lambda () (make-doip-uds-channel "localhost" 13400 #x10000 #x0E10)))
  (check-exn exn:crucible:validation?
             (lambda () (make-doip-uds-channel "localhost" 13400 #x0E00 #x0E10
                                                #:reconnect-attempts -1)))
  (check-exn exn:crucible:validation?
             (lambda () (make-doip-uds-channel "localhost" 13400 #x0E00 #x0E10
                                                #:reconnect-delay-ms 1.5))))
