(library (soundio (1))
  (export open-default-out-stream
          start-out-stream
          stop-out-stream
          teardown-out-stream
          sample-rate
          channel-count
          out-stream-underflows
          out-stream-backend
          out-stream-stall-timeout
          simulate-out-stream-failure
          usleep)
  (import (chezscheme))
  (include "soundio-ffi.ss")
  ;; <high-level-wrapper>
  ;; <build-bridge>
  ;; <bridge-paths>
  (define bridge-source-filename "bridge.c")
  (define bridge-library-filename "libbridge.so")
  (define scheme-headers-path (format "/usr/local/lib/csv9.5.5.5/~a" (machine-type)))
  ;; </bridge-paths>

  (define init-bridge
    (begin
      (unless (file-exists? bridge-library-filename)
        ;; <build-bridge>
        (case (machine-type)
          [(i3nt ti3nt a6nt ta6nt)
           (begin
             (error "init-bridge"
                    "don't know how to build for Windows, look at the source for template to adjust")
             (system (format "cl -c -DWIN32 ~a"
                             bridge-source-filename))
             (system (format "link -dll -out:~a ~a.obj"
                             bridge-library-filename
                             bridge-source-filename)))]
          [(i3osx ti3osx a6osx ta6osx tarm64osx)
           (system (format "cc -O3 -dynamiclib -Wl,-undefined -Wl,dynamic_lookup -I~a -lsoundio -o ~a ~a"
                           scheme-headers-path
                           bridge-library-filename
                           bridge-source-filename))]
          [(i3le ti3le a6le ta6le)
           (system (format "cc -O3 -fPIC -shared -Wl,-undefined -Wl,dynamic_lookup -I~a -lsoundio -o ~a ~a"
                           scheme-headers-path
                           bridge-library-filename
                           bridge-source-filename))]
          [else (error "init-bridge"
                       "don't know how to build bridge shared library on this machine-type"
                       (machine-type))])
        ;; </build-bridge>

        )
      (load-shared-object bridge-library-filename)))
  ;; </build-bridge>

  ;; <bridge-ffi>
  (define-foreign-procedure
    [bridge_soundio_attach ((* SoundIo)) void]
    [bridge_soundio_error ((* SoundIo)) int]
    [bridge_outstream_attach ((* SoundIoOutStream)) int]
    [bridge_outstream_set_ring_buffer ((* SoundIoOutStream) (* SoundIoRingBuffer)) void]
    [bridge_outstream_error ((* SoundIoOutStream)) int]
    [bridge_outstream_underflows ((* SoundIoOutStream)) int]
    [bridge_outstream_simulate_error ((* SoundIoOutStream) int) void]
    [usleep (long #|seconds|# long #|microseconds|#) void])
  
  (define-syntax define-blocking-procedure
    (syntax-rules ()
      [(_ [name c-name args result] ...)
       (begin
         (define name (foreign-procedure __collect_safe c-name args result))
         ...)]))
  
  (define-blocking-procedure
    [soundio_connect* "soundio_connect" ((* SoundIo)) int]
    [soundio_connect_backend* "soundio_connect_backend" ((* SoundIo) SoundIoBackend) int]
    [soundio_flush_events* "soundio_flush_events" ((* SoundIo)) void]
    [soundio_destroy* "soundio_destroy" ((* SoundIo)) void]
    [soundio_outstream_open* "soundio_outstream_open" ((* SoundIoOutStream)) int]
    [soundio_outstream_start* "soundio_outstream_start" ((* SoundIoOutStream)) int]
    [soundio_outstream_pause* "soundio_outstream_pause" ((* SoundIoOutStream) boolean) int]
    [bridge_outstream_destroy "bridge_outstream_destroy" ((* SoundIoOutStream)) void])
  ;; </bridge-ffi>

  ;; <sound-out-record>
  (define-record-type sound-out
    (fields (mutable stream)         ; SoundIoOutStream, #f while reopening
            (mutable ring-buffer)
            (mutable write-callback)
            (mutable write-thread)   ; token of the running writer or #f
            (mutable started?)       ; soundio_outstream_start was called
            (mutable sample-rate)    ; of the current (or last) stream
            channel-count            ; channels write-callback is asked for
            (mutable clock-base)     ; seconds rendered by previous streams
            (mutable clock-frames)   ; frames rendered by the current stream
            notify                   ; (lambda (message)) for stream trouble
            backend                  ; libsoundio backend id, 0 is default
            mutex))
  ;; </sound-out-record>

  ;; <wrapper-helpers>
  (define sample-bytes (ftype-sizeof float))
  (define polling-microseconds 1000)
  (define soundio-error-streaming 8)
  
  (define (check-error who err)
    (unless (zero? err)
      (error who (soundio_strerror err))))
  
  (define (char*->string p)
    (let ([address (ftype-pointer-address p)])
      (let loop ([i 0] [bytes '()])
        (let ([b (foreign-ref 'unsigned-8 address i)])
          (if (fx= b 0)
              (utf8->string (u8-list->bytevector (reverse bytes)))
              (loop (fx+ i 1) (cons b bytes)))))))
  
  (define (device-name out-stream)
    (char*->string
     (ftype-ref SoundIoDevice (name) (ftype-ref SoundIoOutStream (device) out-stream))))
  
  (define (condition->string c)
    (call-with-string-output-port
     (lambda (port) (display-condition c port))))
  
  (define (default-notify message)
    (let ([port (console-error-port)])
      (fprintf port "soundio: ~a~%" message)
      (flush-output-port port)))
  ;; </wrapper-helpers>

  ;; <wrapper-parameters>
  (define backends
    '((#f . 0) (jack . 1) (pulseaudio . 2) (alsa . 3)
      (coreaudio . 4) (wasapi . 5) (dummy . 6)))
  
  (define out-stream-backend
    (make-parameter
     #f
     (lambda (backend)
       (unless (assq backend backends)
         (error 'out-stream-backend "unknown backend" backend))
       backend)))
  
  (define out-stream-stall-timeout
    (make-parameter
     2.0
     (lambda (seconds)
       (unless (and (real? seconds) (positive? seconds))
         (error 'out-stream-stall-timeout "expected positive number of seconds" seconds))
       seconds)))
  ;; </wrapper-parameters>

  ;; <open-stream>
  (define (open-stream backend sample-rate)
    (let ([sio (soundio_create)])
      (when (ftype-pointer-null? sio)
        (error "soundio_create" "out of memory"))
      (guard (e [else (soundio_destroy* sio) (raise e)])
        (bridge_soundio_attach sio)
        (check-error "soundio_connect"
                     (if (fx= backend 0)
                         (soundio_connect* sio)
                         (soundio_connect_backend* sio backend)))
        (soundio_flush_events* sio)
        (check-error "soundio_flush_events" (bridge_soundio_error sio))
        (let ([idx (soundio_default_output_device_index sio)])
          (when (< idx 0)
            (error "soundio_default_output_device_index" "no output device found"))
          (let ([device (soundio_get_output_device sio idx)])
            (when (ftype-pointer-null? device)
              (error "soundio_get_output_device" "out of memory"))
            (guard (e [else (soundio_device_unref device) (raise e)])
              (let ([out-stream (soundio_outstream_create device)])
                (when (ftype-pointer-null? out-stream)
                  (error "soundio_outstream_create" "out of memory"))
                (guard (e [else (bridge_outstream_destroy out-stream) (raise e)])
                  (check-error "bridge_outstream_attach" (bridge_outstream_attach out-stream))
                  (when sample-rate
                    (ftype-set! SoundIoOutStream (sample_rate) out-stream
                                (soundio_device_nearest_sample_rate device sample-rate)))
                  (check-error "soundio_outstream_open" (soundio_outstream_open* out-stream))
                  (check-error "soundio_outstream_open"
                               (ftype-ref SoundIoOutStream (layout_error) out-stream))
                  (let* ([channel-count (ftype-ref SoundIoOutStream (layout channel_count) out-stream)]
                         [rate (ftype-ref SoundIoOutStream (sample_rate) out-stream)]
                         [latency (ftype-ref SoundIoOutStream (software_latency) out-stream)]
                         [buffer-size (exact (ceiling (* latency rate)))] ; in frames
                         [ring-buffer (soundio_ring_buffer_create
                                       sio (* buffer-size channel-count sample-bytes))])
                    (when (ftype-pointer-null? ring-buffer)
                      (error "soundio_ring_buffer_create" "out of memory"))
                    (bridge_outstream_set_ring_buffer out-stream ring-buffer)
                    (values out-stream ring-buffer))))))))))
  ;; </open-stream>

  ;; <close-stream>
  (define (close-stream out-stream ring-buffer)
    (let* ([device (ftype-ref SoundIoOutStream (device) out-stream)]
           [sio (ftype-ref SoundIoDevice (soundio) device)])
      (bridge_outstream_destroy out-stream)
      (soundio_ring_buffer_destroy ring-buffer)
      (soundio_device_unref device)
      (soundio_destroy* sio)))
  ;; </close-stream>

  ;; <open-default-out-stream>
  (define open-default-out-stream
    (case-lambda
      [(write-callback) (open-default-out-stream write-callback default-notify)]
      [(write-callback notify)
       (let ([backend (cdr (assq (out-stream-backend) backends))])
         (let-values ([(out-stream ring-buffer) (open-stream backend #f)])
           (let ([channel-count (ftype-ref SoundIoOutStream (layout channel_count) out-stream)]
                 [sample-rate (ftype-ref SoundIoOutStream (sample_rate) out-stream)]
                 [latency (ftype-ref SoundIoOutStream (software_latency) out-stream)])
             (printf "Device:\t\t~a\r\n" (device-name out-stream))
             (printf "Channels:\t~s\r\n" channel-count)
             (printf "Sample rate:\t~s\r\n" sample-rate)
             (printf "Latency:\t~s\r\n" latency)
             (make-sound-out out-stream ring-buffer write-callback #f #f
                             sample-rate channel-count 0.0 0
                             notify backend (make-mutex)))))]))
  ;; </open-default-out-stream>

  ;; <fill-ring-buffer>
  (define (fill-ring-buffer! sound-out out-stream)
    (let* ([ring-buffer (sound-out-ring-buffer sound-out)]
           [free-bytes (soundio_ring_buffer_free_count ring-buffer)]
           [device-channels (ftype-ref SoundIoOutStream (layout channel_count) out-stream)]
           [frame-bytes (fx* device-channels sample-bytes)]
           [free-frames (fxquotient free-bytes frame-bytes)])
      (and (fx> free-frames 0)
           (let ([channels (fxmin device-channels (sound-out-channel-count sound-out))]
                 [seconds-per-sample (inexact (/ (sound-out-sample-rate sound-out)))]
                 [base (sound-out-clock-base sound-out)]
                 [start (sound-out-clock-frames sound-out)]
                 [write-ptr (ftype-pointer-address (soundio_ring_buffer_write_ptr ring-buffer))]
                 [write-callback (sound-out-write-callback sound-out)])
             (do ([frame 0 (fx+ frame 1)])
                 ((fx= frame free-frames))
               (let ([time (fl+ base (fl* (fixnum->flonum (fx+ start frame)) seconds-per-sample))]
                     [offset (fx* frame frame-bytes)])
                 (do ([channel 0 (fx+ channel 1)])
                     ((fx= channel device-channels))
                   (foreign-set! 'float write-ptr (fx+ offset (fx* channel sample-bytes))
                                 (if (fx< channel channels)
                                     (write-callback time channel)
                                     0.0)))))
             (soundio_ring_buffer_advance_write_ptr ring-buffer (fx* free-frames frame-bytes))
             (sound-out-clock-frames-set! sound-out (fx+ start free-frames))
             #t))))
  ;; </fill-ring-buffer>

  ;; <recover>
  (define (start-stream! sound-out)
    (let ([out-stream (sound-out-stream sound-out)])
      (if (sound-out-started? sound-out)
          (check-error "soundio_outstream_pause" (soundio_outstream_pause* out-stream #f))
          (begin
            (check-error "soundio_outstream_start" (soundio_outstream_start* out-stream))
            (sound-out-started?-set! sound-out #t)))))
  
  (define (close-current-stream! sound-out)
    (let ([out-stream (sound-out-stream sound-out)])
      (when out-stream
        (sound-out-clock-base-set!
         sound-out
         (fl+ (sound-out-clock-base sound-out)
              (fl* (fixnum->flonum (sound-out-clock-frames sound-out))
                   (inexact (/ (sound-out-sample-rate sound-out))))))
        (sound-out-clock-frames-set! sound-out 0)
        (sound-out-stream-set! sound-out #f)
        (sound-out-started?-set! sound-out #f)
        (close-stream out-stream (sound-out-ring-buffer sound-out))
        (sound-out-ring-buffer-set! sound-out #f))))
  
  (define (reopen! sound-out)
    (close-current-stream! sound-out)
    (let ([old-rate (sound-out-sample-rate sound-out)]
          [old-channels (sound-out-channel-count sound-out)])
      (let-values ([(out-stream ring-buffer)
                    (open-stream (sound-out-backend sound-out) old-rate)])
        (let ([rate (ftype-ref SoundIoOutStream (sample_rate) out-stream)]
              [channels (ftype-ref SoundIoOutStream (layout channel_count) out-stream)])
          (sound-out-stream-set! sound-out out-stream)
          (sound-out-ring-buffer-set! sound-out ring-buffer)
          (sound-out-sample-rate-set! sound-out rate)
          (start-stream! sound-out)
          (string-append
           (format "audio resumed on ~a" (device-name out-stream))
           (if (= rate old-rate)
               ""
               (format "; sample rate changed from ~a to ~a Hz" old-rate rate))
           (if (= channels old-channels)
               ""
               (format "; device has ~a channels instead of ~a" channels old-channels)))))))
  
  (define (recover! sound-out token reason)
    (let ([notify (sound-out-notify sound-out)])
      (notify (format "~a; reopening default output device" reason))
      (let retry ([reported? #f])
        (let ([result
               (with-mutex (sound-out-mutex sound-out)
                 (if (eq? token (sound-out-write-thread sound-out))
                     (guard (e [else e]) (reopen! sound-out))
                     'stopped))])
          (cond
           [(eq? result 'stopped) (void)]
           [(string? result) (notify result)]
           [else
            (unless reported?
              (notify (format "can't open output device, retrying every second: ~a"
                              (condition->string result))))
            (usleep 1 0)
            (retry #t)])))))
  ;; </recover>

  ;; <write-loop>
  (define (latency-polls out-stream)
    (exact (ceiling (/ (* 4e6 (ftype-ref SoundIoOutStream (software_latency) out-stream))
                       polling-microseconds))))
  
  (define (write-loop sound-out token stall-polls)
    (guard (e [else
               (with-mutex (sound-out-mutex sound-out)
                 (when (eq? token (sound-out-write-thread sound-out))
                   (sound-out-write-thread-set! sound-out #f)))
               (guard (_ [else #f])
                 ((sound-out-notify sound-out)
                  (format "writer stopped, start the stream again: ~a"
                          (condition->string e))))])
      (watch-and-write sound-out token stall-polls)))
  
  (define (watch-and-write sound-out token stall-polls)
    (let loop ([idle-polls 0])
      (let ([status
             (with-mutex (sound-out-mutex sound-out)
               (let ([out-stream (sound-out-stream sound-out)])
                 (cond
                  [(not (eq? token (sound-out-write-thread sound-out))) 'stopped]
                  [(not out-stream) "no output stream"]
                  [(let ([err (bridge_outstream_error out-stream)])
                     (and (not (fx= err 0)) err))
                   => (lambda (err) (format "stream error: ~a" (soundio_strerror err)))]
                  [(fill-ring-buffer! sound-out out-stream) 'filled]
                  [(fx>= idle-polls (fxmax stall-polls (latency-polls out-stream)))
                   "output device stopped taking audio"]
                  [else 'idle])))])
        (case status
          [(stopped) (void)]
          [(filled) (loop 0)]
          [(idle) (usleep 0 polling-microseconds) (loop (fx+ idle-polls 1))]
          [else (recover! sound-out token status) (loop 0)]))))
  ;; </write-loop>

  ;; <start-out-stream>
  (define (start-out-stream sound-out)
    (with-mutex (sound-out-mutex sound-out)
      (unless (sound-out-write-thread sound-out)
        (let ([token (list 'writer)]
              [stall-polls (exact (ceiling (/ (* (out-stream-stall-timeout) 1e6)
                                              polling-microseconds)))])
          (sound-out-write-thread-set! sound-out token)
          (fork-thread (lambda () (write-loop sound-out token stall-polls)))
          (when (sound-out-stream sound-out)
            (guard (e [else (close-current-stream! sound-out)])
              (start-stream! sound-out)))))))
  ;; </start-out-stream>

  ;; <stop-out-stream>
  (define (stop-out-stream sound-out)
    (with-mutex (sound-out-mutex sound-out)
      (when (sound-out-write-thread sound-out)
        (sound-out-write-thread-set! sound-out #f)
        (let ([out-stream (sound-out-stream sound-out)])
          (when (and out-stream (sound-out-started? sound-out))
            (soundio_outstream_pause* out-stream #t))))))
  ;; </stop-out-stream>

  ;; <teardown-out-stream>
  (define (teardown-out-stream sound-out)
    (with-mutex (sound-out-mutex sound-out)
      (stop-out-stream sound-out)
      (close-current-stream! sound-out)))
  ;; </teardown-out-stream>

  ;; <stream-info>
  (define (channel-count sound-out) (sound-out-channel-count sound-out))
  
  (define (sample-rate sound-out) (sound-out-sample-rate sound-out))
  
  (define (out-stream-underflows sound-out)
    (with-mutex (sound-out-mutex sound-out)
      (let ([out-stream (sound-out-stream sound-out)])
        (if out-stream (bridge_outstream_underflows out-stream) 0))))
  ;; </stream-info>

  ;; <simulate-out-stream-failure>
  (define (simulate-out-stream-failure sound-out kind)
    (with-mutex (sound-out-mutex sound-out)
      (let ([out-stream (sound-out-stream sound-out)])
        (when out-stream
          (case kind
            [(error) (bridge_outstream_simulate_error out-stream soundio-error-streaming)]
            [(stall) (soundio_outstream_pause* out-stream #t)]
            [else (error 'simulate-out-stream-failure "expected 'error or 'stall" kind)])))))
  ;; </simulate-out-stream-failure>

  ;; </high-level-wrapper>

)
