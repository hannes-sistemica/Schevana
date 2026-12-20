;;; server.ss — what the desktop gains when schevana-server serves the page:
;;; shell.html loads it once the server has said who is signed in
;;; (SCHEVANA_SERVER_USER). The launcher signs out: the server ends the
;;; session and closes the page's socket, and the page goes to the sign-in
;;; form.

(launcher-action-add!
 (string-append "Sign out " (getenv "SCHEVANA_SERVER_USER"))
 (lambda ()
   (fork-thread
    (lambda ()
      (platform-http-lines "POST" "logout" '() (make-bytevector 0)
                           (lambda (line) (void)))))))
