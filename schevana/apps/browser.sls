;;; (schevana apps browser) — web pages in a window, rendered by Ladybird:
;;; the window runs ladybird/bridge.cpp's program (schevana-bridge), one of
;;; Ladybird's web views without a window of its own, and shows its frames.
;;; What happens in the window (the pointer, the wheel, keys, typing) goes
;;; to the page, in the device pixels the page is drawn in.
;;;
;;; The bridge is SCHEVANA_LADYBIRD_BRIDGE, or schevana-bridge on the PATH;
;;; ladybird/build.sh builds it in a Ladybird checkout. A thread of the
;;; window's own reads what the bridge says and hands it to core1, the
;;; newest frame only, so that a slow world never piles frames up.
;;;
;;; A program drives the page as a person would, and reads it, from a
;;; process (a REPL's, an agent's): each of these acts on the Browser
;;; window, which it opens if there is none, and waits for what it asks.
;;;
;;;   (browser-go! "https://ladybird.org")   ; loads, waits; => its URL
;;;   (browser-text)                          ; the page's text
;;;   (browser-js "document.title")           ; => "Ladybird"
;;;
;;; browser-go!, browser-text and browser-js take a last argument, the ms
;;; they may wait (30 s for a load, 10 s for an answer), and give #f once
;;; that has passed.
;;;   (browser-click! 100 200)                ; in the page's pixels
;;;   (browser-type! "hello") (browser-key! 'return)
;;;   (browser-scroll! 300) (browser-back!) (browser-url) (browser-title)

(library (schevana apps browser)
  (export browser browser-back! browser-click! browser-forward! browser-go!
          browser-js browser-key! browser-reload! browser-scroll!
          browser-text browser-title browser-type! browser-url)
  (import (chezscheme)
          (only (schevana core) after alpha define-app define-worklet
                draw-line draw-polyline fill-box fill-circle find-window
                open-window post-core1! proc-wait screen-scale stroke-circle
                window-content-size window-ref window-set!)
          (only (schevana base) library-layer platform-web? string-split)
          (only (schevana kits pixmap) make-pixmap pixmap-draw pixmap-rows!)
          (only (schevana kits text) text-draw-centered)
          (only (schevana kits ui) make-ui ui-begin! ui-button
                ui-control-height ui-end! ui-focused ui-handlers ui-icon-grid
                ui-icon-ink ui-text-field))

  (library-layer apps)

  (define browser-home "https://ladybird.org")

  (define (browser-bridge)
    (or (getenv "SCHEVANA_LADYBIRD_BRIDGE") "schevana-bridge"))

  ;; A frame's pixels go into the pixmap whole, made opaque: the bridge's
  ;; bytes are B, G, R and A, which is a native ARGB word.
  (define-worklet (browser-copy-rows! y0 y1 bytes frame w)
    (let ([end (fx* 4 (fx* y1 w))])
      (do ([i (fx* 4 (fx* y0 w)) (fx+ i 4)]) ((fx= i end))
        (bytevector-u32-native-set!
         bytes i (fxior #xff000000 (bytevector-u32-native-ref frame i))))))

  ;; The page's place in the window, below the toolbar.
  (define (browser-top) (+ (ui-control-height) 12))

  (define (browser-say! win line)
    (let ([to (window-ref win 'to)])
      (when to
        (guard (e [#t (window-set! win 'to #f)])
          (put-bytevector to (string->utf8 (string-append line "\n")))
          (flush-output-port to)))))

  (define (browser-mods mods)
    (+ (if (memq 'alt mods) 1 0) (if (memq 'ctrl mods) 2 0)
       (if (memq 'shift mods) 4 0) (if (memq 'super mods) 8 0)))

  (define browser-key-names
    '((left . "Left") (right . "Right") (up . "Up")
      (down . "Down") (return . "Return") (backspace . "Backspace")
      (tab . "Tab") (escape . "Escape") (delete . "Delete") (home . "Home")
      (end . "End") (page-up . "PageUp") (page-down . "PageDown")
      (insert . "Insert")))

  (define (browser-button-bit button)
    (case button [(left) 1] [(right) 2] [(middle) 4] [else 0]))

  ;; A point of the window's, as the page's device pixels.
  (define (browser-point x y)
    (let ([s (screen-scale)])
      (values (exact (round (* s x)))
              (exact (round (* s (- y (browser-top))))))))

  (define (browser-load! win text)
    (window-set! win 'address text)
    (window-set! win 'loading #t)
    (browser-say! win (string-append "load " text)))

  ;; Hands the answer to the request id to whoever waits for it.
  (define (browser-answer! win id value)
    (let ([waiting (assoc id (window-ref win 'asked))])
      (when waiting
        (window-set! win 'asked (remq waiting (window-ref win 'asked)))
        ((cdr waiting) value))))

  ;; A value the page's console gave, as Scheme has it: a number, a
  ;; boolean, a string, null or undefined (symbols), or (object CLASS).
  (define (browser-value type text)
    (cond [(string=? type "number") (or (string->number text) text)]
          [(string=? type "boolean") (string=? text "true")]
          [(string=? type "null") 'null]
          [(string=? type "undefined") 'undefined]
          [(string=? type "object") (list 'object text)]
          [else text]))

  ;; Takes a message the bridge sent, on core1.
  (define (browser-message! win kind data)
    (cond
      [(string=? kind "FRAM")
       (let* ([w (bytevector-u32-native-ref data 0)]
              [h (bytevector-u32-native-ref data 4)]
              [frame (let ([b (make-bytevector (* 4 w h))])
                       (bytevector-copy! data 8 b 0 (* 4 w h))
                       b)]
              [pm (let ([old (window-ref win 'pixmap)])
                    (if (and old (equal? (window-ref win 'pixmap-size)
                                         (cons w h)))
                        old
                        (begin (window-set! win 'pixmap-size (cons w h))
                               (make-pixmap w h))))])
         (pixmap-rows! pm 0 h browser-copy-rows! frame w)
         (window-set! win 'pixmap pm))]
      [(string=? kind "TITL")
       (window-set! win 'title (utf8->string data))]
      [(string=? kind "URL_")
       (window-set! win 'address (utf8->string data))]
      [(string=? kind "LOAD")
       (window-set! win 'loading #f)
       (browser-answer! win 'load (window-ref win 'address))]
      [(string=? kind "PTXT")
       (let* ([text (utf8->string data)]
              [nl (let loop ([i 0])
                    (cond [(= i (string-length text)) i]
                          [(char=? (string-ref text i) #\newline) i]
                          [else (loop (+ i 1))]))])
         (browser-answer! win (string->number (substring text 0 nl))
                          (if (< nl (string-length text))
                              (substring text (+ nl 1) (string-length text))
                              "")))]
      [(string=? kind "JSRS")
       (let ([parts (string-split (utf8->string data) #\tab)])
         (when (>= (length parts) 2)
           (browser-answer!
            win (string->number (car parts))
            (browser-value (cadr parts)
                           (if (> (length parts) 2)
                               (apply string-append
                                      (cons (caddr parts)
                                            (map (lambda (p)
                                                   (string-append "\t" p))
                                                 (cdddr parts))))
                               "")))))]
      [(string=? kind "CURS")
       (window-set! win 'cursor
                    (let ([name (utf8->string data)])
                      (cond [(string=? name "pointer") 'hand]
                            [(string=? name "text") 'ibeam]
                            [else 'arrow])))]))

  ;; Reads the bridge's messages on a thread of its own: each kind of
  ;; message is handed to core1 as it comes, but a frame only while none is
  ;; on its way there, the newest one replacing what waits.
  (define (browser-read! win from)
    (let ([waiting (box #f)])
      (fork-thread
       (lambda ()
         (let loop ()
           (let ([head (get-bytevector-n from 8)])
             (if (or (eof-object? head) (< (bytevector-length head) 8))
                 (post-core1! (lambda () (window-set! win 'gone #t)))
                 (let* ([kind (utf8->string (bytevector-copy head))]
                        [kind (substring kind 0 4)]
                        [n (bytevector-u32-native-ref head 4)]
                        [data (if (= n 0) (make-bytevector 0)
                                  (get-bytevector-n from n))])
                   (if (string=? kind "FRAM")
                       (let ([was (unbox waiting)])
                         (set-box! waiting data)
                         (unless was
                           (post-core1!
                            (lambda ()
                              (let ([d (unbox waiting)])
                                (set-box! waiting #f)
                                (when d (browser-message! win "FRAM" d)))))))
                       (post-core1!
                        (lambda () (browser-message! win kind data))))
                   (loop)))))))))

  ;; A page in a browser can't start the bridge, a program of the machine's:
  ;; there the window says so.
  (define (browser-start! win)
    (guard (e [#t (window-set! win 'gone #t)])
      (when (platform-web?) (raise 'web))
      (let-values ([(to from errors pid)
                    (open-process-ports (format "exec ~a 2>/dev/null"
                                                (browser-bridge))
                                        (buffer-mode block) #f)])
        (window-set! win 'to to)
        (browser-read! win from)
        (browser-sized! win)
        (browser-load! win (window-ref win 'address)))))

  ;; Tells the bridge the page's size in device pixels, when it changes.
  (define (browser-sized! win)
    (let-values ([(w h) (window-content-size win)])
      (let* ([s (screen-scale)]
             [size (cons (max 1 (exact (round (* s w))))
                         (max 1 (exact (round (* s (- h (browser-top)))))))])
        (unless (equal? size (window-ref win 'page-size))
          (window-set! win 'page-size size)
          (browser-say! win (format "size ~a ~a" (car size) (cdr size)))))))

  (define (browser-draw win w h)
    (let ([ui (window-ref win 'ui)] [ch (ui-control-height)]
          [top (browser-top)] [pm (window-ref win 'pixmap)])
      (browser-sized! win)
      (fill-box 0 0 w h 'bg-0)
      (cond
        [(window-ref win 'gone)
         (let ([mid (+ top (quotient (- h top) 2))])
           (text-draw-centered 0 (- mid 24) w 24
                               (if (platform-web?)
                                   "The Browser needs Schevana on your own \
                                    machine."
                                   "No Ladybird here: its bridge didn't start.")
                               'text-dim 'ui)
           (text-draw-centered 0 mid w 24
                               (if (platform-web?)
                                   "A page in a browser can't run Ladybird \
                                    beside it."
                                   "Set SCHEVANA_LADYBIRD_BRIDGE, or build it \
                                    with ladybird/build.sh.")
                               'text-faint 'ui))]
        [pm (pixmap-draw pm 0 top w (- h top))]
        [else (text-draw-centered 0 top w (- h top) "Loading…" 'text-faint
                                  'ui)])
      (ui-begin! ui)
      (ui-button ui 'back 6 6 32 ch "‹" (lambda () (browser-say! win "back"))
                 'tip "Back")
      (ui-button ui 'forward 42 6 32 ch "›"
                 (lambda () (browser-say! win "forward")) 'tip "Forward")
      (ui-button ui 'reload 78 6 32 ch "↻"
                 (lambda () (browser-say! win "reload")) 'tip "Reload")
      (ui-text-field ui 'address 116 6 (- w 122) ch (window-ref win 'address)
                     (lambda (v) (window-set! win 'address v))
                     'on-enter (lambda ()
                                 (browser-load! win (window-ref win 'address))))
      (ui-end! ui w h)))

  (define (browser-open url)
    (let* ([ui (make-ui)]
           [on (ui-handlers ui)]
           [ui-on (lambda (name) (cadr (memq name on)))]
           [page? (lambda (y) (>= y (browser-top)))])
      (apply open-window "Browser"
        'size '(900 . 640)
        'address url 'pixmap #f 'to #f 'gone #f 'page-size #f
        'asked '() 'next-id 0 'pointer #f 'loading #t
        'draw (lambda (win w h) (browser-draw win w h))
        'mouse-move (lambda (win x y)
                      (if (page? y)
                          (let-values ([(px py) (browser-point x y)])
                            (window-set! win 'pointer (cons px py))
                            (browser-say! win (format "move ~a ~a ~a 0" px py
                                                      (window-ref win
                                                                  'buttons))))
                          ((ui-on 'mouse-move) win x y)))
        'mouse-down (lambda (win x y button clicks)
                      (if (page? y)
                          (let-values ([(px py) (browser-point x y)])
                            (window-set! win 'buttons
                                         (browser-button-bit button))
                            (browser-say! win (format "down ~a ~a ~a ~a 0 ~a"
                                                      px py
                                                      (browser-button-bit
                                                       button)
                                                      (window-ref win 'buttons)
                                                      clicks)))
                          ((ui-on 'mouse-down) win x y button clicks)))
        ;; a release goes where its press went: to the page, or the toolbar
        'mouse-up (lambda (win x y button)
                    (if (> (window-ref win 'buttons) 0)
                        (let-values ([(px py) (browser-point x y)])
                          (window-set! win 'buttons 0)
                          (browser-say! win (format "up ~a ~a ~a 0 0" px py
                                                    (browser-button-bit
                                                     button))))
                        ((ui-on 'mouse-up) win x y button)))
        'wheel (lambda (win dx dy)
                 (let ([at (or (window-ref win 'pointer) '(10 . 10))])
                   (browser-say! win (format "wheel ~a ~a ~a ~a 0"
                                             (car at) (cdr at)
                                             (* -40 dx) (* -40 dy)))))
        'key (lambda (win key mods)
               (let ([name (assq key browser-key-names)])
                 (cond
                   [(eq? (ui-focused ui) 'address) ((ui-on 'key) win key mods)]
                   [name (browser-say! win (format "key down ~a ~a" (cdr name)
                                                   (browser-mods mods)))
                         (browser-say! win (format "key up ~a ~a" (cdr name)
                                                   (browser-mods mods)))]
                   [else ((ui-on 'key) win key mods)])))
        'text (lambda (win s)
                (if (eq? (ui-focused ui) 'address)
                    ((ui-on 'text) win s)
                    (string-for-each
                     (lambda (c)
                       (browser-say! win
                                     (format "text ~a 0" (char->integer c))))
                     s)))
        'frame (ui-on 'frame)
        'open (lambda (win) (browser-start! win))
        'close (lambda (win)
                 (let ([to (window-ref win 'to)])
                   (when to (guard (e [#t #f]) (close-port to)))))
        'buttons 0
        (list 'ui ui))))

;;; ---------------------------------------------------------------- a program's
  ;;; The page, driven and read from a process.

  ;; How long a load and an answer may take, by default.
  (define browser-load-ms 30000)
  (define browser-answer-ms 10000)

  ;; The Browser window, opened if there is none.
  (define (browser-window)
    (let ([win (or (find-window 'browser) (browser))])
      (when (window-ref win 'gone)
        (errorf 'browser "no Ladybird here: ~a didn't start" (browser-bridge)))
      win))

  ;; Says line (made from a request id by make-line) to the bridge, and
  ;; waits until the answer to that id comes, or ms pass (then #f).
  (define (browser-ask! win make-line ms)
    (proc-wait 'browser
      (lambda (done)
        (let ([id (+ 1 (window-ref win 'next-id))] [over #f])
          (define (finish value)
            (unless over
              (set! over #t)
              (done value)))
          (window-set! win 'next-id id)
          (window-set! win 'asked (cons (cons id finish)
                                        (window-ref win 'asked)))
          (browser-say! win (make-line id))
          (after ms (lambda () (browser-answer! win id #f)))))))

  ;; Says line, then waits until the page has loaded, or ms pass; returns
  ;; the page's URL, or #f.
  (define (browser-say-and-load! win line ms)
    (proc-wait 'browser
      (lambda (done)
        (let ([over #f])
          (define (finish value)
            (unless over (set! over #t) (done value)))
          (window-set! win 'asked (cons (cons 'load finish)
                                        (remp (lambda (a) (eq? (car a) 'load))
                                              (window-ref win 'asked))))
          (line)
          (after ms (lambda () (browser-answer! win 'load #f)))))))

  (define (browser-go! url . ms)
    (let ([win (browser-window)])
      (browser-say-and-load! win (lambda () (browser-load! win url))
                             (if (pair? ms) (car ms) browser-load-ms))))

  (define (browser-back!)
    (let ([win (browser-window)])
      (browser-say-and-load! win (lambda () (browser-say! win "back"))
                             browser-load-ms)))

  (define (browser-forward!)
    (let ([win (browser-window)])
      (browser-say-and-load! win (lambda () (browser-say! win "forward"))
                             browser-load-ms)))

  (define (browser-reload!)
    (let ([win (browser-window)])
      (browser-say-and-load! win (lambda () (browser-say! win "reload"))
                             browser-load-ms)))

  (define (browser-url) (window-ref (browser-window) 'address))
  (define (browser-title) (window-ref (browser-window) 'title))

  ;; The page's text, as its reader would have it.
  (define (browser-text . ms)
    (let ([win (browser-window)])
      (browser-ask! win (lambda (id) (format "pagetext ~a" id))
                    (if (pair? ms) (car ms) browser-answer-ms))))

  ;; Runs code in the page, as its console would, and returns its value
  ;; (browser-value). An object comes as (object CLASS): JSON.stringify
  ;; gives its contents.
  (define (browser-js code . ms)
    (let ([win (browser-window)]
          [line (apply string-append
                       (map (lambda (c) (if (char=? c #\newline) "\\n"
                                            (string c)))
                            (string->list code)))])
      (browser-ask! win (lambda (id) (format "js ~a ~a" id line))
                    (if (pair? ms) (car ms) browser-answer-ms))))

  ;; A press and release of the primary button at x, y, in the page's
  ;; pixels.
  (define (browser-click! x y)
    (let ([win (browser-window)])
      (browser-say! win (format "move ~a ~a 0 0" x y))
      (browser-say! win (format "down ~a ~a 1 1 0 1" x y))
      (browser-say! win (format "up ~a ~a 1 0 0" x y))))

  (define (browser-type! text)
    (let ([win (browser-window)])
      (string-for-each
       (lambda (c) (browser-say! win (format "text ~a 0" (char->integer c))))
       text)))

  ;; A key by Schevana's name for it (return, left, ...) or Ladybird's.
  (define (browser-key! key)
    (let ([win (browser-window)]
          [name (cond [(assq key browser-key-names) => cdr]
                      [(symbol? key) (symbol->string key)]
                      [else key])])
      (browser-say! win (format "key down ~a 0" name))
      (browser-say! win (format "key up ~a 0" name))))

  ;; Scrolls the page by dy pixels (down when positive), where the pointer
  ;; was last, or near the top left.
  (define (browser-scroll! dy)
    (let* ([win (browser-window)]
           [at (or (window-ref win 'pointer) '(10 . 10))])
      (browser-say! win (format "wheel ~a ~a 0 ~a 0" (car at) (cdr at) dy))))

  ;; The app's icon: a globe, its meridian and its equator.
  (define (browser-draw-icon x y s flags)
    (define (ink c) (ui-icon-ink flags c))
    (ui-icon-grid (x y s)
      (fill-circle 12 12 9 (ink (alpha 'accent 0.18)))
      (stroke-circle 12 12 9 (ink 'accent) 1.75)
      (draw-line 3 12 21 12 (ink 'accent) 1.25)
      (draw-polyline '((12 . 3) (8 . 8) (8 . 16) (12 . 21)) (ink 'accent) 1.25)
      (draw-polyline '((12 . 3) (16 . 8) (16 . 16) (12 . 21)) (ink 'accent)
                     1.25)))

  (define-app (browser) "Browser" 'icon browser-draw-icon
    (browser-open browser-home)))
