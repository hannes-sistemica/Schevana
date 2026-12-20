;;; tests/units/desktop.ss — the desktop's own behavior (desktop/): the
;;; launcher that F1 opens, as a menu or as the app grid, the desktop's
;;; right-click menu, F11, the app's icon, a taskbar button's window menu,
;;; the desktop entry, and the apps' icons in the launcher and the taskbar.

;; Life, whose window the launcher opens.
(test-demos! 'life)

(check "F1 opens the launcher; typing narrows it, and Return starts the \
        app it leaves"
       (begin
         (test-press! 'f1)
         (steps 1)
         (let ([open? (launcher-open?)])
           (test-type! "lif")
           (steps 1)
           (test-press! 'return)
           (steps 2)
           (let ([life (find-window 'life)])
             (when life (close-window! life))
             (and open? life (not (launcher-open?)) #t)))))

;; Right-clicks the desktop at (x, y) and chooses the menu's entry named
;; title.
(define (desktop-test-launch! x y title)
  (inject! `(mouse-move ,x ,y) `(mouse-down ,x ,y right 1)
           `(mouse-up ,x ,y right))
  (steps 2)
  (when (launcher-open?)
    (menu-activate!
     (list-index (lambda (e) (and (pair? e) (string=? (car e) title)))
                 (menu-entries *menu*)))
    (steps 2)))

(check "an app picked from the desktop's right-click menu opens where the \
        click was, and near the screen's edge stays on it, above the \
        taskbar"
       (begin
         (desktop-test-launch! 700 400 "Clock")
         (let* ([c (find-window 'clock)]
                [there (and c (= (window-x c) 700) (= (window-y c) 400))])
           (when c (close-window! c))
           (desktop-test-launch! (- (screen-w) 30) (- (screen-h) 60) "Clock")
           (let* ([c (find-window 'clock)]
                  [inside (and c
                               (= (+ (window-x c) (window-w c)) (screen-w))
                               (= (+ (window-y c) (window-h c))
                                  (- (screen-h) (taskbar-height))))])
             (when c (close-window! c))
             (and there inside)))))

(check "F11 switches to full screen and back; the app's icon draws"
       (begin
         (test-press! 'f11)
         (steps 1)
         (let ([full (fullscreen?)])
           (test-press! 'f11)
           (steps 1)
           (and full (not (fullscreen?))
                (bytevector?
                 (drawing->bytes 64 64 1 (lambda () (draw-app-icon 64))))))))

(check "a window minimized from its taskbar button's menu leaves the focus \
        where it was"
       (let* ([a (open-window "Aaa" 'size '(260 . 120) 'pos '(100 . 100))]
              [b (open-window "Bbb" 'size '(260 . 120) 'pos '(500 . 100))])
         (steps 2)
         (let* ([it (cdr (assq a (placed-taskbar-areas)))]
                [x (exact (round (+ (car it) (/ (caddr it) 2))))]
                [y (- (screen-h) (quotient (taskbar-height) 2))])
           (inject! `(mouse-move ,x ,y) `(mouse-down ,x ,y right 1)
                    `(mouse-up ,x ,y right))
           (steps 2)
           (test-press! 'down)   ; from Bind, to Maximize, to Minimize
           (test-press! 'down)
           (steps 1)
           (test-press! 'return)
           (steps 2)
           (let ([ok (and (not (visible? a)) (eq? *focus* b))])
             (for-each close-window! (list a b))
             (steps 1)
             ok))))

;; Install into a scratch folder: XDG_DATA_HOME points into the output
;; folder.
(putenv "XDG_DATA_HOME" (string-append out-dir "/xdg"))
(check "the desktop entry names the window's app id and the icon, and \
        uninstalling removes its files"
       (let* ([files (install-desktop-entry!)]
              [text (call-with-input-file (car files) get-string-all)]
              [ok (and (member (string-append "StartupWMClass=" core0-app-id)
                               (string-split text #\newline))
                       (string-suffix?
                        (string-append "/" core0-app-id ".desktop")
                        (car files))
                       (string-contains-ci? text "Icon=schevana")
                       (file-exists? (cadr files)))])
         (uninstall-desktop-entry!)
         (and ok (not (exists file-exists? files)))))

;; The desktop draws its wallpaper by name at "/": a define there, as a
;; REPL makes it, shows on the next frame.
(check "a draw-wallpaper defined at \"/\" is what the desktop draws"
       (let ([plain (eval 'draw-wallpaper world-env)])
         (for-each close-window! (windows))
         (eval '(define (draw-wallpaper w h) (fill-box 0 0 w h #x336699))
               world-env)
         (invalidate!)
         (steps 1)
         (let ([shown (pixel-at (screen-picture) (quotient *canvas-pw* 2)
                                (quotient *canvas-ph* 2))])
           (eval `(define draw-wallpaper ',plain) world-env)
           (invalidate!)
           (steps 1)
           (= shown (color->pixel #x336699)))))

;;; The app grid: the launcher of a style whose launcher-form is grid.

;; Presses the left button at (x, y) and lets it go.
(define (desktop-test-click! x y)
  (let ([x (exact (round x))] [y (exact (round y))])
    (inject! `(mouse-move ,x ,y) `(mouse-down ,x ,y left 1)
             `(mouse-up ,x ,y left))
    (steps 1)))

;; The center of the area of what in areas.
(define (desktop-test-center what areas)
  (let ([a (assoc what areas)])
    (values (+ (cadr a) (/ (cadddr a) 2))
            (+ (caddr a) (/ (car (cddddr a)) 2)))))

;; The grid's areas as the pointer finds them.
(define (desktop-test-grid-areas)
  (app-grid-areas (length (app-grid-entries)) *app-grid-page*))

;; A grid of two entries a page, side by side, with a dot for each page:
;; places that no font or screen moves.
(define (desktop-test-grid-pages n page)
  (let ([pages (quotient (+ n 1) 2)])
    (append (list (list 'search 100 60 300 30))
            (if (> pages 1)
                (map (lambda (k) (list (cons 'page k) (+ 100 (* k 20)) 600
                                       20 20))
                     (iota pages))
                '())
            (map (lambda (j) (list (+ (* page 2) j) (+ 100 (* j 120)) 200
                                   100 100))
                 (iota (max 0 (min 2 (- n (* page 2)))))))))

;; Runs thunk in a style whose launcher is the grid, laid out by
;; desktop-test-grid-pages, and closes the grid after it.
(define (desktop-test-grid thunk)
  (with-test-styles
   (lambda ()
     (define-style test-grid "Test"
       'launcher-form 'grid
       'app-grid-areas 'desktop-test-grid-pages)
     (set-style! 'test-grid)
     (steps 1)
     (test-finally thunk (lambda () (close-app-grid!) (steps 1))))))

(check "where the style's launcher is the grid, F1 opens the app grid, not \
        a menu, with every app in the order of its title; F1 again closes \
        it, and in another style F1 opens the menu"
       (and (desktop-test-grid
             (lambda ()
               (test-press! 'f1)
               (steps 1)
               (let ([form (launcher-open?)] [menu? (test-menu-open?)]
                     [shown (map car (app-grid-entries))])
                 (test-press! 'f1)
                 (steps 1)
                 (and (eq? form 'grid) (not menu?)
                      (equal? shown (sort string<? (map app-title *apps*)))
                      (not (launcher-open?))))))
            (begin
              (test-press! 'f1)
              (steps 1)
              (let ([form (launcher-open?)])
                (close-menu!)
                (steps 1)
                (eq? form 'menu)))))

(check "typing narrows the grid to the apps whose titles hold the text, \
        finds the desktop's actions too, and Return opens the first entry \
        it shows, closing the grid"
       (desktop-test-grid
        (lambda ()
          (toggle-launcher!)
          (test-type! "quit")
          (steps 1)
          (let ([quit (map car (app-grid-entries))]
                [app? (cadr (car (app-grid-entries)))])
            (for-each (lambda (k) (test-press! 'backspace)) (iota 4))
            (test-type! "clock")
            (steps 1)
            (let ([clock (map car (app-grid-entries))])
              (test-press! 'return)
              (steps 2)
              (let ([c (find-window 'clock)])
                (when c (close-window! c))
                (and (member "Quit Schevana" quit)
                     (for-all (lambda (t) (string-contains-ci? t "quit")) quit)
                     (not app?)
                     (equal? (car clock) "Clock")
                     c (not (launcher-open?)) #t)))))))

(check "a click on an entry opens it, and a click where the grid shows \
        nothing, or Escape, closes the grid"
       (desktop-test-grid
        (lambda ()
          (toggle-launcher!)
          (test-type! "clock")
          (steps 1)
          (let-values ([(x y) (desktop-test-center
                               0 (desktop-test-grid-areas))])
            (desktop-test-click! x y))
          (let ([c (find-window 'clock)] [closed? (not (launcher-open?))])
            (when c (close-window! c))
            (toggle-launcher!)
            (steps 1)
            (desktop-test-click! 50 400)
            (let ([empty-closes? (not (launcher-open?))])
              (toggle-launcher!)
              (steps 1)
              (test-press! 'escape)
              (steps 1)
              (and c closed? empty-closes? (not (launcher-open?)) #t))))))

(check "the grid's pages: a click on a page's dot turns to it, Page Down \
        and Page Up turn one page, the arrows choose across pages \
        sideways but not up and down, and a press on a window in the \
        taskbar closes the grid"
       (desktop-test-grid
        (lambda ()
          (define (key! k) (test-press! k) (steps 1))
          (define (now) (list *app-grid-sel* *app-grid-page*))
          (let ([w (open-window "Under" 'size '(200 . 100) 'pos '(600 . 300))]
                [seen '()])
            (define (see!) (set! seen (cons (now) seen)))
            (toggle-launcher!)
            (steps 1)
            (let-values ([(x y) (desktop-test-center
                                 '(page . 1) (desktop-test-grid-areas))])
              (desktop-test-click! x y))
            (see!)
            (key! 'page-up)
            (see!)
            (key! 'page-down)
            (see!)
            (key! 'page-up)
            (key! 'right)   ; the page's first
            (see!)
            (key! 'right)
            (key! 'right)   ; the next page's first
            (see!)
            (key! 'down)    ; a row further on is another page
            (see!)
            (key! 'left)
            (see!)
            (let-values ([(x y) (desktop-test-center w (placed-taskbar-areas))])
              (desktop-test-click! x y))
            (let ([closed? (not (launcher-open?))])
              (close-window! w)
              (printf "  ~s\n" (reverse seen))
              (and (equal? (reverse seen)
                           '((#f 1) (#f 0) (#f 1) (0 0) (2 1) (2 1) (1 0)))
                   closed?))))))

(check "the grid's search field takes the keys' focus, which its caret \
        shows, once it is pressed or typed in, not as the grid opens; it \
        keeps it when what is typed is erased, and a press on it closes \
        nothing"
       (desktop-test-grid
        (lambda ()
          (toggle-launcher!)
          (steps 1)
          (let ([opened *app-grid-search-focus?*])
            (let-values ([(x y) (desktop-test-center
                                 'search (desktop-test-grid-areas))])
              (desktop-test-click! x y))
            (let ([pressed *app-grid-search-focus?*] [open? (launcher-open?)])
              (toggle-launcher!)
              (toggle-launcher!)
              (steps 1)
              (let ([again *app-grid-search-focus?*])
                (test-type! "c")
                (steps 1)
                (let ([typed *app-grid-search-focus?*])
                  (test-press! 'backspace)
                  (steps 1)
                  (let ([erased (list *app-grid-filter*
                                      *app-grid-search-focus?*)])
                    (printf "  ~s\n" (list opened pressed open? again typed
                                           erased))
                    (and (not opened) pressed open? (not again) typed
                         (equal? erased '("" #t)))))))))))

;; Registers an app named name and titled title, as each of the desktop's
;; apps does when it loads after the first frame.
(define (desktop-test-late-app! name title)
  (register-app! name title (lambda () #f) #f))

(check "an app that loads while the launcher is open shows in it at the \
        next frame, one after another: in the menu, among the others by \
        title and filtered as they are, and in the grid"
       (fluid-let ([*apps* *apps*])
         (let ([labels (lambda ()
                         (filter string? (map (lambda (e)
                                                (and (pair? e) (car e)))
                                              (menu-entries *menu*))))])
           (open-launcher! 100 100)
           (steps 1)
           (let ([before (labels)])
             (desktop-test-late-app! 'desktop-test-late "Late Test App")
             (steps 1)
             (let ([after (labels)])
               (test-type! "late")
               (steps 1)
               (let ([typed (labels)])
                 (close-menu!)
                 (steps 1)
                 (let* ([grid (desktop-test-grid
                              (lambda ()
                                (toggle-launcher!)
                                (steps 1)
                                (desktop-test-late-app! 'desktop-test-later
                                                        "Later Test App")
                                (steps 1)
                                (map car (app-grid-entries))))]
                        ;; the apps' titles but the grid's late one
                        [titles (sort string<?
                                      (remove "Later Test App"
                                              (map app-title *apps*)))])
                   (and (not (member "Late Test App" before))
                        (equal? (list-head after (length titles)) titles)
                        (member "Late Test App" typed)
                        (for-all (lambda (t) (string-contains-ci? t "late"))
                                 typed)
                        (member "Later Test App" grid)))))))))

;; The busy marks drawn, each its flags, in a style that keeps them.
(define desktop-test-busy-seen '())
(define (desktop-test-busy x y w h flags ms)
  (set! desktop-test-busy-seen (cons flags desktop-test-busy-seen)))

(check "while the world's apps still load, the top bar's spinner turns right \
        after the launcher, a busy mark on a bar, and the title moves on to \
        make room; once nothing waits or loads, neither"
       (with-test-styles
        (lambda ()
          (define-style test-spinner "Test"
            'ui-draw-busy 'desktop-test-busy)
          (set-style! 'test-spinner)
          (set! desktop-test-busy-seen '())
          (steps 1)
          (let ([plain (placed-topbar-areas)] [idle desktop-test-busy-seen])
            (fluid-let ([*world-later* '("waiting.ss")])
              (invalidate!)
              (steps 1)
              (let* ([loading (placed-topbar-areas)]
                     [drawn desktop-test-busy-seen]
                     [l (assq 'launcher plain)] [s (assq 'loading loading)]
                     [t0 (assq 'title plain)] [t1 (assq 'title loading)])
                (and (null? idle) (not (assq 'loading plain))
                     s (member '(bar) drawn)
                     (= (cadr s) (+ (cadr l) (cadddr l)))
                     (= (cadr t1) (+ (cadr t0) (cadddr s)))
                     (= (+ (cadr t1) (cadddr t1))
                        (+ (cadr t0) (cadddr t0))))))))))

;;; ------------------------------------------------------------------
;;; the apps' icons in the launcher and the taskbar

(define desktop-icon-seen '())
(define-app (desktop-iconed) "Iconed"
  'icon (lambda (x y s flags)
          (set! desktop-icon-seen (cons (list x y s flags) desktop-icon-seen)))
  (open-window "Iconed" 'size '(200 . 100) 'pos '(200 . 200)))

(check "an action added to the launcher shows before Quit, and adding it again \
        replaces it"
       (let ([ran '()])
         (launcher-action-add! "Desktop test"
                               (lambda () (set! ran (cons 1 ran))))
         (launcher-action-add! "Desktop test"
                               (lambda () (set! ran (cons 2 ran))))
         (let* ([es (filter pair? (launcher-items #f))]
                [tail (member "Desktop test" (map car es))])
           ((cdr (assoc "Desktop test" es)))
           (set! *launcher-added* '())
           (and tail (equal? (cdr tail) '("Quit Schevana"))
                (equal? ran '(2))))))

(check "the launcher's menu lists every app with its icon, which draws the \
        app's own"
       (let* ([es (filter pair? (launcher-items #f))]
              [e (find (lambda (e) (equal? (car e) "Iconed")) es)])
         (set! desktop-icon-seen '())
         ((menu-entry-icon e) 1 2 20 '())
         (and (= (length (filter menu-entry-icon es)) (length *apps*))
              (equal? desktop-icon-seen '((1 2 20 ()))))))

;; A window's taskbar button draws its icon 9 in, centered on the bar, at
;; the size of a line of text, dim while the window is minimized (when its
;; title bar, which may show the icon too, isn't drawn).
(let* ([win (desktop-iconed)]
       [drawn (lambda ()
                (set! desktop-icon-seen '())
                (invalidate!)
                (steps 1)
                desktop-icon-seen)])
  (steps 1)
  (let* ([a (cdr (assq win (placed-taskbar-areas)))]
         [s (taskbar-icon-size)]
         [at (lambda (flags)
               (list (+ (car a) 9) (+ (cadr a) (/ (- (cadddr a) s) 2)) s
                     flags))]
         [shown (drawn)])
    (minimize-window! win)
    (let ([minimized (drawn)])
      (close-window! win)
      (check "a taskbar button draws its window's icon, dim while the window \
              is minimized"
             (and (member (at '()) shown)
                  (equal? minimized (list (at '(dim)))))))))
(set! *apps* (remp (lambda (a) (eq? (app-name a) 'desktop-iconed)) *apps*))

;; The status bar reads its segments as its library loads, so the first
;; frames show them; a segment that raises shows as "⚠ name" instead. The
;; library is loaded again from its source (test-library), which reads the
;; segments again as it loads. (In the hacker edition test-library gives
;; the world's library, read when the world booted, so there the check
;; holds by itself.)
(test-library '(schevana desktop status) 'st:)
(check (format "the status bar reads every segment as it loads ~s"
               st:*status-shown*)
       (and (pair? st:*status-shown*)
            (for-all (lambda (s)
                       (not (equal? (cdr s) (format "⚠ ~a" (car s)))))
                     st:*status-shown*)))

;; The icon of a minimized window w, or #f.
(define (desktop-test-icon w)
  (find (lambda (i) (eq? (window-ref i 'icon-for) w)) (windows)))

;; Presses at the middle of window i: button, clicks, then where the
;; pointer goes before the release (dx, dy).
(define (desktop-test-press! i button clicks dx dy)
  (let ([x (+ (window-x i) (quotient (window-w i) 2))]
        [y (+ (window-y i) (quotient (window-h i) 2))])
    (inject! `(mouse-move ,x ,y) `(mouse-down ,x ,y ,button ,clicks)
             `(mouse-move ,(+ x dx) ,(+ y dy))
             `(mouse-up ,(+ x dx) ,(+ y dy) ,button))
    (steps 2)))

(check "with minimize-to icons, a minimized window becomes an icon at the \
        desktop's bottom left, with no taskbar button; a double click opens \
        the window and closes the icon; an icon moved comes back where it \
        was put; closing an icon closes its window; with the taskbar again, \
        an icon closes"
       (begin
         (set-theme! 'minimize-to 'icons)
         (let ([w (open-window "Iconified" 'size '(200 . 100)
                               'pos '(300 . 200))])
           (steps 1)
           (minimize-window! w)
           (steps 2)
           (let* ([i (desktop-test-icon w)]
                  [placed
                   (and i
                        (let-values ([(dx dy dw dh) (desktop-rect)])
                          (and (= (window-x i) (+ dx 8))
                               (= (+ (window-y i) (window-h i) 8)
                                  (+ dy dh)))))]
                  [no-button (and i (not (assq i (taskbar-areas
                                                  (taskbar-height) ""))))])
             (desktop-test-press! i 'left 1 0 0)
             (desktop-test-press! i 'left 2 0 0)
             (let ([opened (and (eq? (window-state w) 'normal)
                                (not (desktop-test-icon w)))])
               (minimize-window! w)
               (steps 2)
               (desktop-test-press! (desktop-test-icon w) 'left 1 40 -30)
               (let* ([i (desktop-test-icon w)]
                      [moved (cons (window-x i) (window-y i))])
                 (focus-window! w)
                 (steps 2)
                 (minimize-window! w)
                 (steps 2)
                 (let ([back (let ([i (desktop-test-icon w)])
                               (cons (window-x i) (window-y i)))])
                   (close-window! (desktop-test-icon w))
                   (steps 2)
                   (let ([closed (not (memq w (windows)))]
                         [v (open-window "Back to the taskbar"
                                         'size '(200 . 100))])
                     (steps 1)
                     (minimize-window! v)
                     (steps 2)
                     (let ([had (and (desktop-test-icon v) #t)])
                       (set-theme! 'minimize-to 'taskbar)
                       (steps 2)
                       (let ([gone (not (desktop-test-icon v))])
                         (close-window! v)
                         (reset-theme!)
                         (steps 1)
                         (printf "  ~s\n" (list placed no-button opened
                                               moved back closed had gone))
                         (and placed no-button opened
                              (equal? moved back) closed had gone)))))))))))
