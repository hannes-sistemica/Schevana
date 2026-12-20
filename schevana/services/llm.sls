;;; (schevana services llm) — a chat with an LLM behind an OpenAI-compatible
;;; endpoint, its answer streamed back. The request runs on a thread of its
;;; own, which the HTTP call blocks, and everything it hands back reaches
;;; core1 through post-core1!:
;;;
;;;   (llm-chat! messages tools on-piece then)
;;;
;;; messages and tools are JSON data ((schevana kits json)). (on-piece kind
;;; text) gets the answer's pieces as they come, kind 'text or 'reasoning;
;;; (then message) gets the whole message, ((role . "assistant") (content .
;;; "...") (tool_calls . #(...))), or (error . "why") where there is none.
;;;
;;; The endpoint is SCHEVANA_LLM_URL or LLM_BASE_URL, with LLM_API_KEY; with
;;; neither, "llm", which a page in a browser asks of its server
;;; (schevana-server relays it, the key added there). The model is LLM_MODEL,
;;; or what llm-model-set! says.

(library (schevana services llm)
  (export
    llm-chat! llm-cancel! llm-model llm-model-set! llm-endpoint)
  (import (chezscheme)
          (only (schevana base) condition->string define-state library-layer
                string-prefix?)
          (only (schevana core) platform-http-lines post-core1!)
          (only (schevana kits json) json-parse json-ref json-text))

  (library-layer services)

  (define (llm-endpoint)
    (or (getenv "SCHEVANA_LLM_URL") (getenv "LLM_BASE_URL") "llm"))

  (define-state *llm-model* (or (getenv "LLM_MODEL") "default"))
  (define (llm-model) *llm-model*)
  (define (llm-model-set! name) (set! *llm-model* name))

  ;; What a streamed answer has said so far: its text, and its tool calls by
  ;; index, each a vector of id, name and the arguments' text.
  (define-record-type llm-stream
    (nongenerative schevana-llm-stream-1)
    (fields (mutable text) (mutable calls) (mutable error) (mutable raw)))

  (define (llm-stream-new) (make-llm-stream "" '() #f '()))

  (define (llm-call-of s index)
    (let ([c (assv index (llm-stream-calls s))])
      (if c
          (cdr c)
          (let ([v (vector "" "" "")])
            (llm-stream-calls-set! s (cons (cons index v)
                                           (llm-stream-calls s)))
            v))))

  (define (llm-string x) (if (string? x) x ""))

  ;; Takes one line of the response's body into s, calling (piece kind text)
  ;; for what it adds to the answer. A line that isn't an event of the
  ;; stream is kept, for the error that a whole JSON or HTML answer is.
  (define (llm-stream-take! s line piece)
    (cond
      [(string-prefix? "data:" line)
       (let ([data (substring line 5 (string-length line))])
         (unless (string-prefix? " [DONE]" data)
           (let* ([event (guard (c [#t #f]) (json-parse data))]
                  [delta (and event (json-ref event 'choices 0 'delta))])
             (cond
               [(json-ref event 'error)
                => (lambda (e)
                     (llm-stream-error-set!
                      s (llm-string (or (json-ref e 'message) (json-text e)))))]
               [delta
                (let ([text (json-ref delta 'content)]
                      [thinking (or (json-ref delta 'reasoning_content)
                                    (json-ref delta 'reasoning))]
                      [calls (json-ref delta 'tool_calls)])
                  (when (and (string? thinking) (> (string-length thinking) 0))
                    (piece 'reasoning thinking))
                  (when (and (string? text) (> (string-length text) 0))
                    (llm-stream-text-set! s (string-append (llm-stream-text s)
                                                           text))
                    (piece 'text text))
                  (when (vector? calls)
                    (vector-for-each
                     (lambda (call)
                       (let ([v (llm-call-of s (or (json-ref call 'index) 0))]
                             [f (or (json-ref call 'function) '())])
                         (define (add! i x)
                           (when (string? x)
                             (vector-set! v i (string-append (vector-ref v i)
                                                             x))))
                         (add! 0 (json-ref call 'id))
                         (add! 1 (json-ref f 'name))
                         (add! 2 (json-ref f 'arguments))))
                     calls)))]))))]
      ;; an empty line ends an event, and one that starts with a colon is
      ;; a comment, which an endpoint sends to keep a slow answer alive
      [(or (string=? line "") (string-prefix? ":" line)) (void)]
      [else (llm-stream-raw-set! s (cons line (llm-stream-raw s)))]))

  ;; The answer as a message, once the stream has ended with status.
  (define (llm-stream-message s status)
    (cond
      [(llm-stream-error s) (cons 'error (llm-stream-error s))]
      [(not (eqv? status 200))
       (cons 'error
             (let ([body (apply string-append
                                (reverse (llm-stream-raw s)))])
               (format "~a: ~a" (if status
                                    (format "the endpoint said ~a" status)
                                    "no answer from the endpoint")
                       (cond
                         [(string-prefix? "<" body) "(a web page)"]
                         [(> (string-length body) 400) (substring body 0 400)]
                         [else body]))))]
      [else
       (let ([calls (sort (lambda (a b) (< (car a) (car b)))
                          (llm-stream-calls s))])
         `((role . "assistant")
           (content . ,(llm-stream-text s))
           ,@(if (null? calls)
                 '()
                 `((tool_calls
                    . ,(list->vector
                        (map (lambda (c)
                               (let ([v (cdr c)])
                                 `((id . ,(vector-ref v 0))
                                   (type . "function")
                                   (function
                                    (name . ,(vector-ref v 1))
                                    (arguments . ,(vector-ref v 2))))))
                             calls)))))))]))

  ;; A request's state, which llm-cancel! sets: once canceled, nothing more
  ;; of it reaches core1.
  (define (llm-cancel! request) (set-box! request #t))

  ;; Asks for the next message after messages; returns the request.
  (define (llm-chat! messages tools on-piece then)
    (let ([request (box #f)]
          [body (string->utf8
                 (json-text
                  `((model . ,*llm-model*)
                    (stream . #t)
                    (messages . ,(list->vector messages))
                    ,@(if (null? tools)
                          '()
                          `((tools . ,(list->vector tools)))))))]
          [headers `("Content-Type: application/json"
                     ,@(let ([key (getenv "LLM_API_KEY")])
                         (if key
                             (list (string-append "Authorization: Bearer "
                                                  key))
                             '())))])
      (define (to-core1 thunk)
        (post-core1! (lambda () (unless (unbox request) (thunk)))))
      (fork-thread
       (lambda ()
         (let* ([s (llm-stream-new)]
                [status
                 (guard (c [#t (llm-stream-error-set! s (condition->string c))
                               #f])
                   (platform-http-lines
                    "POST"
                    (string-append (llm-endpoint) "/chat/completions")
                    headers body
                    (lambda (line)
                      (llm-stream-take!
                       s line
                       (lambda (kind text)
                         (to-core1 (lambda () (on-piece kind text))))))))]
                [message (llm-stream-message s status)])
           (to-core1 (lambda () (then message))))))
      request)))
