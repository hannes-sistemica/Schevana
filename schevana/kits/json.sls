;;; (schevana kits json) — JSON as Scheme data, read and written: an object
;;; is an association list with symbol keys, an array a vector, null the
;;; symbol null, and strings, numbers and booleans are themselves. So '() is
;;; the empty object, and #() the empty array.
;;;
;;;   (json-text '((model . "m") (stream . #t) (tags . #("a"))))
;;;     ; => "{\"model\":\"m\",\"stream\":true,\"tags\":[\"a\"]}"
;;;   (json-ref (json-parse "{\"a\":{\"b\":[1,2]}}") 'a 'b)
;;;     ; => #(1 2)

(library (schevana kits json)
  (export json-parse json-text json-ref)
  (import (chezscheme) (only (schevana base) library-layer))

  (library-layer kits)

  (define (json-error what p)
    (errorf 'json-read "~a at character ~a" what (port-position p)))

  (define (json-skip! p)
    (let ([c (peek-char p)])
      (when (and (char? c) (char-whitespace? c))
        (read-char p)
        (json-skip! p))))

  (define (json-expect! p word value)
    (for-each (lambda (c)
                (unless (eqv? (read-char p) c)
                  (json-error (format "not ~a" word) p)))
              (string->list word))
    value)

  ;; Reads four hex digits of a \u escape; a surrogate pair is one character.
  (define (json-read-u p)
    (let* ([hex (lambda ()
                  (let ([s (get-string-n p 4)])
                    (or (and (string? s) (string->number s 16))
                        (json-error "a bad \\u escape" p))))]
           [u (hex)])
      (if (and (<= #xD800 u #xDBFF) (eqv? (peek-char p) #\\))
          (begin
            (read-char p)
            (unless (eqv? (read-char p) #\u)
              (json-error "a lone surrogate" p))
            (let ([low (hex)])
              (integer->char (+ #x10000 (* (- u #xD800) #x400)
                                (- low #xDC00)))))
          (integer->char (if (<= #xD800 u #xDFFF) #xFFFD u)))))

  (define (json-read-string p)
    (read-char p)
    (let ([out (open-output-string)])
      (let loop ()
        (let ([c (read-char p)])
          (cond
            [(eof-object? c) (json-error "an unended string" p)]
            [(char=? c #\") (get-output-string out)]
            [(char=? c #\\)
             (let ([e (read-char p)])
               (write-char
                (case e
                  [(#\" #\\ #\/) e]
                  [(#\b) #\backspace]
                  [(#\f) #\page]
                  [(#\n) #\newline]
                  [(#\r) #\return]
                  [(#\t) #\tab]
                  [(#\u) (json-read-u p)]
                  [else (json-error "a bad escape" p)])
                out)
               (loop))]
            [else (write-char c out) (loop)])))))

  (define (json-read-number p)
    (let ([out (open-output-string)])
      (let loop ()
        (let ([c (peek-char p)])
          (when (and (char? c) (memv c '(#\- #\+ #\. #\e #\E #\0 #\1 #\2 #\3
                                         #\4 #\5 #\6 #\7 #\8 #\9)))
            (write-char (read-char p) out)
            (loop))))
      (let* ([s (get-output-string out)] [n (string->number s)])
        (cond
          [(not n) (json-error (format "not a number, ~s" s) p)]
          [(and (exact? n) (not (integer? n))) (inexact n)]
          [else n]))))

  (define (json-read-items p close item)
    (read-char p)
    (json-skip! p)
    (if (eqv? (peek-char p) close)
        (begin (read-char p) '())
        (let loop ([acc '()])
          (let ([x (item)])
            (json-skip! p)
            (let ([c (read-char p)])
              (cond
                [(eqv? c #\,) (json-skip! p) (loop (cons x acc))]
                [(eqv? c close) (reverse (cons x acc))]
                [else (json-error "a missing comma" p)]))))))

  ;; Reads one JSON value from p.
  (define (json-read p)
    (json-skip! p)
    (let ([c (peek-char p)])
      (case c
        [(#\{)
         (json-read-items p #\}
           (lambda ()
             (unless (eqv? (peek-char p) #\")
               (json-error "a key that isn't a string" p))
             (let ([key (string->symbol (json-read-string p))])
               (json-skip! p)
               (unless (eqv? (read-char p) #\:) (json-error "a missing :" p))
               (cons key (json-read p)))))]
        [(#\[) (list->vector (json-read-items p #\] (lambda () (json-read p))))]
        [(#\") (json-read-string p)]
        [(#\t) (json-expect! p "true" #t)]
        [(#\f) (json-expect! p "false" #f)]
        [(#\n) (json-expect! p "null" 'null)]
        [else
         (if (eof-object? c)
             (json-error "the end" p)
             (json-read-number p))])))

  (define (json-parse s) (json-read (open-input-string s)))

  (define (json-write-string s p)
    (write-char #\" p)
    (string-for-each
     (lambda (c)
       (case c
         [(#\") (put-string p "\\\"")]
         [(#\\) (put-string p "\\\\")]
         [(#\newline) (put-string p "\\n")]
         [(#\return) (put-string p "\\r")]
         [(#\tab) (put-string p "\\t")]
         [else
          (if (< (char->integer c) 32)
              (put-string p (format "\\u~4,'0x" (char->integer c)))
              (write-char c p))]))
     s)
    (write-char #\" p))

  (define (json-write-items open close items p write-one)
    (write-char open p)
    (let loop ([xs items] [first? #t])
      (unless (null? xs)
        (unless first? (write-char #\, p))
        (write-one (car xs))
        (loop (cdr xs) #f)))
    (write-char close p))

  ;; Writes x as JSON to p. A float that isn't finite has no JSON, and is
  ;; written as null.
  (define (json-write x p)
    (cond
      [(eq? x #t) (put-string p "true")]
      [(eq? x #f) (put-string p "false")]
      [(eq? x 'null) (put-string p "null")]
      [(string? x) (json-write-string x p)]
      [(symbol? x) (json-write-string (symbol->string x) p)]
      [(and (integer? x) (exact? x)) (put-string p (number->string x))]
      [(real? x)
       (if (finite? x)
           (put-string p (number->string (if (integer? x) (exact x) x)))
           (put-string p "null"))]
      [(vector? x)
       (json-write-items #\[ #\] (vector->list x) p
                         (lambda (v) (json-write v p)))]
      [(list? x)
       (json-write-items #\{ #\} x p
         (lambda (kv)
           (json-write-string (if (symbol? (car kv))
                                  (symbol->string (car kv))
                                  (car kv))
                              p)
           (write-char #\: p)
           (json-write (cdr kv) p)))]
      [else (errorf 'json-write "~s has no JSON" x)]))

  (define (json-text x)
    (let ([p (open-output-string)])
      (json-write x p)
      (get-output-string p)))

  ;; Follows keys (symbols, for objects) and indices (for arrays) into x;
  ;; #f where one isn't there.
  (define (json-ref x . path)
    (let loop ([x x] [path path])
      (cond
        [(null? path) x]
        [(and (symbol? (car path)) (list? x))
         (let ([kv (assq (car path) x)])
           (and kv (loop (cdr kv) (cdr path))))]
        [(and (fixnum? (car path)) (vector? x)
              (< -1 (car path) (vector-length x)))
         (loop (vector-ref x (car path)) (cdr path))]
        [else #f]))))
