;;; dump-shaders.ss — writes every shader of the tree, as the page compiles
;;; it (WGSL), into /out, one file each: run by web/check-wgsl.sh under
;;; node, in the hacker edition, where every library's names are the top
;;; level's, so that shaders a library keeps to itself are found too, and a
;;; paint's with it.

(import (chezscheme))

(define (libraries folder)
  (define (name-of path)
    (let loop ([s path] [acc '()])
      (let ([i (let find ([k 0])
                 (cond [(= k (string-length s)) #f]
                       [(char=? (string-ref s k) #\/) k]
                       [else (find (+ k 1))]))])
        (if i
            (loop (substring s (+ i 1) (string-length s))
                  (cons (string->symbol (substring s 0 i)) acc))
            (reverse (cons (string->symbol s) acc))))))
  (apply append
         (map (lambda (file)
                (let ([at (string-append folder "/" file)])
                  (cond
                    [(file-directory? (string-append "/schevana/" at))
                     (libraries at)]
                    [(string=? (path-extension file) "sls")
                     (list (name-of (path-root at)))]
                    [else '()])))
              (sort string<? (directory-list (string-append "/schevana/"
                                                            folder))))))

(current-directory "/schevana")
(load "/schevana/src/launch.ss")
((eval 'schevana-libraries!) "/schevana" #t)
(for-each
 (lambda (name)
   (guard (c [#t (printf "not loaded: ~s~%" name)])
     (eval `(import ,name))))
 (append (libraries "schevana") (libraries "demo") (libraries "games")))

(let ([shader? (eval 'shader?)]
      [shader-code (eval 'shader-code)]
      [paint? (eval 'gfx-paint?)]
      [paint-shader (eval 'gfx-paint-shader)]
      [n 0])
  (for-each
   (lambda (sym)
     (when (top-level-bound? sym)
       (let* ([v (top-level-value sym)]
              [v (if (paint? v) (paint-shader v) v)])
         (when (shader? v)
           (set! n (+ n 1))
           (call-with-port
            (open-file-output-port (format "/out/~a.wgsl" sym)
                                   (file-options no-fail))
            (lambda (p) (put-bytevector p (shader-code v))))))))
   (environment-symbols (interaction-environment)))
  (printf "~a shaders~%" n))
