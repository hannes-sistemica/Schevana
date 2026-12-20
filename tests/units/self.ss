;;; tests/units/self.ss — the world changing its own code: a definition
;;; found and shown, a change written to the user's copy of a library and
;;; reloaded, shown against the tree's, undone, one whose reload fails
;;; undone at once, and an open chat taking its new code.

(define self-test-home (string-append out-dir "/self-home"))
(system (string-append "rm -rf " (test-sh-word self-test-home)))
(set! *self-home* self-test-home)
(add-library-directory! (string-append self-test-home "/lib"))

(define self-test-chat '(schevana apps chat))
(define self-test-tree
  (string-append *schevana-root* "/schevana/apps/chat.sls"))
(define self-test-copy
  (string-append self-test-home "/lib/schevana/apps/chat.sls"))
(define (self-test-text file) (call-with-input-file file get-string-all))
(define self-test-tree-text (self-test-text self-test-tree))

(define self-test-said "; a new conversation")
(define self-test-changed "; a new conversation, as changed")

;; What the chat's transcript shows after Ctrl+L there.
(define (self-test-renew! win)
  (focus-window! win)
  (inject! '(key-down #\l (ctrl)))
  (steps 2)
  (map cdr (transcript-lines (chat-transcript (window-ref win 'state)))))

(define (self-test-fails? thunk)
  (guard (c [#t #t]) (thunk) #f))

(check "self-source prints where a name is defined, with the definition's \
        lines numbered as the file numbers them"
       (let* ([found #f]
              [out (with-output-to-string
                     (lambda () (set! found (self-source 'chat-status-text))))]
              [line (let loop ([ls (string-split self-test-tree-text
                                                 #\newline)]
                               [n 1])
                      (if (string-contains-ci? (car ls)
                                               "(define (chat-status-text c)")
                          n
                          (loop (cdr ls) (+ n 1))))])
         (and (equal? found (list self-test-chat))
              (string-contains-ci? out "schevana/apps/chat.sls")
              (string-contains-ci?
               out (format "~5d│  (define (chat-status-text c)" line))
              (string-contains-ci? out "(llm-model))])))"))))

(check "self-grep prints the lines that hold a text, numbered, and counts \
        them"
       (let* ([n #f]
              [out (with-output-to-string
                     (lambda ()
                       (set! n (self-grep self-test-chat
                                          "(DEFINE (CHAT-STATUS-TEXT"))))])
         (and (= n 1)
              (string-contains-ci? out "│  (define (chat-status-text c)"))))

(check "self-source raises for a name nothing defines"
       (self-test-fails? (lambda () (self-source 'self-test-nowhere))))

(check "self-change! refuses text that doesn't occur, or occurs more than \
        once, or a change that doesn't read, and writes nothing"
       (and (self-test-fails?
             (lambda () (self-change! self-test-chat "no such text" "x")))
            (self-test-fails?
             (lambda () (self-change! self-test-chat "(define" "x")))
            (self-test-fails?
             (lambda () (self-change! self-test-chat self-test-said
                                      "\"; a new (conversation")))
            (not (file-exists? self-test-copy))))

(check "self-change! refuses a library of core0's, which can't change while \
        the world runs"
       (self-test-fails?
        (lambda () (self-change! '(schevana core0 window) "(define" "x"))))

(let ([win (begin
             (when (file-exists? *chat-file*) (delete-file *chat-file*))
             (chat))])
  (check "a change goes to the user's copy of the library, the tree's stays, \
          and the open chat runs the new code at once"
         (begin
           (with-output-to-string
             (lambda () (self-change! self-test-chat self-test-said
                                      self-test-changed)))
           (and (file-exists? self-test-copy)
                (string-contains-ci? (self-test-text self-test-copy)
                                     self-test-changed)
                (string=? (self-test-text self-test-tree) self-test-tree-text)
                (member self-test-changed (self-test-renew! win)))))

  (check "self-diff prints the lines the copy changes, and self-changes \
          names the library with its change to undo"
         (let ([diff (with-output-to-string
                       (lambda () (self-diff self-test-chat)))]
               [listed #f])
           (and (string-contains-ci?
                 diff (format "-      (chat-show! c 'info ~s)))"
                              self-test-said))
                (string-contains-ci?
                 diff (format "+      (chat-show! c 'info ~s)))"
                              self-test-changed))
                (string-contains-ci? (with-output-to-string
                                       (lambda ()
                                         (set! listed (self-changes))))
                                     "changes to undo: 1")
                (equal? listed (list self-test-chat)))))

  (check "a change whose reload fails is undone, and the chat still runs the \
          code it ran"
         (and (self-test-fails?
               (lambda ()
                 (with-output-to-string
                   (lambda ()
                     (self-change! self-test-chat
                                   "(define (chat-busy? c)"
                                   "(define chat-broken (car '()))
  (define (chat-busy? c)")))))
              (not (string-contains-ci? (self-test-text self-test-copy)
                                        "chat-broken"))
              (equal? (car (last-pair (self-test-renew! win)))
                      self-test-changed)))

  (check "self-undo! puts the tree's code back: the copy is gone, with what \
          was compiled from it, and the open chat runs the tree's code again"
         (let ([object (string-append (path-root self-test-copy) ".so")])
           (call-with-output-file object (lambda (p) (display "x" p))
             'replace)
           (with-output-to-string (lambda () (self-undo! self-test-chat)))
           (and (not (file-exists? self-test-copy))
                (not (file-exists? object))
                (equal? (with-output-to-string
                          (lambda () (self-changes)))
                        "")
                (self-test-fails? (lambda () (self-undo! self-test-chat)))
                (let ([lines (self-test-renew! win)])
                  (equal? (car (last-pair lines)) self-test-said)))))
  (close-window! win))
