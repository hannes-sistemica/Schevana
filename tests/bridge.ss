;;; tests/bridge.ss — a stand-in for Ladybird's bridge (ladybird/bridge.cpp),
;;; for the Browser demo's tests (tests/units/browser.ss): it speaks the
;;; bridge's protocol, keeps each command it is sent in the file its argument
;;; names, and answers a load as a page would, with its URL, a title, a frame
;;; of 4 × 3 white pixels and the load's end. It gives the page's text as
;;; "Text of URL", and answers a script with the script itself, as a
;;; string, but one that says "silent", which it never answers.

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

(define bridge-url "")

(define (bridge-word line i)
  (let loop ([parts (let split ([s line] [acc '()])
                      (let ([at (let find ([k 0])
                                  (cond [(= k (string-length s)) #f]
                                        [(char=? (string-ref s k) #\space) k]
                                        [else (find (+ k 1))]))])
                        (if at
                            (split (substring s (+ at 1) (string-length s))
                                   (cons (substring s 0 at) acc))
                            (reverse (cons s acc)))))]
             [i i])
    (cond [(null? parts) ""]
          [(= i 0) (car parts)]
          [else (loop (cdr parts) (- i 1))])))

(let loop ()
  (let ([line (get-line (current-input-port))])
    (unless (eof-object? line)
      (with-output-to-file bridge-log
        (lambda () (display line) (newline))
        'append)
      (when (and (> (string-length line) 5)
                 (string=? (substring line 0 5) "load "))
        (let ([url (substring line 5 (string-length line))])
          (set! bridge-url url)
          (bridge-send "URL_" (string->utf8 url))
          (bridge-send "TITL" (string->utf8 (string-append "Page " url)))
          (bridge-send "FRAM" (bridge-frame 4 3))
          (bridge-send "LOAD" (make-bytevector 0))))
      (when (string=? (bridge-word line 0) "pagetext")
        (bridge-send "PTXT" (string->utf8 (string-append (bridge-word line 1)
                                                         "\nText of "
                                                         bridge-url))))
      (when (string=? (bridge-word line 0) "js")
        (let* ([id (bridge-word line 1)]
               [code (substring line (+ 4 (string-length id))
                                (string-length line))])
          (unless (string=? code "silent")
            (bridge-send "JSRS" (string->utf8 (string-append id "\tstring\t"
                                                             code))))))
      (loop))))
