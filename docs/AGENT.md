# Building in the world: a guide for agents

What an agent in the Chat app ([CHAT.md](CHAT.md)), or anyone at a REPL,
needs to make windows and small apps quickly, each pattern one that runs
as written. Everything here is in "/"; the widgets are the kit every app
of Schevana's is built with ([UI.md](UI.md) has them all).

## A window

`open-window` takes a title, then options as keys and values. `'draw` is
called with the window and its size whenever the window needs drawing;
`(invalidate! win)` asks for that, and `window-set!` keeps a value in the
window and asks for it too.

```scheme
(define hello
  (open-window "Hello" 'size '(320 . 140)
    'draw (lambda (win w h)
            (fill-box 0 0 w h 'bg-0)
            (text-draw-centered 0 0 w (- h 30) "Hello" 'accent 'big)
            (text-draw-centered 0 50 w (- h 30) "from the world" 'text-dim 'ui))))
(window-title hello)                       ; => "Hello"
```

Colors are the theme's keys, so a window looks right in every style and
palette: `'text`, `'text-dim`, `'text-faint`, `'accent`, `'bg-0` (a
window's background), `'green`, `'red`, `'orange`, `'teal` and the
others the palettes name. Fonts are `'ui`, `'big` and `'mono`.
`draw-text` takes the top left corner of a line, `text-width` its width.

## Output, as an app shows it

A boxed list of rows is how Settings shows things: a title over a box,
and in it a row each, with a value at its end.

```scheme
(define (facts-draw win w h)
  (let ([ui (window-ref win 'ui)])
    (ui-begin! ui)
    (ui-draw-surface 0 0 w h '(page))
    (ui-rows ui 'facts 20 20 (- w 40)
      (map (lambda (fact)
             (list (car fact) #f 120
                   (lambda (x y w h)
                     (draw-text x (+ y 8) (cdr fact) 'text-dim 'ui))))
           (window-ref win 'facts))
      'title "This world" 'description "What it runs on")
    (ui-end! ui w h)))
(define facts
  (apply open-window "Facts" 'size '(400 . 240)
    'facts (list (cons "Windows" (number->string (length *windows*)))
                 (cons "Apps" (number->string (length (apps)))))
    'draw (lambda (win w h) (facts-draw win w h))
    (ui-handlers (make-ui))))
```

`(ui-handlers (make-ui))` gives the window the kit's handlers (mouse,
keys, typing), and keeps the kit in the window as `'ui`. Draw the
widgets between `ui-begin!` and `ui-end!`. A row is `(title subtitle
suffix-width suffix)`, and `suffix` draws in its place. Since the window
calls `facts-draw` by name, redefining it changes the window at once.

## Input

A widget shows the value it is given and calls a procedure with a new
one; the window keeps the values. A form lays out a label and a control a
row:

```scheme
(define (greet-draw win w h)
  (let ([ui (window-ref win 'ui)] [ch (ui-control-height)])
    (ui-begin! ui)
    (ui-form ui 'form 20 20 (- w 40)
      (list
       (list "Name" ch
             (lambda (x y w)
               (ui-text-field ui 'name x y w ch (window-ref win 'name)
                              (lambda (v) (window-set! win 'name v))
                              'placeholder "Your name"
                              'on-enter (lambda ()
                                          (window-set! win 'said
                                                       (window-ref win 'name))))))
       (list #f ch
             (lambda (x y w)
               (ui-button ui 'go x y 120 ch "Greet"
                          (lambda ()
                            (window-set! win 'said (window-ref win 'name)))
                          'primary #t)))))
    (text-draw-centered 0 (- h 50) w 40
                        (string-append "Hello, " (window-ref win 'said))
                        'accent 'ui)
    (ui-end! ui w h)))
(define greet
  (apply open-window "Greet" 'size '(380 . 200) 'name "" 'said ""
    'draw (lambda (win w h) (greet-draw win w h))
    (ui-handlers (make-ui))))
```

A widget's options come as keys and values, flags too: `'primary #t`,
`'danger #t`, `'disabled #t`, `'tip "..."`. A text field's Return calls
`'on-enter`. [UI.md](UI.md) has steppers, sliders, dropdowns, checkboxes,
dates, menus, dialogs and charts.

## A small app that keeps its data

A list, a form to add, change or delete an entry, and a file that keeps
it all. The table draws only the rows in view; a press on a row picks it,
and the form edits the picked one.

```scheme
(define contacts-file "/tmp/schevana-contacts.ss")
(define (contacts-load)
  (if (file-exists? contacts-file)
      (call-with-input-file contacts-file read)
      '()))
(define (contacts-save! rows)
  (call-with-output-file contacts-file (lambda (p) (write rows p)) 'replace))

(define (contacts-change! win rows)
  (contacts-save! rows)
  (window-set! win 'rows rows)
  (window-set! win 'picked #f)
  (window-set! win 'name "")
  (window-set! win 'mail ""))

(define (contacts-draw win w h)
  (let* ([ui (window-ref win 'ui)] [ch (ui-control-height)]
         [rows (window-ref win 'rows)] [picked (window-ref win 'picked)]
         [entry (list (window-ref win 'name) (window-ref win 'mail))]
         [top (- h (* 2 ch) 30)])
    (ui-begin! ui)
    (ui-table ui 'list 0 0 w top '((name "Name" 160) (mail "Mail" 200))
              rows picked
              (lambda (row)
                (window-set! win 'picked row)
                (window-set! win 'name (car row))
                (window-set! win 'mail (cadr row)))
              (lambda (row key x y w h flags)
                (draw-text (+ x 6) (+ y 4)
                           (if (eq? key 'name) (car row) (cadr row))
                           (if (memq 'selected flags) 'bg-0 'text) 'ui)))
    (let ([y (+ top 10)])
      (ui-text-field ui 'name 10 y 170 ch (window-ref win 'name)
                     (lambda (v) (window-set! win 'name v))
                     'placeholder "Name")
      (ui-text-field ui 'mail 190 y (- w 200) ch (window-ref win 'mail)
                     (lambda (v) (window-set! win 'mail v))
                     'placeholder "Mail")
      (let ([y (+ y ch 10)])
        (ui-button ui 'add 10 y 90 ch "Add"
                   (lambda () (contacts-change! win (append rows (list entry))))
                   'primary #t)
        (ui-button ui 'save 110 y 90 ch "Save"
                   (lambda ()
                     (contacts-change!
                      win (map (lambda (r) (if (eq? r picked) entry r)) rows)))
                   'disabled (not picked))
        (ui-button ui 'delete 210 y 90 ch "Delete"
                   (lambda ()
                     (contacts-change!
                      win (remp (lambda (r) (eq? r picked)) rows)))
                   'danger #t 'disabled (not picked))))
    (ui-end! ui w h)))

(define contacts
  (apply open-window "Contacts" 'size '(440 . 320)
    'rows (contacts-load) 'picked #f 'name "" 'mail ""
    'draw (lambda (win w h) (contacts-draw win w h))
    (ui-handlers (make-ui))))
```

The data is plain Scheme, written and read as a datum. Try it as the app
does it:

```scheme
(contacts-change! contacts '(("Ada" "ada@example.org")))
(contacts-load)                            ; => (("Ada" "ada@example.org"))
```

## Keeping what you make

What is defined only at the REPL is gone when the world starts again. An
app that should last is a file in `~/.schevana.d/apps/`, which loads at
every start, its launcher made with `define-app` so that it is in the
launcher (F1) and in `(apps)`:

```scheme no-run
;;; ~/.schevana.d/apps/contacts.ss
(define contacts-file
  (string-append (getenv "HOME") "/.schevana.d/contacts-data.ss"))
;; ... contacts-load, contacts-save!, contacts-change!, contacts-draw as above
(define-app (contacts) "Contacts"
  (apply open-window "Contacts" 'size '(440 . 320)
    'rows (contacts-load) 'picked #f 'name "" 'mail ""
    'draw (lambda (win w h) (contacts-draw win w h))
    (ui-handlers (make-ui))))
```

Write the file from the REPL with `call-with-output-file`, and `(reload!)`
loads it at once. Give every name the app's prefix (`contacts-...`): what
an app defines belongs to the world ([APPS.md](APPS.md)). In a browser,
the home is the user's own on the server, so their apps and data follow
them ([CHAT.md](CHAT.md)).

## Web pages

With the demos' folder (`./desktop demo`) and Ladybird's bridge built
([ladybird/README.md](../ladybird/README.md)), the Browser app shows web
pages that Ladybird renders, and a program drives and reads them as a
person would. Each of these acts on the Browser window, opening it if
there is none, and waits for what it asks: run them as you run anything,
in a process.

```scheme no-run
(browser-go! "https://ladybird.org")     ; loads, waits; => its URL, or #f
(browser-title)                          ; => "Ladybird"
(browser-text)                           ; the page's text, as a reader has it
(browser-js "document.querySelectorAll('a').length")      ; => 89
(browser-js "JSON.stringify([...document.querySelectorAll('nav a')]
               .map(a => a.textContent.trim()))")         ; => a JSON text
(browser-click! 374 36)                  ; in the page's pixels
(browser-type! "lisp machines") (browser-key! 'return)
(browser-scroll! 400)                    ; down 400 pixels
(browser-back!) (browser-forward!) (browser-reload!) (browser-url)
```

`browser-js` runs its code as the page's console does and gives its
value: a number, a boolean, a string, `null` or `undefined`, or `(object
CLASS)`, whose contents `JSON.stringify` gives. A script finds where to
click (`getBoundingClientRect`), or clicks itself (`a.click()`).
`browser-go!`, `browser-text` and `browser-js` take a last argument, the
milliseconds they may wait, and give `#f` once that has passed.

## Changing Schevana itself

Schevana's own code, this chat's included, is a library like any other,
and `(schevana services self)` changes it. A change goes to the user's
own copy of the library, in `~/.schevana.d/lib`, which the library
search finds before the tree, so the tree stays as it is; the world then
reloads, and the change runs at once. In a browser, that copy is in the
user's home on the server, and follows them to any browser.

```scheme no-run
(self-source 'chat-status-text)          ; where it is defined, numbered
(self-lines '(schevana apps chat) 140 160)
(self-grep '(schevana apps chat) "status")   ; the lines that say it
(self-change! '(schevana apps chat)
              "[else (format \"~a · ~a\" detail (llm-model))]"
              "[else (format \"~a · ~a · ok\" detail (llm-model))]")
(self-diff '(schevana apps chat))        ; the copy against the tree's
(self-undo! '(schevana apps chat))       ; back, a change at a time
(self-changes)                           ; the libraries the home changes
```

The procedures print what they find. `self-change!` replaces text that
occurs once in the library, exactly as the file has it: the numbers
before `│` are not part of it. A change that doesn't read is refused,
and one whose reload fails is undone at once, with the reason. Call what
you changed to check it. An open chat takes its new code as soon as its
library reloads. Core0's libraries, which run on a thread of their own,
can't change while the world runs.
