;;; tests/bridge.ss — a stand-in for Ladybird's bridge (ladybird/bridge.cpp),
;;; for the Browser demo's tests (tests/units/browser.ss): it speaks the
;;; bridge's protocol, keeps each command it is sent in the file its argument
;;; names, and answers a load as a page would, with its URL, a title, a frame
;;; of 4 × 3 white pixels and the load's end.

(import (chezscheme))

(define bridge-log (car (command-line-arguments)))
(define bridge-out (standard-output-port))

(define (bridge-send kind bytes)
  (let ([n (make-bytevector 4)])
    (bytevector-u32-set! n 0 (bytevector-length bytes) 'little)
    (put-bytevector bridge-out (string->utf8 kind))
    (put-bytevector bridge-out n)
    (put-bytevector bridge-out bytes)
    (flush-output-port bridge-out)))

(define (bridge-frame w h)
  (let ([b (make-bytevector (+ 8 (* 4 w h)) 255)])
    (bytevector-u32-set! b 0 w 'little)
    (bytevector-u32-set! b 4 h 'little)
    b))

(let loop ()
  (let ([line (get-line (current-input-port))])
    (unless (eof-object? line)
      (with-output-to-file bridge-log
        (lambda () (display line) (newline))
        'append)
      (when (and (> (string-length line) 5)
                 (string=? (substring line 0 5) "load "))
        (let ([url (substring line 5 (string-length line))])
          (bridge-send "URL_" (string->utf8 url))
          (bridge-send "TITL" (string->utf8 (string-append "Page " url)))
          (bridge-send "FRAM" (bridge-frame 4 3))
          (bridge-send "LOAD" (make-bytevector 0))))
      (loop))))
