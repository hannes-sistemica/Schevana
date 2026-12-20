;;; start.ss — what the page runs once Chez has booted (web/main.c): the
;;; desktop, as ./desktop starts it, from the tree the page carries in
;;; /schevana, which is where it runs, so that a folder given as an
;;; argument (?arg=demo) is the tree's. Its libraries come compiled with it (web/build.sh), and are
;;; taken as they are: the page's files all carry the time it loaded.

(import (chezscheme))

(library-timestamp-mode 'exists)
(when (getenv "SCHEVANA_CHECK_HEAP") (#%$enable-check-heap #t))
(current-directory "/schevana")
(load "/schevana/src/launch.ss")
((eval 'schevana-launch) "/schevana" '(schevana desktop main) 'desktop-main
 (command-line-arguments))
