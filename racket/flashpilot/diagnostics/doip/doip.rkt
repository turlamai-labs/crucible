#lang racket/base

;; DoipFrame.cs + DoipClient.cs + SimulatedDoipServer.cs +
;; DoipUdsChannel.cs port: ISO 13400-2 frames, the TCP diagnostic client
;; (routing activation, alive-check answering), UDP vehicle discovery and
;; the simulated DoIP entity serving the shared UdsProcessor.

(require racket/contract
         racket/format
         racket/list
         racket/string
         racket/tcp
         racket/udp)

(require flashpilot/core/contracts
         flashpilot/diagnostics/channels/sim-uds-channel
         flashpilot/core/cancel
         flashpilot/diagnostics/flash/engine
         flashpilot/diagnostics/uds/protocol)

(provide
 (struct-out exn:fail:doip)
 (struct-out doip-frame)
 (struct-out doip-vehicle-identity)
 doip-port
 parse-doip-integer
 validate-doip-target!
 doip-frame->bytes
 doip-try-decode
 make-doip-frame-diagnostic-message
 make-doip-frame-routing-activation-request
 make-doip-frame-vehicle-identification-request
 doip-diagnostic-target
 doip-diagnostic-user-data
 (struct-out doip-client)
 make-doip-client
 doip-client-connect!
 doip-client-send-request!
 doip-client-receive-response!
 doip-client-discover
 doip-client-connected?
 doip-channel-disconnect!
 doip-channel-revive!
 doip-channel-transport
 doip-connection-error?
 doip-uds-channel-reconnect-count
 (struct-out simulated-doip-server)
 start-simulated-doip-server
 simulated-doip-server-processor
 simulated-doip-server-listen-port
 simulated-doip-server-dispose!
 doip-uds-channel-request
 doip-uds-channel-flash
 (struct-out doip-uds-channel)
 make-doip-uds-channel
 open-doip-channel!
)

(struct exn:fail:doip exn:fail () #:transparent)
(define (doip-error message) (raise (exn:fail:doip message (current-continuation-marks))))

;; ----------------------------------------------------------------------------
;; Frames (DoipFrame.cs). ISO 13400-2:2019: version 0x02, inverse 0xFD,
;; 8-byte header (version, inverse, type:u16, length:u32 big endian).
;; ----------------------------------------------------------------------------

(struct doip-frame (type payload) #:transparent)
(struct doip-vehicle-identity (vin logical-address ip-address) #:transparent)

(define doip-port 13400)
(define protocol-version #x02)
(define inverse-version #xFD)
(define header-length 8)

;; payload types
(define pt-generic-header-nack #x0000)
(define pt-vehicle-identification-request #x0001)
(define pt-vehicle-identification-response #x0004)
(define pt-routing-activation-request #x0005)
(define pt-routing-activation-response #x0006)
(define pt-alive-check-request #x0007)
(define pt-alive-check-response #x0008)
(define pt-diagnostic-message #x8001)
(define pt-diagnostic-positive-acknowledgement #x8002)
(define pt-diagnostic-negative-acknowledgement #x8003)

(define routing-accepted #x10)
(define routing-confirmed #x11)
(define routing-already-active #x12)

(define (u16-be v) (list (bitwise-and (arithmetic-shift v -8) #xFF) (bitwise-and v #xFF)))
(define (u32-be v)
  (list (bitwise-and (arithmetic-shift v -24) #xFF)
        (bitwise-and (arithmetic-shift v -16) #xFF)
        (bitwise-and (arithmetic-shift v -8) #xFF)
        (bitwise-and v #xFF)))
(define (bytes-u16-be data offset)
  (+ (* 256 (list-ref data offset)) (list-ref data (add1 offset))))
(define (bytes-u32-be data offset)
  (+ (* 16777216 (list-ref data offset))
     (* 65536 (list-ref data (add1 offset)))
     (* 256 (list-ref data (+ offset 2)))
     (list-ref data (+ offset 3))))

(define (doip-frame->bytes frame)
  (append (list protocol-version inverse-version)
          (u16-be (doip-frame-type frame))
          (u32-be (length (doip-frame-payload frame)))
          (doip-frame-payload frame)))

;; Attempts to decode one frame; returns (cons frame consumed) or #f when
;; more bytes are needed; raises on a malformed header.
(define (doip-try-decode available)
  (if (< (length available) header-length)
      #f
      (let ([version (list-ref available 0)]
            [inverse (list-ref available 1)])
        (unless (and (= version protocol-version) (= inverse inverse-version))
          (doip-error
           (format "Invalid DoIP header version ~a/~a."
                   (~r version #:base 16 #:min-width 2 #:pad-string "0")
                   (~r inverse #:base 16 #:min-width 2 #:pad-string "0"))))
        (let* ([type (bytes-u16-be available 2)]
               [length* (bytes-u32-be available 4)])
          (if (< (length available) (+ header-length length*))
              #f
              (cons (doip-frame type
                                (list-tail (take available (+ header-length length*)) header-length))
                    (+ header-length length*)))))))

(define (make-doip-frame-diagnostic-message source target user-data)
  (doip-frame pt-diagnostic-message (append (u16-be source) (u16-be target) user-data)))

(define (make-doip-frame-routing-activation-request source-address [activation-type #x00])
  (doip-frame pt-routing-activation-request
              (append (u16-be source-address) (list activation-type 0 0 0 0))))

(define (make-doip-frame-vehicle-identification-request)
  (doip-frame pt-vehicle-identification-request '()))

(define (doip-diagnostic-target frame)
  (if (and (= (doip-frame-type frame) pt-diagnostic-message)
           (>= (length (doip-frame-payload frame)) 4))
      (bytes-u16-be (doip-frame-payload frame) 2)
      #f))

(define (doip-diagnostic-user-data frame)
  (if (and (= (doip-frame-type frame) pt-diagnostic-message)
           (>= (length (doip-frame-payload frame)) 4))
      (list-tail (doip-frame-payload frame) 4)
      '()))

;; ----------------------------------------------------------------------------
;; TCP frame reader/writer with buffering (FrameReader)
;; ----------------------------------------------------------------------------

;; Read the next available TCP chunk while remaining responsive to
;; cooperative UDS cancellation. A DoIP peer may keep the TCP socket open
;; without sending a complete frame; a blocking port read would otherwise
;; prevent the flash engine from observing its cancel token.
;; A deadline covers the entire frame, not each TCP fragment. Keep the
;; default unbounded reader for the server and existing diagnostic path.
(define (check-frame-wait! cancel deadline)
  (when (cancel-token-cancelled? cancel)
    (raise (make-cancelled-error)))
  (when (and deadline (>= (current-inexact-monotonic-milliseconds) deadline))
    (doip-error "DoIP frame receive deadline expired.")))

(define (read-chunk! in cancel poll-seconds [deadline #f])
  (let loop ()
    (check-frame-wait! cancel deadline)
    (define wait-seconds
      (if deadline
          (min poll-seconds
               (/ (max 0 (- deadline (current-inexact-monotonic-milliseconds))) 1000.0))
          poll-seconds))
    (define ready
      (sync/timeout
       wait-seconds
       (handle-evt in (lambda (_) 'input))
       (handle-evt (cancel-evt cancel) (lambda (_) 'cancel))))
    (cond
      [(eq? ready 'cancel) (raise (make-cancelled-error))]
      [(eq? ready 'input)
       (define buffer (make-bytes 1024))
       (define n (read-bytes-avail! buffer in))
       (cond
         [(eof-object? n) (doip-error "DoIP connection closed by peer.")]
         [(and (exact-integer? n) (> n 0))
          (bytes->list (subbytes buffer 0 n))]
         [else (loop)])]
      [else (loop)])))

(define (make-frame-reader in)
  (define buffer-box (box #f)) ; pending bytes or #f
  (lambda (cancel [poll-seconds 0.02] [deadline #f])
    (let loop ()
      (check-frame-wait! cancel deadline)
      (define pending (unbox buffer-box))
      (define decode-input (or pending '()))
      (cond
        [(doip-try-decode decode-input)
         => (lambda (decoded)
              (define rest (list-tail decode-input (cdr decoded)))
              (set-box! buffer-box (and (not (null? rest)) rest))
              (car decoded))]
        [(> (length decode-input) (* 16 1024))
         (doip-error "DoIP receive buffer exhausted.")]
        [else
         (define chunk (read-chunk! in cancel poll-seconds deadline))
         (set-box! buffer-box (append decode-input chunk))
         (loop)]))))

(define (write-frame! out frame cancel)
  (display (list->bytes (doip-frame->bytes frame)) out)
  (flush-output out))

;; ----------------------------------------------------------------------------
;; DoipClient
;; ----------------------------------------------------------------------------

(struct doip-client (tester-address ecu-address
                     in-box out-box reader-box connected-box mutex))

(define (make-doip-client tester-address ecu-address)
  (doip-client tester-address ecu-address (box #f) (box #f) (box #f) (box #f) (make-semaphore 1)))

(define (with-client-mutex c proc)
  (semaphore-wait/enable-break (doip-client-mutex c))
  (dynamic-wind void proc (lambda () (semaphore-post (doip-client-mutex c)))))

;; Close acquired ports even when routing activation did not complete.
;; Caller holds the client mutex.
(define (close-client-ports! c)
  (define in (unbox (doip-client-in-box c)))
  (define out (unbox (doip-client-out-box c)))
  (when in
    (with-handlers ([exn:fail? void]) (close-input-port in)))
  (when out
    (with-handlers ([exn:fail? void]) (close-output-port out)))
  (set-box! (doip-client-in-box c) #f)
  (set-box! (doip-client-out-box c) #f)
  (set-box! (doip-client-reader-box c) #f)
  (set-box! (doip-client-connected-box c) #f))

;; Connects TCP, then performs the routing activation handshake.
(define (doip-client-connect! c host [port doip-port]
                              #:cancel [cancel #f]
                              #:activation-timeout-ms [activation-timeout-ms 5000])
  (unless (exact-positive-integer? activation-timeout-ms)
    (raise-argument-error 'doip-client-connect! "exact-positive-integer?" activation-timeout-ms))
  (check-frame-wait! cancel #f)
  (with-client-mutex
   c
   (lambda ()
     (unless (unbox (doip-client-connected-box c))
       (with-handlers ([exn? (lambda (e) (close-client-ports! c) (raise e))])
         (define-values (in out) (tcp-connect host port))
         (set-box! (doip-client-in-box c) in)
         (set-box! (doip-client-out-box c) out)
         (set-box! (doip-client-reader-box c) (make-frame-reader in))
         (write-frame! out (make-doip-frame-routing-activation-request
                            (doip-client-tester-address c)) cancel)
         ;; Start the response budget after the activation request is sent.
         ;; Timeout is a protocol failure, not a replayable link drop.
         (define deadline (+ (current-inexact-monotonic-milliseconds) activation-timeout-ms))
         (define response
           ((unbox (doip-client-reader-box c)) cancel 0.02 deadline))
         (unless (= (doip-frame-type response) pt-routing-activation-response)
           (doip-error
            (format "Unexpected routing activation response type ~a." (doip-frame-type response))))
         (unless (>= (length (doip-frame-payload response)) 5)
           (doip-error "Malformed routing activation response."))
         (define code (list-ref (doip-frame-payload response) 4))
         (unless (memq code (list routing-accepted routing-confirmed routing-already-active))
           (doip-error
            (format "Routing activation denied (code 0x~a)."
                    (~r code #:base 16 #:min-width 2 #:pad-string "0"))))
         (set-box! (doip-client-connected-box c) #t))))))

;; Disconnects and forgets the link, including partially opened clients.
(define (doip-client-disconnect! c)
  (with-client-mutex c (lambda () (close-client-ports! c))))

(define (doip-client-connected? c)
  (unbox (doip-client-connected-box c)))

;; Connection-class transport errors are the only ones the reconnect
;; policy may retry: the TCP link died or the peer refused it. UDS
;; negative responses, NACKs and protocol errors are never transport
;; errors — retrying those belongs to onFail, not to this layer.
(define (doip-connection-error? e)
  (or (exn:fail:network? e)
      (and (exn:fail? e)
           (regexp-match? #px"closed by peer|broken pipe|port closed|not currently enabled|Connection refused|Connection timed out|ETIMEDOUT|ECONNRESET|EPIPE|error reading from stream port|error writing to stream port|aborted by the software|win_err=10053|win_err=10054"
                          (exn-message e)))))

(define (doip-client-send-request! c request #:cancel [cancel #f])
  (unless (unbox (doip-client-connected-box c))
    (doip-error "DoIP client is not connected."))
  (write-frame! (unbox (doip-client-out-box c))
                (make-doip-frame-diagnostic-message
                 (doip-client-tester-address c) (doip-client-ecu-address c) request)
                cancel))

(define (doip-client-receive-response! c #:cancel [cancel #f] #:poll-seconds [poll-seconds 0.02])
  (unless (unbox (doip-client-connected-box c))
    (doip-error "DoIP client is not connected."))
  (define out (unbox (doip-client-out-box c)))
  (let loop ()
    (define frame ((unbox (doip-client-reader-box c)) cancel poll-seconds))
    (cond
      [(= (doip-frame-type frame) pt-diagnostic-message)
       (if (and (doip-diagnostic-target frame)
                (= (doip-diagnostic-target frame) (doip-client-tester-address c)))
           (doip-diagnostic-user-data frame)
           (loop))]
      [(= (doip-frame-type frame) pt-diagnostic-negative-acknowledgement)
       (doip-error
        (format "DoIP negative acknowledgement (code 0x~a)."
                (~r (if (> (length (doip-frame-payload frame)) 4)
                        (list-ref (doip-frame-payload frame) 4)
                        0)
                    #:base 16 #:min-width 2 #:pad-string "0")))]
      [(= (doip-frame-type frame) pt-alive-check-request)
       (write-frame! out (doip-frame pt-alive-check-response '(#x00 #x00)) cancel)
       (loop)]
      [(= (doip-frame-type frame) pt-generic-header-nack)
       (doip-error "DoIP generic header negative acknowledgement.")]
      [else (loop)])))


;; Bounded UDP receive: Racket's udp-receive! blocks indefinitely, so the
;; discovery window polls in a worker thread and reaps it on timeout.
(define (udp-receive-with-timeout sock buffer seconds)
  (define result-box (box #f))
  (define done (make-semaphore))
  (define worker
    (thread
     (lambda ()
       (with-handlers ([exn:fail? (lambda (_) (void))])
         (define-values (len hostname port*) (udp-receive! sock buffer))
         (set-box! result-box (list len hostname port*))
         (semaphore-post done)))))
  (sync/timeout seconds done)
  (kill-thread worker)
  (unbox result-box))

;; UDP vehicle discovery: loopback unicast first (simulators bind loopback
;; only), then LAN broadcast; every valid answer inside the window returns.
(define (doip-client-discover [window-ms 500] #:cancel [cancel #f])
  ;; Every leg is best-effort: a host without a broadcast route, no free
  ;; port or a blocked socket still yields an empty discovery result
  ;; instead of a hard error — hardened beyond the C# original, which let
  ;; the SocketException surface.
  (define sock
    (with-handlers ([exn:fail? (lambda (_) #f)])
      (define s (udp-open-socket))
      (udp-bind! s #f 0)
      s))
  (define request (list->bytes (doip-frame->bytes (make-doip-frame-vehicle-identification-request))))
  (when sock
    (with-handlers ([exn:fail? (lambda (_) (void))])
      (udp-send-to sock "127.0.0.1" doip-port request))
    (with-handlers ([exn:fail? (lambda (_) (void))])
      (udp-send-to sock "255.255.255.255" doip-port request)))

  (define identities '())
  (define deadline (+ (now-millis) window-ms))
  (define receive-buffer (make-bytes 2048))
  (let loop ()
    (when (and sock (< (now-millis) deadline))
      ;; udp-receive!* yields (len hostname port) here; the shared buffer
      ;; carries the datagram.
      (define-values (len hostname port*)
        (with-handlers ([exn:fail? (lambda (_) (values 0 #f 0))])
          (udp-receive!* sock receive-buffer)))
      (cond
        [(and len (> len 0))
         (define decoded
           (with-handlers ([exn:fail:doip? (lambda (_) #f)])
             (doip-try-decode (bytes->list (subbytes receive-buffer 0 len)))))
         (when (and decoded
                    (= (doip-frame-type (car decoded)) pt-vehicle-identification-response)
                    (>= (length (doip-frame-payload (car decoded))) 21))
           (define payload (doip-frame-payload (car decoded)))
           (define vin
             (string-trim (bytes->string/latin-1 (list->bytes (take payload 17))) #px"[\0 ]+"))
           (define logical (bytes-u16-be payload 17))
           (set! identities
                 (cons (doip-vehicle-identity vin logical hostname) identities)))
         (loop)]
        [else (loop)])))
  (udp-close sock)
  (reverse identities))

;; ----------------------------------------------------------------------------
;; SimulatedDoipServer: answers UDP discovery, accepts one routing
;; activation per connection, serves diagnostics through UdsProcessor.
;; ----------------------------------------------------------------------------

(struct simulated-doip-server (processor listener tcp-thread udp-thread udp-sock port-box))

(define (start-simulated-doip-server
         #:tester-address [tester-address #x0E00]
         #:ecu-address [ecu-address #x0E10]
         #:vin [vin "BPILSIMECU0000001"]
         #:enable-discovery [enable-discovery #t]
         #:ecu-options [ecu-options #f]
         #:close-on-reset? [close-on-reset? #f]
         #:refuse-seconds [refuse-seconds 0])
  ;; racket/tcp has no ephemeral-port query; probe a small range.
  (define-values (listener port*)
    (let probe ([attempt 0])
      (define candidate (+ 43400 (random 2000)))
      (with-handlers ([exn:fail:network? (lambda (_) (probe (add1 attempt)))])
        (values (tcp-listen candidate 16 #t) candidate))))
  (define udp-sock
    (and enable-discovery
         (let ([s (udp-open-socket)])
           (with-handlers ([exn:fail:network? (lambda (_) (udp-close s) #f)])
             (udp-bind! s "127.0.0.1" doip-port)
             s))))
  (define processor (make-uds-processor (or ecu-options (default-uds-ecu-options))))
  ;; Timestamp (now-millis) until which new connections are dropped
  ;; immediately after accept — models an ECU that is down while its boot
  ;; loader verifies images.
  (define refuse-until-box (box 0))

  (define (serve-client in out)
    (when (> (unbox refuse-until-box) (now-millis))
      (sleep 0.02)
      (close-input-port in)
      (close-output-port out)
      (error 'sim-doip "refusing connections"))
    (define reader (make-frame-reader in))
    ;; Routing activation: exactly one per connection (single tester sim).
    (define activation (reader #f))
    (unless (= (doip-frame-type activation) pt-routing-activation-request)
      (write-frame! out (doip-frame pt-generic-header-nack '(#x02)) #f)
      (error 'sim-doip "bad activation"))
    (define source (bytes-u16-be (doip-frame-payload activation) 0))
    (write-frame!
     out
     (doip-frame pt-routing-activation-response
                 (append (u16-be ecu-address) (u16-be source)
                         (list routing-accepted 0 0 0 0)))
     #f)
    (let loop ()
      (with-handlers ([exn:fail:doip? (lambda (_) (void))]
                      [exn:fail? (lambda (_) (void))])
        (define frame (reader #f))
        (cond
          [(and (= (doip-frame-type frame) pt-diagnostic-message)
                (>= (length (doip-frame-payload frame)) 4))
           (define target (bytes-u16-be (doip-frame-payload frame) 2))
           (if (not (= target ecu-address))
               (begin
                 (write-frame!
                  out
                  (doip-frame pt-diagnostic-negative-acknowledgement
                              (append (u16-be target) (u16-be source) '(#x02)))
                  #f)
                 (loop))
               (let* ([request (doip-diagnostic-user-data frame)]
                      [result (uds-processor-process! processor request)])
                 (when (and (>= (uds-server-response-delay-ms result) 0)
                            (not (null? (uds-server-response-response result))))
                   (when (> (uds-server-response-delay-ms result) 0)
                     (sleep (/ (uds-server-response-delay-ms result) 1000.0)))
                   (write-frame!
                    out
                    (make-doip-frame-diagnostic-message ecu-address source
                                                        (uds-server-response-response result))
                    #f))
                 ;; A resetting ECU takes its TCP link down with it and is
                 ;; unreachable while its boot loader verifies images.
                 (when (and close-on-reset?
                            (not (null? request))
                            (= (car request) #x11))
                   (set-box! refuse-until-box (+ (now-millis)
                                                 (* 1000 (max 0 refuse-seconds))))
                   (sleep 0.05)
                   (close-input-port in)
                   (close-output-port out)
                   (error 'sim-doip "link closed on reset"))
                 (loop)))]
          [(= (doip-frame-type frame) pt-alive-check-request)
           (write-frame! out (doip-frame pt-alive-check-response '(#x00 #x00)) #f)
           (loop)]
          [else (loop)]))))

  (define tcp-thread*
    (thread
     (lambda ()
       (let loop ()
         (with-handlers ([exn:fail? (lambda (_) (void))])
           (define-values (in out) (tcp-accept listener))
           (thread (lambda ()
                     (with-handlers ([exn:fail? (lambda (_) (void))])
                       (serve-client in out)
                       (close-input-port in)
                       (close-output-port out))))
           (loop))))))
  (define udp-thread*
    (and udp-sock
         (thread
          (lambda ()
            (define buffer (make-bytes 2048))
            (let loop ()
              (define received (udp-receive-with-timeout udp-sock buffer 3600))
              (when received
                (let* ([len (first received)]
                       [hostname (second received)]
                       [port*2 (third received)])
                  (when (and len (> len 0))
                    (define decoded
                      (with-handlers ([exn:fail:doip? (lambda (_) #f)])
                        (doip-try-decode (bytes->list (subbytes buffer 0 len)))))
                    (when (and decoded (= (doip-frame-type (car decoded)) pt-vehicle-identification-request))
                      (define payload
                        (append
                         (take (append (bytes->list (string->bytes/latin-1 vin)) (make-list 17 0)) 17)
                         (u16-be ecu-address)
                         (make-list 13 0))) ; EID/GID/reserved/sync stay zero
                      (with-handlers ([exn:fail:network? (lambda (_) (void))])
                        (udp-send-to udp-sock hostname port*2
                                     (list->bytes (doip-frame->bytes (doip-frame pt-vehicle-identification-response payload))))))))
                (loop)))))))
  (simulated-doip-server processor listener tcp-thread* udp-thread* udp-sock (box port*)))

(define (simulated-doip-server-listen-port server)
  (unbox (simulated-doip-server-port-box server)))

(define (simulated-doip-server-dispose! server)
  (tcp-close (simulated-doip-server-listener server))
  (when (simulated-doip-server-udp-sock server)
    (udp-close (simulated-doip-server-udp-sock server)))
  (kill-thread (simulated-doip-server-tcp-thread server))
  (when (simulated-doip-server-udp-thread server)
    (kill-thread (simulated-doip-server-udp-thread server))))

;; ----------------------------------------------------------------------------
;; DoIP UDS channel: connect + activate once, then UDS over diagnostic
;; messages. The same flash engine drives this channel unchanged.
;; ----------------------------------------------------------------------------

(struct doip-uds-channel
  (host port tester-address ecu-address security-level key-deriver-name max-block-payload
        client-box mutex reconnect-attempts reconnect-delay-ms reconnect-count-box))

;; reconnect-attempts 0 (the default) keeps the historical behavior: a
;; dropped link surfaces as an error. N > 0 retries the request on a
;; freshly re-established connection N times, sleeping reconnect-delay-ms
;; between rounds — the ECU must not be hammered mid-reboot.
;; Parse explicitly supplied configuration; a malformed value is never
;; replaced with a default. Bare strings use the caller's documented radix.
(define (parse-doip-integer value label minimum maximum #:radix [radix 10])
  (define n
    (cond
      [(exact-integer? value) value]
      [(and (string? value) (regexp-match? #px"^0[xX][0-9a-fA-F]+$" value))
       (string->number (substring value 2) 16)]
      [(and (string? value)
            (regexp-match? (if (= radix 16) #px"^[0-9a-fA-F]+$" #px"^[0-9]+$") value))
       (string->number value radix)]
      [else #f]))
  (unless (and (exact-integer? n) (<= minimum n maximum))
    (raise-validation (format "DoIP ~a must be an integer in [~a, ~a]." label minimum maximum)))
  n)

;; Shared constructor boundary: validate without creating a network link.
(define (validate-doip-target! host port tester-address ecu-address reconnect-attempts reconnect-delay-ms)
  (unless (and (string? host)
               (not (string-blank? host))
               (not (regexp-match? #px"[[:space:]]" host)))
    (raise-validation "DoIP host must be a nonempty hostname or IP address without whitespace."))
  (for ([entry (in-list (list (list port "port" 1 65535)
                             (list tester-address "tester" 0 #xFFFF)
                             (list ecu-address "ecu" 0 #xFFFF)
                             (list reconnect-attempts "reconnect attempts" 0 #x7FFFFFFF)
                             (list reconnect-delay-ms "reconnect delay ms" 0 #x7FFFFFFF)))])
    (unless (and (exact-integer? (car entry))
                 (<= (caddr entry) (car entry) (cadddr entry)))
      (raise-validation (format "DoIP ~a must be an integer in [~a, ~a]."
                                (cadr entry) (caddr entry) (cadddr entry)))))
  (void))

(define (make-doip-uds-channel host port tester-address ecu-address
                               #:security-level [security-level #f]
                               #:key-deriver-name [key-deriver-name "xor0x5a"]
                               #:max-block-payload [max-block-payload 1024]
                               #:reconnect-attempts [reconnect-attempts 0]
                               #:reconnect-delay-ms [reconnect-delay-ms 1000])
  (validate-doip-target! host port tester-address ecu-address reconnect-attempts reconnect-delay-ms)
  (doip-uds-channel host port tester-address ecu-address security-level key-deriver-name
                    max-block-payload (box #f) (make-semaphore 1)
                    reconnect-attempts reconnect-delay-ms (box 0)))

(define (doip-uds-channel-reconnect-count c)
  (unbox (doip-uds-channel-reconnect-count-box c)))

;; Drops the current link and clears the client box so the next
;; open-doip-channel! performs a fresh TCP connect + routing activation.
(define (doip-channel-disconnect! c)
  (define client (unbox (doip-uds-channel-client-box c)))
  (when client
    (doip-client-disconnect! client))
  (with-channel-mutex
   (doip-uds-channel-mutex c)
   (lambda () (set-box! (doip-uds-channel-client-box c) #f))))

;; Revive callback for long-running workflows (the post-reset gate): on a
;; connection-class error, drops the dead link, re-establishes TCP plus
;; routing activation and reports #t so the caller may retry its read.
;; Non-connection errors return #f untouched.
(define (doip-channel-revive! c e)
  ;; Bounded by the channel's reconnect-attempts/delay: the caller (the
  ;; gate poll) re-checks its own deadline between rounds. With
  ;; reconnect-attempts 0 there is no reconnect policy and the error
  ;; surfaces untouched. Connection-class failures during a revive round
  ;; (ECU still inside its reboot window) feed the loop; anything else
  ;; raises.
  (and (doip-connection-error? e)
       (not (zero? (doip-uds-channel-reconnect-attempts c)))
       (let retry ([round 1])
         (set-box! (doip-uds-channel-reconnect-count-box c)
                   (add1 (unbox (doip-uds-channel-reconnect-count-box c))))
         (doip-channel-disconnect! c)
         (define delay-ms (doip-uds-channel-reconnect-delay-ms c))
         (when (> delay-ms 0)
           (sleep (/ delay-ms 1000.0)))
         (define attempts (doip-uds-channel-reconnect-attempts c))
         (with-handlers
             ([exn:fail?
               (lambda (err)
                 (cond
                   [(and (< round attempts) (doip-connection-error? err))
                    (retry (add1 round))]
                   [else (raise err)]))])
           (open-doip-channel! c)
           #t))))

;; A connection attempt and a UDS operation have different retry
;; boundaries. Once proc starts, bytes may have reached the ECU even if
;; the local write/flush failed. Only explicitly replay-safe reads may
;; repeat that operation; all programming traffic fails closed.
;; The optional callbacks are internal fault-injection seams.
(define (with-doip-client c proc
                          #:replay-safe? [replay-safe? #f]
                          #:open [open! open-doip-channel!]
                          #:disconnect [disconnect! doip-channel-disconnect!])
  (define attempts (doip-uds-channel-reconnect-attempts c))
  (define delay-ms (doip-uds-channel-reconnect-delay-ms c))
  (let loop ([round 0])
    (define started? #f)
    (with-handlers
        ([exn:fail?
          (lambda (e)
            (cond
              [(doip-connection-error? e)
               (disconnect! c)
               (if (and (< round attempts) (or (not started?) replay-safe?))
                   (begin
                     (set-box! (doip-uds-channel-reconnect-count-box c)
                               (add1 (unbox (doip-uds-channel-reconnect-count-box c))))
                     (when (> delay-ms 0) (sleep (/ delay-ms 1000.0)))
                     (loop (add1 round)))
                   (if (and started? (not replay-safe?))
                       (doip-error
                        (format "DoIP request outcome unknown; automatic replay refused: ~a" (exn-message e)))
                       (raise e)))]
              [else (raise e)]))])
      (open! c)
      (define client (unbox (doip-uds-channel-client-box c)))
      (set! started? #t)
      (proc client))))

;; Narrow allowlist: read-only, well-formed ReadDataByIdentifier.
;; No OEM routine, reset, security access or transfer is replay-safe.
(define (doip-replay-safe-request? request)
  (and (list? request)
       (>= (length request) 3)
       (= (car request) #x22)
       (odd? (length request))
       (andmap byte? request)))

(define (hex-up* n width)
  (string-upcase (~r n #:base 16 #:min-width width #:pad-string "0")))

(define (with-channel-mutex sema proc)
  (semaphore-wait/enable-break sema)
  (dynamic-wind void proc (lambda () (semaphore-post sema))))

(define (open-doip-channel! c)
  (with-channel-mutex
   (doip-uds-channel-mutex c)
   (lambda ()
     (unless (unbox (doip-uds-channel-client-box c))
       (define client (make-doip-client (doip-uds-channel-tester-address c)
                                        (doip-uds-channel-ecu-address c)))
       (doip-client-connect! client (doip-uds-channel-host c) (doip-uds-channel-port c))
       (set-box! (doip-uds-channel-client-box c) client)))))

;; Transport label for evidence/reports.
(define (doip-channel-transport c)
  (format "doip ~a:~a" (doip-uds-channel-host c) (doip-uds-channel-port c)))

(define (doip-uds-channel-request c request p2-ms p2-star-ms)
  (define hex (bytes->hex request))
  (with-handlers ([exn:fail:uds?
                   (lambda (e)
                     (uds-request-result #f #f hex #f
                                         (and (exn:fail:uds-nrc e) (nrc-name (exn:fail:uds-nrc e)))
                                         (exn-message e)))]
                  [exn:fail:doip?
                   (lambda (e)
                     (uds-request-result #f #f hex #f #f (exn-message e)))]
                  [doip-connection-error?
                   (lambda (e)
                     (uds-request-result #f #f hex #f #f (exn-message e)))])
    (define response
      (with-doip-client
       c
       (lambda (client)
         (uds-send (make-uds-client
                    (lambda (req cancel) (doip-client-send-request! client req #:cancel cancel))
                    (lambda (cancel poll) (doip-client-receive-response! client #:cancel cancel #:poll-seconds poll)))
                   request
                   #:timing (uds-timing p2-ms p2-star-ms)))
       #:replay-safe? (doip-replay-safe-request? request)))
    (if (uds-response-positive response)
        (uds-request-result #t #t hex (bytes->hex (uds-response-payload response)) #f #f)
        (uds-request-result #t #f hex #f (nrc-name (uds-response-nrc response)) #f))))

(define (doip-uds-channel-flash c spec #:on-step [on-step #f])
  (with-handlers ([exn:fail:flash? (lambda (e) (exn:fail:flash-execution e))]
                  [exn:fail:doip?
                   (lambda (e)
                     (uds-flash-result #f 0 0 0 '() (exn-message e)))]
                  [doip-connection-error?
                   (lambda (e)
                     (uds-flash-result #f 0 0 0 '() (exn-message e)))])
    ;; Retry connection setup only, never a programming send once it
    ;; starts: delivery may be ambiguous even if write/flush raises.
    ;; The receive side never auto-retries — a fresh link has
    ;; no pending response, so a blind re-read would hang; instead the
    ;; engine's post-reset gate revives the link through the revive
    ;; callback below and keeps polling within its own deadline.
    (define uds
      (make-uds-client
       (lambda (req cancel)
         (with-doip-client
          c
          (lambda (client) (doip-client-send-request! client req #:cancel cancel))))
       (lambda (cancel poll)
         (define client (unbox (doip-uds-channel-client-box c)))
         (doip-client-receive-response! client #:cancel cancel #:poll-seconds poll))))
    (flash-execute (make-flash-engine uds (make-key-derivers)
                                    #:revive-link
                                    (lambda (e) (doip-channel-revive! c e))
                                    #:revive-context
                                    (lambda ()
                                      (define client
                                        (unbox (doip-uds-channel-client-box c)))
                                      (make-uds-client
                                       (lambda (req cancel)
                                         (doip-client-send-request! client req #:cancel cancel))
                                       (lambda (cancel poll)
                                         (doip-client-receive-response! client #:cancel cancel)))))
                   spec #:on-step on-step)))

(define (setting-address settings key)
  (define v (hash-ref settings key #f))
  (cond
    [(exact-integer? v) v]
    [(and (real? v) (integer? v)) (inexact->exact v)]
    [(string? v)
     (define m (regexp-match #rx"^0x([0-9a-fA-F]+)$" v))
     (and m (string->number (second m) 16))]
    [else #f]))

(module+ test
  (require rackunit)
  (define (test-channel)
    (make-doip-uds-channel "127.0.0.1" 13400 #x0E00 #x0E10
                           #:reconnect-attempts 2 #:reconnect-delay-ms 0))
  (define (fake-drop) (doip-error "DoIP connection closed by peer."))
  (define (fake-open c)
    (set-box! (doip-uds-channel-client-box c) 'fake-client))
  (define (fake-close c)
    (set-box! (doip-uds-channel-client-box c) #f))
  (test-case "ambiguous programming send never replays"
    (define c (test-channel))
    (define sends 0)
    (check-exn #rx"outcome unknown"
               (lambda ()
                 (with-doip-client c
                   (lambda (_) (set! sends (add1 sends)) (fake-drop))
                   #:open fake-open #:disconnect fake-close)))
    (check-equal? sends 1)
    (check-equal? (doip-uds-channel-reconnect-count c) 0)
    (check-false (unbox (doip-uds-channel-client-box c))))
  (test-case "connection setup can retry before the request begins"
    (define c (test-channel))
    (define opens 0)
    (define sends 0)
    (check-equal?
     (with-doip-client c
       (lambda (_) (set! sends (add1 sends)) 'ok)
       #:open (lambda (channel)
                (set! opens (add1 opens))
                (if (= opens 1) (fake-drop) (fake-open channel)))
       #:disconnect fake-close)
     'ok)
    (check-equal? opens 2)
    (check-equal? sends 1))
  (test-case "read-only retry is bounded"
    (define c (test-channel))
    (define reads 0)
    (check-exn #rx"closed by peer"
               (lambda ()
                 (with-doip-client c
                   (lambda (_) (set! reads (add1 reads)) (fake-drop))
                   #:replay-safe? #t #:open fake-open #:disconnect fake-close)))
    (check-equal? reads 3)
    (check-equal? (doip-uds-channel-reconnect-count c) 2))
  (test-case "only well-formed DID reads are replay-safe"
    (check-true (doip-replay-safe-request? '(#x22 #xFD #x00)))
    (for ([req (in-list '((#x22) (#x22 #xFD) (#x31 1 #xFF 0)
                          (#x34 0) (#x36 1 0) (#x11 1) (#x27 1)))])
      (check-false (doip-replay-safe-request? req))))
  (test-case "routing activation frame deadline applies to empty and partial reads"
    (for ([prefix (in-list (list #"" (bytes #x02 #xFD #x00 #x06)))])
      (define-values (in out) (make-pipe))
      (define reader (make-frame-reader in))
      (define result (box 'pending))
      (write-bytes prefix out)
      (flush-output out)
      (define worker
        (thread
         (lambda ()
           (with-handlers ([exn:fail:doip?
                            (lambda (e) (set-box! result (exn-message e)))])
             (reader #f 0.02 (+ (current-inexact-monotonic-milliseconds) 50))
             (set-box! result 'unexpected-frame)))))
      (dynamic-wind
        void
        (lambda ()
          (check-not-false (sync/timeout 2 worker))
          (check-equal? (unbox result) "DoIP frame receive deadline expired."))
        (lambda ()
          (unless (thread-dead? worker) (kill-thread worker))
          (close-output-port out)
          (close-input-port in)))))
  (test-case "complete activation frame still succeeds inside its deadline"
    (define expected (doip-frame pt-routing-activation-response '(0 0 0 0 #x10)))
    (define reader (make-frame-reader (open-input-bytes (list->bytes (doip-frame->bytes expected)))))
    (check-equal? (reader #f 0.02 (+ (current-inexact-monotonic-milliseconds) 2000)) expected))
  (test-case "pre-cancelled connect fails before opening TCP"
    (define c (make-doip-client #x0E00 #x0E10))
    (define token (make-cancel-token))
    (cancel-token! token)
    (check-exn exn:flashpilot:cancelled?
               (lambda () (doip-client-connect! c "127.0.0.1" #:cancel token)))
    (check-false (doip-client-connected? c)))
  (test-case "frame reader cooperatively cancels while a TCP frame is incomplete"
    (define-values (in out) (make-pipe))
    (define frame-bytes (list->bytes (doip-frame->bytes (doip-frame #x0001 '()))))
    ;; Leave a valid but incomplete header in the stream so the reader has
    ;; already consumed data when cancellation arrives.
    (write-bytes (subbytes frame-bytes 0 4) out)
    (flush-output out)
    (define reader (make-frame-reader in))
    (define cancel (make-cancel-token))
    (define result (box 'pending))
    (define finished (make-semaphore 0))
    (define worker
      (thread
       (lambda ()
         (with-handlers ([exn:flashpilot:cancelled?
                          (lambda (_) (set-box! result 'cancelled))]
                         [exn:fail?
                          (lambda (e) (set-box! result (exn-message e)))])
           (reader cancel 0.01)
           (set-box! result 'unexpected-frame))
         (semaphore-post finished))))
    (dynamic-wind
      (lambda () (void))
      (lambda ()
        (sleep 0.05)
        (cancel-token! cancel)
        (check-not-false (sync/timeout 1 finished)
                         "cancel must wake a pending DoIP frame read")
        (check-equal? (unbox result) 'cancelled))
      (lambda ()
        (cancel-token! cancel)
        (close-output-port out)
        (close-input-port in)
        (unless (sync/timeout 0 finished) (kill-thread worker)))))
  (test-case "disconnect closes ports even before activation succeeds"
    (define c (make-doip-client #x0E00 #x0E10))
    (define in (open-input-bytes #""))
    (define out (open-output-bytes))
    (set-box! (doip-client-in-box c) in)
    (set-box! (doip-client-out-box c) out)
    (doip-client-disconnect! c)
    (check-true (port-closed? in))
    (check-true (port-closed? out))
    (check-false (doip-client-connected? c))))
