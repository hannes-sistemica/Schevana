;;; (demo browser) — web pages in a Schevana window, rendered by Ladybird:
;;; the window runs ladybird/bridge.cpp's program (schevana-bridge), one of
;;; Ladybird's web views without a window of its own, and shows its frames.
;;; What happens in the window (the pointer, the wheel, keys, typing) goes
;;; to the page, in the device pixels the page is drawn in.
;;;
;;; The bridge is SCHEVANA_LADYBIRD_BRIDGE, or schevana-bridge on the PATH;
;;; ladybird/build.sh builds it in a Ladybird checkout. A thread of the
;;; window's own reads what the bridge says and hands it to core1, the
;;; newest frame only, so that a slow world never piles frames up.

(library (demo browser)
  (export browser)
  (import (chezscheme) (schevana core)
          (only (schevana kits pixmap) make-pixmap pixmap-draw pixmap-rows!)
          (only (schevana kits text) text-draw-centered)
          (only (schevana kits ui) make-ui ui-begin! ui-button
                ui-control-height ui-end! ui-focused ui-handlers ui-icon-grid
                ui-icon-ink ui-text-field))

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
    '((left . "ArrowLeft") (right . "ArrowRight") (up . "ArrowUp")
      (down . "ArrowDown") (return . "Enter") (backspace . "Backspace")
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
    (browser-say! win (string-append "load " text)))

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
      [(string=? kind "LOAD") (window-set! win 'loading #f)]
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

  (define (browser-start! win)
    (guard (e [#t (window-set! win 'gone #t)])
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
         (text-draw-centered 0 top w (- h top)
                             (format "no Ladybird here: ~a didn't start \
                                      (ladybird/build.sh builds it)"
                                     (browser-bridge))
                             'text-dim 'ui)]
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
        'draw (lambda (win w h) (browser-draw win w h))
        'mouse-move (lambda (win x y)
                      (if (page? y)
                          (let-values ([(px py) (browser-point x y)])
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
                 (browser-say! win (format "wheel 10 10 ~a ~a 0"
                                           (* -40 dx) (* -40 dy))))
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
