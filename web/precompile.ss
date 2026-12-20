;;; precompile.ss — compiles every library of the tree for the page's
;;; machine type, into the tree's .cache: run by web/build.sh under node,
;;; with the tree's root as its argument. The world loads its looks and
;;; apps as it starts, and a page given the demos' or games' folder loads
;;; theirs, so all of them come compiled.

(import (chezscheme))

(define (libraries root folder)
  (let ([path (string-append root "/" folder)])
    (apply append
           (map (lambda (file)
                  (let ([at (string-append folder "/" file)])
                    (cond
                      [(file-directory? (string-append root "/" at))
                       (libraries root at)]
                      [(string=? (path-extension file) "sls")
                       (list (map string->symbol
                                  (string-split-slash (path-root at))))]
                      [else '()])))
                (sort string<? (directory-list path))))))

(define (string-split-slash s)
  (let loop ([i 0] [start 0] [acc '()])
    (cond
      [(= i (string-length s))
       (reverse (cons (substring s start i) acc))]
      [(char=? (string-ref s i) #\/)
       (loop (+ i 1) (+ i 1) (cons (substring s start i) acc))]
      [else (loop (+ i 1) start acc)])))

(let ([root (car (command-line-arguments))])
  (load (string-append root "/src/launch.ss"))
  ((eval 'schevana-libraries!) root #f)
  (for-each
   (lambda (name)
     (guard (c [#t (printf "not compiled: ~s: ~a~%" name
                           (if (message-condition? c) (condition-message c) c))])
       (eval `(import ,name))))
   (append (libraries root "schevana") (libraries root "demo")
           (libraries root "games"))))
