;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(require :asdf)
(require :sb-posix)

(asdf:initialize-source-registry
 '(:source-registry
   (:directory "/home/fade/quicklisp/dists/quicklisp/software/uax-15-20241012-git/")
   (:tree "/home/fade/SourceCode/lisp/")
   (:tree "/home/fade/quicklisp/dists/quicklisp/software/")
   :ignore-inherited-configuration))
(asdf:initialize-output-translations
 '(:output-translations (t "/tmp/authorization-fasls/") :ignore-inherited-configuration))

(dolist (system '(:radiance :parachute :i-log4cl :i-postmodern :ironclad :cl-json))
  (format t "~&DEPENDENCY ~a ~a~%" system (asdf:system-source-directory system))
  (asdf:load-system system))

(assert (equal (truename "./")
               (truename (asdf:system-source-directory :asteroid))))
(assert (not (radiance:started-p)))
(format t "~&ASDF-ROOT ~a RADIANCE-STARTED ~s~%"
        (asdf:system-source-directory :asteroid) (radiance:started-p))

(in-package :rad-user)

(progn
  (defpackage #:dm
    (:use #:cl) (:shadow #:get)
    (:export #:field #:id #:hull #:get-one #:insert #:get
             #:collection #:field-table #:save #:hull-p #:fields))
  (defpackage #:cl-csv (:use #:cl) (:export #:read-csv))
  (defpackage #:clip (:use #:cl) (:export #:process-to-string)))

(define-module #:asteroid (:use #:cl #:radiance) (:domain "asteroid"))

(in-package :cl-user)
(load "conditions.lisp")

(defun load-lifecycle-definitions ()
  "Load selected account-access definitions without application initialisation."
  (let ((*package* (find-package :asteroid)))
    (dolist (path '("database.lisp" "user-management.lisp" "auth-routes.lisp"))
      (with-open-file (stream path)
        (loop for form = (read stream nil :eof) until (eq form :eof)
              when (and (consp form)
                        (member (second form)
                                '(asteroid::*user-roles* asteroid::account-id
                                  asteroid::change-user-access
                                  asteroid::update-user-role asteroid::deactivate-user
                                  asteroid::activate-user asteroid::data-model-save
                                  asteroid::normalize-user-timestamps
                                  asteroid::format-timestamp-iso8601
                                  asteroid::lambdalite-db-p
                                  asteroid::get-current-user-id asteroid::require-role
                                  asteroid::asteroid/user/activate
                                  asteroid::asteroid/user/role)))
                do (eval form))))))

(load "tests/package.lisp")
(format t "~&LIFECYCLE-RUNTIME-READY~%")
