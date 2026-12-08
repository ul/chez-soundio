;; Recovery tests on libsoundio's dummy backend, no sound card needed.
;; Run from a directory containing libbridge.so:
;;   scheme --libdirs chez-soundio --script chez-soundio/test.ss
;; Set SOUNDIO_TEST_BACKEND=default to run them on the real default device
;; (the stream plays silence).
(import (chezscheme) (soundio))

(define failures 0)

(define (check name ok?)
  (printf "~a ~a~%" (if ok? "ok  " "FAIL") name)
  (unless ok? (set! failures (+ failures 1))))

(define (wait-until ok? seconds)
  (let loop ([left (exact (ceiling (* seconds 100)))])
    (cond
     [(ok?) #t]
     [(<= left 0) #f]
     [else (usleep 0 10000) (loop (- left 1))])))

(define (string-contains? s sub)
  (let ([n (string-length s)] [k (string-length sub)])
    (let loop ([i 0])
      (and (<= (+ i k) n)
           (or (string=? (substring s i (+ i k)) sub)
               (loop (+ i 1)))))))

(define lock (make-mutex))
(define messages '())
(define (notify message)
  (with-mutex lock (set! messages (cons message messages))))
(define (said? sub)
  (with-mutex lock (exists (lambda (m) (string-contains? m sub)) messages)))
(define (forget!)
  (with-mutex lock (set! messages '())))

(define last-time -1.0)
(define went-back? #f)
(define channels-seen 0)
(define explode? #f)
(define (write-callback time channel)
  (when explode? (set! explode? #f) (error 'write-callback "boom"))
  (when (< time last-time) (set! went-back? #t))
  (set! last-time time)
  (set! channels-seen (max channels-seen (+ channel 1)))
  0.0)

(define (clock-advances-past? t)
  (wait-until (lambda () (> last-time (+ t 0.1))) 3.0))

;; The dummy device has 1 s latency, which raises the effective timeout to 4 s.
(out-stream-stall-timeout 0.2)

(define out
  (parameterize ([out-stream-backend
                  (if (equal? (getenv "SOUNDIO_TEST_BACKEND") "default") #f 'dummy)])
    (open-default-out-stream write-callback notify)))

(start-out-stream out)
(check "clock runs" (clock-advances-past? 0.0))
(check "write-callback gets every channel" (= channels-seen (channel-count out)))

(start-out-stream out)
(check "second start is harmless" (clock-advances-past? last-time))

(let ([t last-time])
  (simulate-out-stream-failure out 'error)
  (check "stream error is reported" (wait-until (lambda () (said? "stream error")) 3.0))
  (check "stream reopens after error" (wait-until (lambda () (said? "audio resumed")) 3.0))
  (check "clock continues after error" (clock-advances-past? t)))

(forget!)
(let ([t last-time])
  (simulate-out-stream-failure out 'stall)
  (check "stall is reported" (wait-until (lambda () (said? "stopped taking audio")) 8.0))
  (check "stream reopens after stall" (wait-until (lambda () (said? "audio resumed")) 3.0))
  (check "clock continues after stall" (clock-advances-past? t)))

(check "sample rate kept across reopen" (not (said? "sample rate changed")))

(forget!)
(stop-out-stream out)
(let ([t last-time])
  (usleep 0 300000)
  (check "stopped stream is not reported as stalled" (not (said? "stopped taking audio")))
  (check "clock is still while stopped" (< (- last-time t) 0.1))
  (start-out-stream out)
  (check "clock continues after stop and start" (clock-advances-past? last-time)))

(check "time never goes back" (not went-back?))

;; A raising write-callback kills the writer mid-buffer; that buffer is
;; discarded and rendered again, so time may repeat after this point.
(forget!)
(set! explode? #t)
(check "writer death is reported" (wait-until (lambda () (said? "writer stopped")) 3.0))
(start-out-stream out)
(check "start after writer death restarts it" (clock-advances-past? last-time))
(check "underflows are readable" (fixnum? (out-stream-underflows out)))

(teardown-out-stream out)
(check "teardown" #t)

(exit (if (zero? failures) 0 1))
