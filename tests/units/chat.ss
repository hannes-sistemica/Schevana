;;; tests/units/chat.ss — the chat with an agent: the JSON it speaks, the
;;; stream an endpoint answers with, and turns, with a model the tests
;;; stand in for (llm-chat!), whose tool calls run in the world.

(check "JSON comes back as it was written: objects, arrays, strings with \
        escapes and characters past the BMP, numbers, booleans and null"
       (let ([x '((a . #(1 -2.5 "q\"\\\n\t" #t #f null))
                  (b . ())
                  (c . "é😀"))])
         (equal? (json-parse (json-text x)) x)))

(check "JSON's \\u escapes and surrogate pairs are read, and a broken text \
        is an error"
       (and (equal? (json-parse "\"\\u00e9\\ud83d\\ude00\"") "é😀")
            (guard (c [#t #t]) (json-parse "{\"a\" 1}") #f)
            (guard (c [#t #t]) (json-parse "[1,") #f)))

(check "json-ref follows keys and indices, and gives #f where there's none"
       (let ([x (json-parse "{\"a\":[{\"b\":\"ok\"}]}")])
         (and (equal? (json-ref x 'a 0 'b) "ok")
              (not (json-ref x 'a 3 'b))
              (not (json-ref x 'z)))))

;; Takes lines into a stream as an endpoint sends them; returns the message
;; once it ends with status, and the pieces seen on the way.
(define (chat-test-stream lines status)
  (let ([s (llm-stream-new)] [pieces '()])
    (for-each (lambda (l)
                (llm-stream-take! s l
                                  (lambda (kind text)
                                    (set! pieces (cons (cons kind text)
                                                       pieces)))))
              lines)
    (values (llm-stream-message s status) (reverse pieces))))

(define (chat-test-event delta)
  (string-append "data: "
                 (json-text `((choices . #(((delta . ,delta))))))))

(define (chat-test-call-part index more)
  `((tool_calls . #(((index . ,index) ,@more)))))

(check "a streamed answer's text and reasoning come in pieces, and its tool \
        call is put together from fragments"
       (let-values ([(m pieces)
                     (chat-test-stream
                      (list (chat-test-event '((reasoning_content . "hm")))
                            ""
                            (chat-test-event '((content . "Let me ")))
                            (chat-test-event '((content . "look.")))
                            (chat-test-event
                             (chat-test-call-part
                              0 '((id . "c1")
                                  (function (name . "scheme")
                                            (arguments . "{\"code\":")))))
                            (chat-test-event
                             (chat-test-call-part
                              0 '((function (arguments . "\"(+ 1 2)\"}")))))
                            "data: [DONE]")
                      200)])
         (and (equal? pieces '((reasoning . "hm") (text . "Let me ")
                               (text . "look.")))
              (equal? (json-ref m 'content) "Let me look.")
              (equal? (json-ref m 'tool_calls 0 'id) "c1")
              (equal? (json-ref m 'tool_calls 0 'function 'name) "scheme")
              (equal? (json-parse (json-ref m 'tool_calls 0 'function
                                            'arguments))
                      '((code . "(+ 1 2)"))))))

(check "an answer that isn't a stream is an error that says what came, and \
        so is an error the stream sends"
       (let-values ([(m _) (chat-test-stream
                            '("{\"error\":\"no such model\"}") 404)]
                    [(m2 _2) (chat-test-stream
                              '("data: {\"error\":{\"message\":\"too long\"}}")
                              200)])
         (and (eq? (car m) 'error)
              (string-contains-ci? (cdr m) "404")
              (string-contains-ci? (cdr m) "no such model")
              (equal? m2 '(error . "too long")))))

(check "the comments an endpoint sends to keep a slow answer alive are no \
        part of it"
       (let-values ([(m _) (chat-test-stream
                            (list ": keep-alive" ""
                                  (chat-test-event '((content . "hi")))
                                  ": keep-alive")
                            200)])
         (equal? (json-ref m 'content) "hi")))

;; A model that answers from a list, as an endpoint would, a step later:
;; each answer is a message, or (lambda (messages) message). Returns the
;; messages it was sent, in a box, each turn's newest first; the tools it
;; was last offered are in chat-test-tools.
(define chat-test-tools #f)
(define (chat-test-model! answers)
  (let ([sent (box '())])
    (set! llm-chat!
      (lambda (messages tools on-piece then)
        (let ([request (box #f)])
          (set-box! sent (cons messages (unbox sent)))
          (set! chat-test-tools tools)
          (post-core1!
           (lambda ()
             (unless (unbox request)
               (let ([a (if (null? answers) '(error . "no more answers")
                            (car answers))])
                 (unless (null? answers) (set! answers (cdr answers)))
                 (when (string? (json-ref a 'content))
                   (on-piece 'text (json-ref a 'content)))
                 (then (if (procedure? a) (a messages) a))))))
          request)))
    sent))

(define (chat-test-call id code)
  `((role . "assistant") (content . "")
    (tool_calls
     . #(((id . ,id) (type . "function")
          (function (name . "scheme")
                    (arguments . ,(json-text `((code . ,code))))))))))

(define chat-test-done '((role . "assistant") (content . "All done.")))

;; A chat window with no conversation kept from before.
(define (chat-test-fresh)
  (when (file-exists? *chat-file*) (delete-file *chat-file*))
  (chat))

(define (chat-test-turn! win text)
  (let ([c (window-ref win 'state)])
    (chat-input-set! c text)
    (chat-send! c)
    (test-wait 5000 (lambda () (not (chat-busy? c))))))

(let ([sent (chat-test-model!
             (list (chat-test-call "c1" "(display \"hi\")\n(+ 1 2)")
                   chat-test-done))]
      [win (chat-test-fresh)])
  (check "a turn runs the model's tool call in the world, and sends back \
          what it printed and its values, as the Debug REPL answers"
         (and (chat-test-turn! win "add one and two")
              (let* ([c (window-ref win 'state)] [m (chat-messages c)]
                     [tool (list-ref m 3)])
                (and (= (length m) 5)
                     (equal? (json-ref tool 'role) "tool")
                     (equal? (json-ref tool 'tool_call_id) "c1")
                     (let ([answer (read (open-input-string
                                          (json-ref tool 'content)))])
                       (and (eq? (car answer) 'ok)
                            (equal? (cadr answer) "hi")
                            (equal? (caddr answer) '("3"))))
                     (equal? (json-ref (list-ref m 4) 'content) "All done.")
                     (= (length (unbox sent)) 2)))))
  (check "after the turn, the status line says it's ready and how many \
          steps it took"
         (let ([c (window-ref win 'state)])
           (and (eq? (car (chat-status c)) 'ready)
                (string-contains-ci? (chat-status-text c) "took 2 steps"))))
  (check "the window shows the request, its output and its value, and draws"
         (begin
           (steps 2)
           (let ([lines (map cdr (transcript-lines
                                  (chat-transcript (window-ref win 'state))))])
             (and (member "you> add one and two" lines)
                  (exists (lambda (l) (string-contains-ci? l "(+ 1 2)")) lines)
                  (member "3" lines)
                  (member "All done." lines)))))
  (close-window! win))

(let ([win (begin
             (chat-test-model! (list (chat-test-call "c3" "(sleep-ms 200)")
                                     chat-test-done))
             (chat-test-fresh))])
  (check "while a turn runs, the status line says what it does: asking the \
          model, then running the form it sent"
         (let ([c (window-ref win 'state)])
           (chat-input-set! c "wait a little")
           (chat-send! c)
           (and (eq? (car (chat-status c)) 'asking)
                (string-contains-ci? (chat-status-text c) "asking")
                (test-wait 3000
                           (lambda () (eq? (car (chat-status c)) 'running)))
                (string-contains-ci? (chat-status-text c) "(sleep-ms 200)")
                (test-wait 5000 (lambda () (not (chat-busy? c)))))))
  (close-window! win))

(let ([win #f])
  (fluid-let ([chat-limit-ms 300])
    (chat-test-model! (list (chat-test-call "c2" "(let loop () (loop))")
                            chat-test-done))
    (set! win (chat-test-fresh))
    (check "a call that never ends is stopped at the limit, and the model is \
            told so"
           (and (chat-test-turn! win "loop")
                (let ([answer (read (open-input-string
                                     (json-ref (list-ref (chat-messages
                                                          (window-ref win
                                                                      'state))
                                                         3)
                                               'content)))])
                  (eq? (car answer) 'killed)))))
  (close-window! win))

(let ([win (begin (chat-test-model! '()) (chat-test-fresh))])
  (set! llm-chat! (lambda (messages tools on-piece then) (box #f)))
  (check "Escape stops a turn whose answer hasn't come"
         (let ([c (window-ref win 'state)])
           (chat-input-set! c "wait")
           (chat-send! c)
           (and (chat-busy? c)
                (begin
                  (focus-window! win)
                  (inject! '(key-down escape ()))
                  (steps 2)
                  (not (chat-busy? c))
                  (string-contains-ci? (chat-status-text c) "stopped")))))
  (close-window! win))

(chat-test-model! (list chat-test-done chat-test-done))
(let ([win (chat-test-fresh)])
  (check "after a turn, the conversation is kept in its file, without the \
          system's prompt"
         (and (chat-test-turn! win "remember this")
              (let ([kept (call-with-input-file *chat-file* read)])
                (and (= (length kept) 2)
                     (equal? (json-ref (car kept) 'content) "remember this")
                     (equal? (json-ref (cadr kept) 'content) "All done.")))))
  (close-window! win))

(let ([win (chat)])
  (check "a chat opened again goes on from the kept conversation, and shows \
          it"
         (let ([c (window-ref win 'state)])
           (and (= (length (chat-messages c)) 3)
                (equal? (json-ref (car (chat-messages c)) 'role) "system")
                (member "you> remember this"
                        (map cdr (transcript-lines (chat-transcript c)))))))
  (check "Ctrl+L starts a new conversation, in the file too"
         (let ([c (window-ref win 'state)])
           (focus-window! win)
           (inject! '(key-down #\l (ctrl)))
           (steps 2)
           (and (= (length (chat-messages c)) 1)
                (null? (call-with-input-file *chat-file* read)))))
  (close-window! win))

(let ([sent (chat-test-model! (list '(error . "the line dropped")
                                    chat-test-done))]
      [win (chat-test-fresh)])
  (check "an answer that fails is asked for once more, in the same step"
         (and (chat-test-turn! win "hello")
              (let ([c (window-ref win 'state)])
                (and (= (length (unbox sent)) 2)
                     (= (chat-steps c) 1)
                     (equal? (json-ref (car (last-pair (chat-messages c)))
                                       'content)
                             "All done.")))))
  (close-window! win))

(let ([sent (chat-test-model! (list '(error . "down") '(error . "still down")
                                    chat-test-done))]
      [win (chat-test-fresh)])
  (check "one that fails again ends the turn, with the error shown"
         (and (chat-test-turn! win "hello")
              (let ([c (window-ref win 'state)])
                (and (= (length (unbox sent)) 2)
                     (member "; still down"
                             (map cdr (transcript-lines
                                       (chat-transcript c))))))))
  (close-window! win))

(let ([sent #f] [win #f])
  (fluid-let ([chat-most-steps 2])
    (set! sent (chat-test-model!
                (list (chat-test-call "s1" "1") (chat-test-call "s2" "2")
                      chat-test-done)))
    (set! win (chat-test-fresh))
    (check "at the turn's last step, the model is told so and asked for \
            words, with no tool to call"
           (and (chat-test-turn! win "count")
                (let ([last-sent (car (unbox sent))])
                  (and (= (length (unbox sent)) 3)
                       (null? chat-test-tools)
                       (string-contains-ci?
                        (json-ref (car (last-pair last-sent)) 'content)
                        "last step")
                       (equal? (json-ref (car (last-pair
                                                (chat-messages
                                                 (window-ref win 'state))))
                                         'content)
                               "All done."))))))
  (close-window! win))

(let ([sent (chat-test-model!
             (list (chat-test-call "w1"
                                   "(define (chat-test-f) (car 1 2))\n'fine")
                   chat-test-done))]
      [win (chat-test-fresh)])
  (check "a warning is printed, as a REPL prints it, and the call goes on"
         (and (chat-test-turn! win "define it")
              (let ([answer (json-ref (car (last-pair (car (unbox sent))))
                                      'content)])
                (and (string-prefix? "(ok " answer)
                     (string-contains-ci? answer "incorrect argument count")
                     (string-contains-ci? answer "fine")))))
  (close-window! win))
