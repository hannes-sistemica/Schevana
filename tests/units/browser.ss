;;; tests/units/browser.ss — the Browser demo, with a stand-in for Ladybird's
;;; bridge (tests/bridge.ss) that speaks its protocol and keeps what it is
;;; sent.

(test-demos! 'browser)

(define browser-test-log (string-append out-dir "/bridge.log"))

(define (browser-test-sent)
  (if (file-exists? browser-test-log)
      (call-with-input-file browser-test-log
        (lambda (p)
          (let loop ([acc '()])
            (let ([l (get-line p)])
              (if (eof-object? l) (reverse acc) (loop (cons l acc)))))))
      '()))

(define (browser-test-bridge!)
  (when (file-exists? browser-test-log) (delete-file browser-test-log))
  (putenv "SCHEVANA_LADYBIRD_BRIDGE"
          (let ([cmd (test-chez '() (string-append *schevana-root*
                                                   "/tests/bridge.ss")
                                browser-test-log)])
            (substring cmd 5 (string-length cmd)))))

(browser-test-bridge!)
(let ([win (browser)])
  (check "a Browser window starts the bridge, gives it the page's size, \
          then loads its first page"
         (test-wait 5000
                    (lambda ()
                      (let ([sent (browser-test-sent)])
                        (and (= (length sent) 2)
                             (string-prefix? "size " (car sent))
                             (string=? (cadr sent)
                                       "load https://ladybird.org"))))))
  (check "the page's frame becomes the window's pixmap, and its title and \
          URL come with it"
         (and (test-wait 5000 (lambda () (window-ref win 'pixmap)))
              (equal? (window-ref win 'pixmap-size) '(4 . 3))
              (equal? (window-ref win 'title) "Page https://ladybird.org")
              (equal? (window-ref win 'address) "https://ladybird.org")))
  (check "a press on the page, typing and keys go to the bridge, the press \
          in device pixels and a key by Ladybird's name for it"
         (let-values ([(x y w h) (content-rect win)])
           (focus-window! win)
           (inject! `(mouse-move ,(+ x 100) ,(+ y 200))
                    `(mouse-down ,(+ x 100) ,(+ y 200) left 1)
                    `(mouse-up ,(+ x 100) ,(+ y 200) left)
                    '(text "a")
                    '(key-down left ())
                    '(key-down return ()))
           (test-wait 3000
                      (lambda ()
                        (let* ([sent (browser-test-sent)]
                               [s (screen-scale)]
                               [top (+ (ui-control-height) 12)])
                          (and (member (format "down ~a ~a 1 1 0 1"
                                               (exact (round (* s 100)))
                                               (exact
                                                (round (* s (- 200 top)))))
                                       sent)
                               (member "text 97 0" sent)
                               (member "key down Left 0" sent)
                               (member "key down Return 0" sent)))))))
  (check "typing in the address field goes to the field, and Return loads \
          what it holds"
         (let-values ([(x y w h) (content-rect win)])
           (inject! `(mouse-down ,(+ x 300) ,(+ y 12) left 1)
                    `(mouse-up ,(+ x 300) ,(+ y 12) left))
           (steps 2)
           (window-set! win 'address "")
           (steps 2)
           (inject! '(text "example.org") '(key-down return ()))
           (and (test-wait 3000
                           (lambda ()
                             (member "load example.org" (browser-test-sent))))
                (not (exists (lambda (l) (string-prefix? "up 300" l))
                             (browser-test-sent))))))
  (close-window! win))

;; Runs thunk in a process, as a REPL or the chat's agent runs what it is
;; given, and returns what it returned, or 'none if it hasn't within 5 s.
(define (browser-test-run thunk)
  (let ([result 'none])
    (spawn "browser test" (lambda () (set! result (thunk))))
    (test-wait 5000 (lambda () (not (eq? result 'none))))
    result))

(browser-test-bridge!)
(let ([win (browser)])
  (test-wait 5000 (lambda () (not (window-ref win 'loading))))
  (check "a program goes to a page, waiting until it has loaded, and reads \
          its URL, title and text"
         (and (equal? (browser-test-run (lambda () (browser-go! "example.org")))
                      "example.org")
              (equal? (browser-url) "example.org")
              (equal? (browser-title) "Page example.org")
              (equal? (browser-test-run browser-text) "Text of example.org")))
  (check "a program runs a script in the page, and gets its value back"
         (equal? (browser-test-run (lambda () (browser-js "document.title")))
                 "document.title"))
  (check "a script that the page never answers gives #f, once its time is up"
         (not (browser-test-run (lambda () (browser-js "silent" 300)))))
  (check "a program clicks, types, presses a key and scrolls, in the page's \
          pixels"
         (begin
           (browser-test-run
            (lambda ()
              (browser-click! 40 50)
              (browser-type! "hi")
              (browser-key! 'return)
              (browser-scroll! 300)
              #t))
           (test-wait 3000
                      (lambda ()
                        (let ([sent (browser-test-sent)])
                          (for-all (lambda (l) (member l sent))
                                   '("move 40 50 0 0" "down 40 50 1 1 0 1"
                                     "up 40 50 1 0 0" "text 104 0" "text 105 0"
                                     "key down Return 0" "key up Return 0"
                                     "wheel 10 10 0 300 0")))))))
  (close-window! win))

(putenv "SCHEVANA_LADYBIRD_BRIDGE"
        (string-append out-dir "/no-such-bridge"))
(let ([win (browser)])
  (check "with no bridge, the window says what is missing"
         (test-wait 3000 (lambda () (window-ref win 'gone))))
  (close-window! win))
