;;; (schevana apps chat) — a chat with an agent that works in the world: an
;;; LLM ((schevana services llm)) whose one tool evaluates Scheme in "/", as
;;; a REPL would, so that it can look at anything the desktop is and change
;;; it. Each form it sends shows in the window as it runs, with what came
;;; back, and Escape stops the turn.
;;;
;;; A turn asks the model for its next message; while that message calls
;;; the tool, each call runs as a process, at most chat-limit-ms, and its
;;; answer goes back as the Debug REPL gives its own:
;;;
;;;   (ok "what it printed" ("a value, as text" ...) ms)
;;;   (error "what went wrong" "what it printed" ms)
;;;   (killed "what it printed" ms)
;;;
;;; and the model is asked again, up to chat-most-steps times a turn.

(library (schevana apps chat)
  (export chat)
  (import (chezscheme)
          (only (schevana base) at-load condition->string define-state
                library-layer string-split)
          (only (schevana core) *schevana-root* after alpha clipboard-set!
                define-app draw-line draw-text fill-box fill-circle find-window
                focus-window! invalidate! kill! now-ms open-window spawn
                stroke-box window-content-size window-on! window-ref)
          (only (schevana kits json) json-parse json-ref)
          (only (schevana kits repl) repl-cont repl-prompt repl-read-input!
                repl-value->string repl-window-size)
          (only (schevana kits transcript) transcript-add! transcript-append!
                transcript-clear! transcript-draw-view transcript-drag!
                transcript-new
                transcript-press! transcript-release! transcript-scroll
                transcript-scroll-set! transcript-selection)
          (only (schevana kits ui) make-ui ui-begin! ui-control-height ui-end!
                ui-focus! ui-handlers ui-icon-grid ui-icon-ink ui-text-area)
          (only (schevana services env) env-eval env-root)
          (only (schevana services llm) llm-cancel! llm-chat! llm-endpoint
                llm-model))

  (library-layer apps)

  (define-state chat-limit-ms 30000)   ; how long one call of the tool may run
  ;; where the conversation is kept between sessions, as a datum: what was
  ;; said, without the system's prompt, which is made anew each time
  (define-state *chat-file*
    (format "~a/.schevana-chat.ss" (or (getenv "HOME") ".")))
  (define-state chat-most-steps 40)    ; how many answers a turn may take
  (define chat-most-bytes 8000)        ; most of a tool's answer the model sees

  (define (chat-system-prompt)
    (string-append
     "You are an agent inside Schevana, a desktop in the style of a Lisp "
     "machine, written in Chez Scheme and running now: every window, color, "
     "key binding, app, process and GPU shader is a live Scheme value that "
     "can be read and redefined. You work through one tool, `scheme`, which "
     "evaluates Scheme forms in the world's environment \"/\", the one a REPL "
     "window uses, and answers (ok \"printed\" (\"value\" ...) ms), (error "
     "\"why\" \"printed\" ms), or (killed \"printed\" ms) after "
     (number->string (quotient chat-limit-ms 1000)) " seconds. "
     "Where to start: every app is a procedure, (apps) lists their names "
     "and (clock) opens the Clock; (set-theme! 'accent #xff9e64) recolors "
     "the world; *windows* is the list of windows, (window-title w) a "
     "window's title, (close-window! w) closes it. (apropos-list \"text\") "
     "finds names, many of them: narrow what it gives before you print it. "
     "The guide is in the docs folder under *schevana-root* ("
     *schevana-root* "/docs): to make a window or an app, read AGENT.md "
     "there first, whose patterns run as written. Keep each call small, say "
     "what you are doing, and answer plainly once the task is done. "
     "What you only define at the REPL is gone when the world restarts; "
     "what should last goes in files under ~/.schevana.d (an app in "
     "~/.schevana.d/apps/NAME.ss, as docs/APPS.md shows), which load at "
     "every start and travel with the user. "
     "To change Schevana's own code, this chat's included ((schevana apps "
     "chat)), use the self- procedures, which print what they find: "
     "(self-source 'name) shows where a name is defined, with numbered "
     "lines; (self-lines '(schevana apps chat) 120 160) shows lines; "
     "(self-grep '(schevana apps chat) \"status\") the lines holding a "
     "text, internal names included, which apropos doesn't see; "
     "(self-change! '(schevana apps chat) \"old text\" \"new text\") "
     "replaces text that occurs once (exactly as the file has it, without "
     "the line numbers), keeps it in the user's own copy of the library, "
     "and reloads, undoing the change if the reload fails; (self-diff "
     "library) and (self-undo! library) show and undo it. A change to this "
     "chat shows in its window at once. Check a change by calling what you "
     "changed."))

  (define chat-tools
    (list
     `((type . "function")
       (function
        (name . "scheme")
        (description
         . ,(string-append "Evaluates Scheme forms in the running Schevana "
                           "world and returns what they printed and their "
                           "values."))
        (parameters
         (type . "object")
         (properties
          (code (type . "string")
                (description . "One or more Scheme forms, as text")))
         (required . #("code")))))))

  ;; The record has a name of its own, since chat is the app's name.
  (define-record-type (chat-record make-chat chat?)
    (nongenerative schevana-chat-1)
    (fields
     (immutable transcript chat-transcript)
     (immutable ui chat-ui)
     ;; what is typed, not yet sent
     (mutable input chat-input chat-input-set!)
     ;; the conversation so far, as the model is sent it, oldest first
     (mutable messages chat-messages chat-messages-set!)
     ;; the model's answer on its way, and the tool's call running, or #f
     (mutable request chat-request chat-request-set!)
     (mutable proc chat-proc chat-proc-set!)
     ;; how many answers this turn has taken
     (mutable steps chat-steps chat-steps-set!)
     (mutable window chat-window chat-window-set!)
     (mutable open? chat-open? chat-open?-set!)
     ;; what the turn is doing, (kind detail since): kind is ready,
     ;; asking, thinking, writing or running
     (mutable status chat-status chat-status-set!)
     ;; how much of the answer has come, in characters
     (mutable streamed chat-streamed chat-streamed-set!)))

  (define (chat-busy? c) (or (chat-request c) (chat-proc c)))

  (define (chat-show! c style text)
    (for-each (lambda (line) (transcript-add! (chat-transcript c) style line))
              (string-split text #\newline))
    (chat-redraw! c))

  (define (chat-redraw! c)
    (when (chat-window c) (invalidate! (chat-window c))))

  ;; Sets what the turn is doing; while it is busy, the status line is
  ;; drawn again each quarter second, so that its times run.
  (define (chat-state! c kind detail)
    (let ([was (car (chat-status c))])
      (chat-status-set! c (list kind detail (now-ms)))
      (chat-redraw! c)
      (when (and (eq? was 'ready) (not (eq? kind 'ready)))
        (chat-tick! c))))

  (define (chat-tick! c)
    (after 250
           (lambda ()
             (when (and (chat-open? c) (not (eq? (car (chat-status c)) 'ready)))
               (chat-redraw! c)
               (chat-tick! c)))))

  (define (chat-status-text c)
    (let* ([status (chat-status c)] [kind (car status)] [detail (cadr status)]
           [secs (format "~,1f s" (/ (- (now-ms) (caddr status)) 1000.0))]
           [step (format "step ~a of ~a" (chat-steps c) chat-most-steps)])
      (case kind
        [(asking) (format "● asking ~a · ~a · ~a" (llm-model) secs step)]
        [(thinking) (format "● thinking · ~a characters · ~a · ~a"
                            (chat-streamed c) secs step)]
        [(writing) (format "● writing · ~a characters · ~a"
                           (chat-streamed c) step)]
        [(running) (format "● running ~a · ~a" detail secs)]
        [else (format "~a · ~a" detail (llm-model))])))

  (define (chat-clip text)
    (if (> (string-length text) chat-most-bytes)
        (string-append (substring text 0 chat-most-bytes) "...")
        text))

  ;; Asks the model for the next message after the chat's messages; an
  ;; answer that fails is asked for once more.
  (define (chat-ask! c tools . again?)
    (let ([piece-kind #f])
      (when (null? again?) (chat-steps-set! c (+ (chat-steps c) 1)))
      (chat-streamed-set! c 0)
      (chat-state! c 'asking "")
      (chat-request-set!
       c
       (llm-chat! (chat-messages c) tools
                  (lambda (kind text)
                    (unless (eq? kind piece-kind)
                      (when piece-kind
                        (transcript-append! (chat-transcript c) 'info "\n"))
                      (set! piece-kind kind)
                      (chat-state! c
                                   (if (eq? kind 'reasoning) 'thinking 'writing)
                                   ""))
                    (chat-streamed-set! c (+ (chat-streamed c)
                                             (string-length text)))
                    (transcript-append! (chat-transcript c)
                                        (if (eq? kind 'reasoning)
                                            'info
                                            'agent)
                                        text)
                    (chat-redraw! c))
                  (lambda (message)
                    (chat-request-set! c #f)
                    (when piece-kind
                      (transcript-append! (chat-transcript c) 'info "\n"))
                    (if (and (eq? (car message) 'error) (null? again?)
                             (chat-open? c))
                        (begin
                          (chat-show! c 'error
                                      (string-append "; " (cdr message)
                                                     " (asking again)"))
                          (chat-ask! c tools #t))
                        (chat-answered! c message)))))))

  (define (chat-answered! c message)
    (if (eq? (car message) 'error)
        (begin
          (chat-show! c 'error (string-append "; " (cdr message)))
          (chat-state! c 'ready "the model's answer failed"))
        (let ([calls (json-ref message 'tool_calls)])
          (chat-messages-set! c (append (chat-messages c) (list message)))
          (if (and (vector? calls) (> (vector-length calls) 0))
              (chat-call! c (vector->list calls))
              (begin
                (chat-show! c 'info "")
                (chat-state! c 'ready
                             (format "ready · the last turn took ~a steps"
                                     (chat-steps c)))
                (chat-save! c))))))

  ;; Runs the calls one after another, then asks again.
  (define (chat-call! c calls)
    (cond
      [(null? calls)
       (cond
         [(< (chat-steps c) chat-most-steps) (chat-ask! c chat-tools)]
         [(= (chat-steps c) chat-most-steps)
          (chat-show! c 'error
                      (format "; the turn has taken its ~a steps"
                              chat-most-steps))
          (chat-messages-set!
           c (append (chat-messages c)
                     `(((role . "user")
                        (content
                         . ,(string-append
                             "That was the last step this turn may take. "
                             "Without calling the tool, say what you did "
                             "and what is left to do."))))))
          (chat-ask! c '())]
         [else
          (chat-show! c 'error
                      (format "; stopped after ~a answers" chat-most-steps))
          (chat-state! c 'ready "stopped at the most steps")])]
      [else
       (let* ([call (car calls)]
              [args (guard (e [#t '()])
                      (json-parse (or (json-ref call 'function 'arguments)
                                      "{}")))]
              [code (or (json-ref args 'code) "")])
         (chat-evaluate! c code
                         (lambda (answer)
                           (chat-messages-set!
                            c (append (chat-messages c)
                                      (list `((role . "tool")
                                              (tool_call_id
                                               . ,(or (json-ref call 'id) ""))
                                              (content . ,answer)))))
                           (chat-call! c (cdr calls)))))]))

  ;; Evaluates code's forms in "/" as a process, showing them and what
  ;; comes back, and calls (then answer) with the answer as text.
  (define (chat-evaluate! c code then)
    (let ([out (open-output-string)] [started (now-ms)] [vals '()]
          [lines (string-split code #\newline)])
      (for-each (lambda (line i)
                  (transcript-add! (chat-transcript c) 'request
                                   (string-append (if (= i 0) repl-prompt
                                                      repl-cont)
                                                  line)))
                lines (iota (length lines)))
      (chat-state! c 'running
                   (let ([first (if (null? lines) "" (car lines))])
                     (if (> (string-length first) 40)
                         (string-append (substring first 0 40) "…")
                         first)))
      (let ([p (spawn "chat"
                 (lambda ()
                   (parameterize ([current-output-port out]
                                  [current-error-port out]
                                  [current-input-port (open-input-string "")])
                     (for-each
                      (lambda (form)
                        (call-with-values
                          (lambda () (chat-eval form out))
                          (lambda results
                            (for-each (lambda (v)
                                        (unless (eq? v (void))
                                          (set! vals
                                            (cons (chat-clip
                                                   (repl-value->string v))
                                                  vals))))
                                      results))))
                      (repl-read-input! code "chat"))))
                 (lambda (status value)
                   (chat-proc-set! c #f)
                   (let ([printed (chat-clip (get-output-string out))]
                         [ms (- (now-ms) started)]
                         [results (reverse vals)])
                     (unless (string=? printed "")
                       (chat-show! c 'output printed))
                     (let ([answer
                            (case status
                              [(error)
                               (let ([why (condition->string value)])
                                 (chat-show! c 'error why)
                                 (list 'error why printed ms))]
                              [(killed)
                               (chat-show! c 'error
                                           (format "; stopped after ~a ms" ms))
                               (list 'killed printed ms)]
                              [else
                               (for-each (lambda (r) (chat-show! c 'result r))
                                         results)
                               (list 'ok printed results ms)])])
                       (when (chat-open? c)
                         (then (with-output-to-string
                                 (lambda () (write answer)))))))))])
        (chat-proc-set! c p)
        (after chat-limit-ms
               (lambda () (when (eq? (chat-proc c) p) (kill! p)))))))

  ;; Evaluates form in "/"; a warning is printed, as a REPL prints it, and
  ;; the evaluation goes on.
  (define (chat-eval form out)
    (with-exception-handler
     (lambda (c)
       (if (warning? c)
           (fprintf out "; ~a~%" (condition->string c))
           (raise-continuable c)))
     (lambda () (env-eval (env-root) form))))

  (define (chat-save! c)
    (guard (e [#t (chat-show! c 'error
                              (string-append "; the conversation wasn't kept: "
                                             (condition->string e)))])
      (call-with-output-file *chat-file*
        (lambda (p) (write (cdr (chat-messages c)) p))
        'replace)))

  ;; The conversation kept from before, or '() where there is none (or it
  ;; can't be read).
  (define (chat-kept)
    (guard (e [#t '()])
      (if (file-exists? *chat-file*)
          (let ([x (call-with-input-file *chat-file* read)])
            (if (list? x) x '()))
          '())))

  ;; Shows a kept conversation as it went: what was asked, the forms the
  ;; agent ran and what it answered.
  (define (chat-show-kept! c messages)
    (for-each
     (lambda (m)
       (let ([role (json-ref m 'role)] [content (json-ref m 'content)])
         (cond
           [(equal? role "user")
            (chat-show! c 'banner (string-append "you> " content))]
           [(equal? role "assistant")
            (when (and (string? content) (not (string=? content "")))
              (chat-show! c 'agent content))
            (let ([calls (json-ref m 'tool_calls)])
              (when (vector? calls)
                (vector-for-each
                 (lambda (call)
                   (let ([code (json-ref
                                (guard (e [#t '()])
                                  (json-parse (or (json-ref call 'function
                                                            'arguments)
                                                  "{}")))
                                'code)])
                     (when (string? code)
                       (chat-show! c 'request
                                   (string-append repl-prompt code)))))
                 calls)))])))
     messages)
    (unless (null? messages)
      (chat-show! c 'info "; the conversation so far, kept from before")))

  ;; Starts a new conversation: what was said is forgotten, here and in the
  ;; file.
  (define (chat-new! c)
    (unless (chat-busy? c)
      (chat-messages-set! c (list (car (chat-messages c))))
      (transcript-clear! (chat-transcript c))
      (chat-save! c)
      (chat-show! c 'info "; a new conversation")))

  (define (chat-send! c)
    (let ([text (chat-input c)])
      (unless (or (chat-busy? c) (string=? (chat-trim text) ""))
        (chat-input-set! c "")
        (chat-show! c 'banner (string-append "you> " text))
        (chat-messages-set! c (append (chat-messages c)
                                      `(((role . "user") (content . ,text)))))
        (chat-steps-set! c 0)
        (chat-ask! c chat-tools))))

  (define (chat-trim s)
    (let loop ([a 0] [b (string-length s)])
      (cond
        [(and (< a b) (char-whitespace? (string-ref s a))) (loop (+ a 1) b)]
        [(and (< a b) (char-whitespace? (string-ref s (- b 1))))
         (loop a (- b 1))]
        [else (substring s a b)])))

  ;; Stops the turn: the answer on its way is dropped, and the form
  ;; running is killed.
  (define (chat-stop! c)
    (when (chat-request c)
      (llm-cancel! (chat-request c))
      (chat-request-set! c #f))
    (when (chat-proc c)
      (kill! (chat-proc c))
      (chat-proc-set! c #f))
    (chat-show! c 'error "; stopped")
    (chat-state! c 'ready "stopped")
    (chat-save! c))

  (define (chat-input-height) (* 3 (ui-control-height)))
  (define (chat-status-height) (ui-control-height))
  (define (chat-bottom) (+ (chat-input-height) (chat-status-height)))

  (define (chat-open-window)
    (let* ([kept (chat-kept)]
           [c (make-chat (transcript-new) (make-ui) ""
                         (cons `((role . "system")
                                 (content . ,(chat-system-prompt)))
                               kept)
                         #f #f 0 #f #t (list 'ready "ready" 0) 0)])
      (chat-show-kept! c kept)
      (transcript-add! (chat-transcript c) 'info
                       (format "; ~a at ~a. It runs Scheme in \"/\"; Escape \
                                stops it, Ctrl+L starts anew." (llm-model)
                               (llm-endpoint)))
      (let ([win (apply open-window "Chat"
                   'size (repl-window-size)
                   'min-size '(320 . 200)
                   'bg 'bg-0
                   'state c
                   (chat-handlers c))])
        (chat-window-set! c win)
        (ui-focus! (chat-ui c) 'message)
        win)))

  ;; The window's handlers, as open-window takes them.
  (define (chat-handlers c)
    (let* ([ui-on (ui-handlers (chat-ui c))]
           [ui (lambda (name) (cadr (memq name ui-on)))]
           [top (lambda (win)
                  (let-values ([(w h) (window-content-size win)])
                    (- h (chat-bottom))))])
      (list
       'draw (lambda (win w h)
               (let ([th (- h (chat-bottom))])
                 (fill-box 0 0 w h 'bg-0)
                 (transcript-draw-view (chat-transcript c) w th)
                 (draw-text 10 (+ th 4) (chat-status-text c)
                            (if (eq? (car (chat-status c)) 'ready)
                                'text-faint
                                'accent))
                 (ui-begin! (chat-ui c))
                 (ui-text-area (chat-ui c) 'message 8
                               (+ th (chat-status-height) 4) (- w 16)
                               (- (chat-input-height) 12)
                               (chat-input c)
                               (lambda (s) (chat-input-set! c s))
                               'single #t
                               'placeholder
                               (if (chat-busy? c)
                                   "Working… Escape stops it"
                                   "Ask the agent")
                               'on-enter (lambda () (chat-send! c)))
                 (ui-end! (chat-ui c) w h)))
       'wheel (lambda (win dx dy)
                (let ([t (chat-transcript c)])
                  (transcript-scroll-set!
                   t (max 0 (+ (transcript-scroll t) (* 3 dy)))))
                (invalidate! win))
       'mouse-down (lambda (win x y button clicks)
                     (if (< y (top win))
                         (when (transcript-press! (chat-transcript c)
                                                  x y button clicks #f)
                           (invalidate! win))
                         ((ui 'mouse-down) win x y button clicks)))
       'mouse-move (lambda (win x y)
                     (when (transcript-drag! (chat-transcript c) x y)
                       (invalidate! win))
                     ((ui 'mouse-move) win x y))
       'mouse-up (lambda (win x y button)
                   (transcript-release! (chat-transcript c) x y button)
                   ((ui 'mouse-up) win x y button))
       'key (lambda (win key mods)
              (cond
                [(and (eq? key 'escape) (chat-busy? c)) (chat-stop! c)]
                [(and (equal? mods '(ctrl)) (eqv? key #\l))
                 (chat-new! c)]
                [(and (memq 'ctrl mods) (memq 'shift mods)
                      (eqv? key #\c))
                 (let ([s (transcript-selection (chat-transcript c))])
                   (unless (string=? s "") (clipboard-set! s)))]
                [else ((ui 'key) win key mods)]))
       'text (ui 'text)
       'frame (ui 'frame)
       'close (lambda (win)
                (chat-open?-set! c #f)
                (when (chat-busy? c) (chat-stop! c))))))

  ;; The app's icon: a speech bubble with a lambda in it.
  (define (chat-draw-icon x y s flags)
    (define (ink k) (ui-icon-ink flags k))
    (ui-icon-grid (x y s)
      (fill-box 2 3 20 14 (ink (alpha 'accent 0.18)) 4)
      (stroke-box 2 3 20 14 (ink 'accent) 1.75 4)
      (draw-line 7 17 5 21 (ink 'accent) 1.75)
      (draw-line 5 21 11 17 (ink 'accent) 1.75)
      (draw-line 9 7 15 14 (ink 'accent) 1.75)
      (draw-line 12 10.5 9 14 (ink 'accent) 1.75)
      (fill-circle 18 7 1.5 (ink 'accent))))

  (define-app (chat) "Chat" 'icon chat-draw-icon
    (let ([existing (find-window 'chat)])
      (if existing
          (begin (focus-window! existing) existing)
          (chat-open-window))))

  ;; A reload of this library gives an open chat its handlers anew, so that
  ;; a change to the chat shows in its window at once.
  (at-load
   (let ([win (find-window 'chat)])
     (when win
       (let loop ([hs (chat-handlers (window-ref win 'state))])
         (unless (null? hs)
           (window-on! win (car hs) (cadr hs))
           (loop (cddr hs))))))))
