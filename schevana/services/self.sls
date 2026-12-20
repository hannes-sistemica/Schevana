;;; (schevana services self) — the world changing its own code, as the
;;; chat's agent does, or you at a REPL. A change to a library of the
;;; tree's is written to a copy of it in the user's lib folder
;;; (~/.schevana.d/lib), which the library search finds before the tree,
;;; and the world reloads; the tree stays as it is. Each change keeps the
;;; text it replaced (in ~/.schevana.d/self), so that it can be undone, and
;;; one whose reload fails is undone at once.
;;;
;;;   (self-source 'chat-status-text)  ; where it is defined, and the text
;;;   (self-lines '(schevana apps chat) 130 150)
;;;   (self-grep '(schevana apps chat) "status")  ; the lines that say it
;;;   (self-change! '(schevana apps chat) "old text" "new text")
;;;   (self-diff '(schevana apps chat))  ; the copy against the tree's
;;;   (self-undo! '(schevana apps chat))
;;;   (self-changes)                   ; the libraries the home changes

(library (schevana services self)
  (export self-source self-lines self-grep self-change! self-undo! self-diff
          self-changes)
  (import (chezscheme)
          (only (schevana base) condition->string define-state library-layer
                string-contains-ci? string-split string-suffix?)
          (only (schevana core) path-full reload! user-directory)
          (only (schevana reload) reload-facts reload-source))

  (library-layer services)

  ;; The folder whose lib holds the changed copies and whose self holds
  ;; what each change replaced.
  (define-state *self-home* user-directory)

  (define (self-lib) (string-append *self-home* "/lib"))

  (define (self-path library)
    (apply string-append
           (map (lambda (part) (string-append "/" (symbol->string part)))
                library)))

  (define (self-copy library)
    (string-append (self-lib) (self-path library) ".sls"))

  (define (self-text file) (call-with-input-file file get-string-all))

  ;; The file the library search finds for library, or, with tree?, the
  ;; one it would find without the user's lib.
  (define (self-find library tree?)
    (if tree?
        (let ([lib (path-full (self-lib))] [path (self-path library)])
          (let loop ([dirs (library-directories)])
            (and (pair? dirs)
                 (or (and (not (equal? (path-full (caar dirs)) lib))
                          (exists (lambda (ext)
                                    (let ([f (string-append (caar dirs) path
                                                            (car ext))])
                                      (and (file-regular? f) f)))
                                  (library-extensions)))
                     (loop (cdr dirs))))))
        (reload-source library)))

  (define (self-file who library)
    (or (self-find library #f)
        (errorf who "no file holds the library ~s" library)))

  ;;; ---- reading

  (define (self-line-at text i)
    (let loop ([j 0] [line 1])
      (if (= j i)
          line
          (loop (+ j 1) (if (char=? (string-ref text j) #\newline)
                            (+ line 1)
                            line)))))

  (define (self-print-lines text from to)
    (let loop ([ls (string-split text #\newline)] [n 1])
      (when (and (pair? ls) (<= n to))
        (when (>= n from) (printf "~5d│~a~%" n (car ls)))
        (loop (cdr ls) (+ n 1)))))

  (define (self-lines library from to)
    (self-print-lines (self-text (self-file 'self-lines library)) from to))

  ;; Prints each line of library that holds text, case aside, numbered.
  ;; Returns how many there are.
  (define (self-grep library text)
    (let loop ([ls (string-split (self-text (self-file 'self-grep library))
                                 #\newline)]
               [n 1] [found 0])
      (cond [(null? ls) found]
            [(string-contains-ci? (car ls) text)
             (printf "~5d│~a~%" n (car ls))
             (loop (cdr ls) (+ n 1) (+ found 1))]
            [else (loop (cdr ls) (+ n 1) found)])))

  (define (self-delimiter? c)
    (or (char-whitespace? c) (memv c '(#\( #\) #\[ #\]))))

  ;; Returns where each definition of name begins in text, a library's:
  ;; a form (define... name ...) or (define... (name ...) ...).
  (define (self-definitions text name)
    (let ([n (string-length text)] [want (symbol->string name)])
      (define (skip-space i)
        (if (and (< i n) (char-whitespace? (string-ref text i)))
            (skip-space (+ i 1))
            i))
      (define (word-end i)
        (if (and (< i n) (not (self-delimiter? (string-ref text i))))
            (word-end (+ i 1))
            i))
      (let loop ([from 0] [found '()])
        (let ([at (self-search text "(define" from)])
          (if (not at)
              (reverse found)
              (let* ([i (skip-space (word-end (+ at 1)))]
                     [i (if (and (< i n) (memv (string-ref text i) '(#\( #\[)))
                            (+ i 1)
                            i)]
                     [end (word-end i)])
                (loop (+ at 1)
                      (if (string=? (substring text i end) want)
                          (cons at found)
                          found))))))))

  (define (self-search text part from)
    (let ([n (string-length text)] [k (string-length part)])
      (let loop ([i from])
        (cond [(> (+ i k) n) #f]
              [(string=? (substring text i (+ i k)) part) i]
              [else (loop (+ i 1))]))))

  ;; The end of the form that begins at i.
  (define (self-form-end text i)
    (guard (c [#t (or (self-search text "\n" i) (string-length text))])
      (let ([p (open-string-input-port
                (substring text i (string-length text)))])
        (read p)
        (+ i (port-position p)))))

  ;; Prints where each library of the world defines name, and the
  ;; definition with its lines' numbers. Returns the libraries.
  (define (self-source name)
    (let ([found
           (filter
            (lambda (x) x)
            (map (lambda (library)
                   (let* ([file (reload-source library)]
                          [text (and file (self-text file))]
                          [ats (if text (self-definitions text name) '())])
                     (and (pair? ats)
                          (begin
                            (for-each
                             (lambda (at)
                               (let ([from (self-line-at text at)]
                                     [to (self-line-at
                                          text (self-form-end text at))])
                                 (printf ";; ~s, ~a, lines ~a to ~a~%"
                                         library file from to)
                                 (self-print-lines text from to)))
                             ats)
                            library))))
                 (map (lambda (l) (filter symbol? l)) (library-list))))])
      (when (null? found)
        (errorf 'self-source "no library of the world's defines ~s" name))
      found))

  ;;; ---- changing

  ;; Where the texts replaced by library's changes are kept, a file each,
  ;; numbered from 1, the newest last.
  (define (self-kept library)
    (string-append *self-home* "/self" (self-path library)))

  (define (self-kept-count library)
    (let ([dir (self-kept library)])
      (if (file-directory? dir)
          (length (filter (lambda (f) (string-suffix? ".sls" f))
                          (directory-list dir)))
          0)))

  (define (self-kept-file library n)
    (format "~a/~a.sls" (self-kept library) n))

  (define (self-folder! dir)
    (unless (file-directory? dir)
      (self-folder! (path-parent dir))
      (mkdir dir)))

  (define (self-write! file text)
    (self-folder! (path-parent file))
    (call-with-output-file file (lambda (p) (put-string p text)) 'replace))

  ;; Makes text library's own: its copy, or none where it is the tree's.
  ;; A copy that goes takes the objects compiled from it along, which
  ;; import would otherwise still find before the tree.
  (define (self-install! library text)
    (let ([tree (self-find library #t)] [copy (self-copy library)])
      (if (and tree (string=? (self-text tree) text))
          (for-each (lambda (ext)
                      (let ([f (string-append (self-lib) (self-path library)
                                              (cdr ext))])
                        (when (file-exists? f) (delete-file f))))
                    (cons '(#f . ".sls") (library-extensions)))
          (self-write! copy text))))

  ;; Puts back the text library's newest change replaced.
  (define (self-restore! library)
    (let* ([n (self-kept-count library)] [kept (self-kept-file library n)])
      (self-install! library (self-text kept))
      (delete-file kept)))

  ;; The libraries that stay as they were booted, since core0's thread
  ;; runs them: core0's, and what they import.
  (define (self-held? library)
    (let loop ([todo (filter (lambda (l)
                               (and (> (length l) 2)
                                    (eq? (car l) 'schevana)
                                    (eq? (cadr l) 'core0)))
                             (map (lambda (l) (filter symbol? l))
                                  (library-list)))]
               [seen '()])
      (cond [(null? todo) (and (member library seen) #t)]
            [(member (car todo) seen) (loop (cdr todo) seen)]
            [else (loop (append (map (lambda (l) (filter symbol? l))
                                     (library-requirements
                                      (car todo)
                                      (library-requirements-options import)))
                                (cdr todo))
                        (cons (car todo) seen))])))

  (define (self-reloaded) (cdr (assq 'last (reload-facts))))

  ;; Replaces old, which must occur once in library's text, with new, and
  ;; reloads. If the reload fails, the change is undone, and the error
  ;; says why.
  (define (self-change! library old new)
    (when (self-held? library)
      (errorf 'self-change! "~s runs on core0's thread, which keeps what it \
                             booted with: it can't change while the world runs"
              library))
    (let* ([text (self-text (self-file 'self-change! library))]
           [at (self-search text old 0)])
      (cond [(string=? old "")
             (errorf 'self-change! "old is empty: give the text to replace")]
            [(not at)
             (errorf 'self-change! "old doesn't occur in ~s" library)]
            [(self-search text old (+ at 1))
             (errorf 'self-change! "old occurs more than once in ~s: give \
                                    more of the text around it" library)])
      (let ([changed (string-append
                      (substring text 0 at) new
                      (substring text (+ at (string-length old))
                                 (string-length text)))])
        (guard (c [#t (errorf 'self-change! "the change doesn't read: ~a"
                              (condition->string c))])
          (let ([p (open-string-input-port changed)])
            (let loop () (unless (eof-object? (read p)) (loop)))))
        (self-write! (self-kept-file library
                                     (+ (self-kept-count library) 1))
                     text)
        (self-install! library changed)
        (self-reload! 'self-change! library)
        (printf "; ~s changed at line ~a, and reloaded~%"
                library (self-line-at text at)))))

  ;; Reloads; if that fails, puts back what library's newest change
  ;; replaced, reloads again and raises.
  (define (self-reload! who library)
    (guard (c [#t (let ([why (condition->string c)])
                    (self-restore! library)
                    (guard (c2 [#t #f]) (reload! library))
                    (errorf who "the reload failed, so the change was \
                                 undone: ~a" why))])
      (reload!))
    (unless (member library (self-reloaded))
      (printf "; ~s isn't loaded: the change shows once it is~%" library)))

  ;; Undoes library's newest change and reloads.
  (define (self-undo! library)
    (when (= (self-kept-count library) 0)
      (errorf 'self-undo! "~s has no change to undo" library))
    (self-restore! library)
    (reload!)
    (printf "; ~s's last change undone, ~a left~%"
            library (self-kept-count library)))

  ;;; ---- what changed

  ;; Prints each run of lines that the copy of library changes from the
  ;; tree's, by its line in the tree's (- lines) and the copy's (+ lines).
  (define (self-diff library)
    (let ([copy (self-copy library)] [tree (self-find library #t)])
      (if (not (file-exists? copy))
          (printf "; ~s is the tree's~%" library)
          (self-print-diff
           (list->vector (if tree
                             (string-split (self-text tree) #\newline)
                             '()))
           (list->vector (string-split (self-text copy) #\newline))))))

  ;; A line diff: the common lines at both ends are left out, and the
  ;; middle is diffed by its longest common subsequence.
  (define (self-print-diff a b)
    (let* ([na (vector-length a)] [nb (vector-length b)]
           [head (let loop ([i 0])
                   (if (and (< i na) (< i nb)
                            (string=? (vector-ref a i) (vector-ref b i)))
                       (loop (+ i 1))
                       i))]
           [tail (let loop ([k 0])
                   (if (and (< (+ head k) na) (< (+ head k) nb)
                            (string=? (vector-ref a (- na k 1))
                                      (vector-ref b (- nb k 1))))
                       (loop (+ k 1))
                       k))]
           [m (- na head tail)] [n (- nb head tail)]
           [lcs (make-vector (* (+ m 1) (+ n 1)) 0)]
           [at (lambda (i j) (vector-ref lcs (+ (* i (+ n 1)) j)))])
      (do ([i (- m 1) (- i 1)]) ((< i 0))
        (do ([j (- n 1) (- j 1)]) ((< j 0))
          (vector-set! lcs (+ (* i (+ n 1)) j)
                       (if (string=? (vector-ref a (+ head i))
                                     (vector-ref b (+ head j)))
                           (+ 1 (at (+ i 1) (+ j 1)))
                           (max (at (+ i 1) j) (at i (+ j 1)))))))
      (let loop ([i 0] [j 0] [same? #t])
        (define (mark! i j)
          (when same?
            (printf "@@ line ~a, now ~a~%" (+ head i 1) (+ head j 1))))
        (cond
          [(and (< i m) (< j n)
                (string=? (vector-ref a (+ head i)) (vector-ref b (+ head j))))
           (loop (+ i 1) (+ j 1) #t)]
          [(and (< j n) (or (= i m) (>= (at i (+ j 1)) (at (+ i 1) j))))
           (mark! i j)
           (printf "+~a~%" (vector-ref b (+ head j)))
           (loop i (+ j 1) #f)]
          [(< i m)
           (mark! i j)
           (printf "-~a~%" (vector-ref a (+ head i)))
           (loop (+ i 1) j #f)]))))

  ;; The libraries whose copy the user's lib holds in place of the tree's,
  ;; each printed with how many of its changes can be undone.
  (define (self-changes)
    (let walk ([dir (self-lib)] [prefix '()])
      (if (not (file-directory? dir))
          '()
          (apply append
                 (map (lambda (f)
                        (let ([path (string-append dir "/" f)])
                          (cond
                            [(file-directory? path)
                             (walk path (append prefix
                                                (list (string->symbol f))))]
                            [(string-suffix? ".sls" f)
                             (let ([library
                                    (append prefix
                                            (list (string->symbol
                                                   (substring
                                                    f 0
                                                    (- (string-length f)
                                                       4)))))])
                               (if (self-find library #t)
                                   (begin
                                     (printf "~s, changes to undo: ~a~%"
                                             library
                                             (self-kept-count library))
                                     (list library))
                                   '()))]
                            [else '()])))
                      (sort string<? (directory-list dir))))))))
