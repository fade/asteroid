;;;; SPDX-License-Identifier: AGPL-3.0-or-later
;;;; signup-admission-postgres.lisp - Explicit disposable PostgreSQL verification

(in-package :asteroid-tests)

(defvar *signup-postgres-socket-directory* nil)

(defun call-with-signup-postgres (thunk)
  "Call THUNK on the explicitly marked disposable test database, never inherited settings."
  (unless (and (stringp *signup-postgres-socket-directory*)
               (alexandria:starts-with-subseq "/tmp/" *signup-postgres-socket-directory*)
               (probe-file (merge-pathnames ".asteroid-signup-test"
                            (pathname (format nil "~a/" *signup-postgres-socket-directory*)))))
    (error "An explicit marked disposable signup database socket is required"))
  (let* ((connection (postmodern:connect "asteroid_signup_test" "asteroid_signup_test" ""
                                        *signup-postgres-socket-directory* :use-ssl :no))
         (postmodern:*database* connection)
         (i-postmodern::*current-con* connection))
    (unwind-protect
         (let ((row (first (rdb:sql
                      "SELECT current_database() AS db, current_user AS owner,
                              current_setting('listen_addresses') AS addresses"))))
           (unless (and (equal "asteroid_signup_test" (gethash "db" row))
                        (equal "asteroid_signup_test" (gethash "owner" row))
                        (equal "" (gethash "addresses" row)))
             (error "Disposable signup database identity mismatch"))
           (funcall thunk))
      (postmodern:disconnect connection))))

(defun reset-signup-postgres-budget ()
  "Reset only the disposable admission table's singleton row."
  (rdb:sql "UPDATE asteroid_signup_admission
            SET view_started=0, view_count=0, submit_started=0, submit_count=0,
                hour_started=0, hour_count=0 WHERE singleton=1"))

(define-test signup-postgres/separate-view-and-submission-budgets
  (call-with-signup-postgres
   (lambda ()
     (reset-signup-postgres-budget)
     (let ((asteroid::*signup-view-limit* 3)
           (asteroid::*signup-submit-minute-limit* 1)
           (asteroid::*signup-submit-hour-limit* 1))
       (dotimes (i 3) (true (asteroid::signup-admission-check :view)))
       (multiple-value-bind (allowed retry) (asteroid::signup-admission-check :view)
         (false allowed) (true (plusp retry)))
       (true (asteroid::signup-admission-check :submit))
       (let ((row (first (rdb:sql "SELECT * FROM asteroid_signup_admission"))))
         (is = 3 (gethash "view_count" row))
         (is = 1 (gethash "submit_count" row))
         (is = 1 (gethash "hour_count" row)))))))

(define-test signup-postgres/hourly-limit-and-window-reset
  (call-with-signup-postgres
   (lambda ()
     (reset-signup-postgres-budget)
     (let ((asteroid::*signup-submit-minute-limit* 10)
           (asteroid::*signup-submit-hour-limit* 2))
       (dotimes (i 2) (true (asteroid::signup-admission-check :submit)))
       (multiple-value-bind (allowed retry) (asteroid::signup-admission-check :submit)
         (false allowed) (true (plusp retry)))
       (is = 2 (gethash "submit_count"
                       (first (rdb:sql "SELECT submit_count FROM asteroid_signup_admission"))))
       (rdb:sql "UPDATE asteroid_signup_admission SET submit_started =
                 floor(extract(epoch FROM clock_timestamp()))::bigint - 60")
       (multiple-value-bind (allowed retry) (asteroid::signup-admission-check :submit)
         (false allowed) (true (plusp retry)))
       (rdb:sql "UPDATE asteroid_signup_admission SET hour_started =
                 floor(extract(epoch FROM clock_timestamp()))::bigint - 3600")
       (true (asteroid::signup-admission-check :submit))
       (let ((row (first (rdb:sql "SELECT * FROM asteroid_signup_admission"))))
         (is = 1 (gethash "submit_count" row))
         (is = 1 (gethash "hour_count" row)))))))

(define-test signup-postgres/concurrent-independent-connections
  (call-with-signup-postgres
   (lambda ()
     (reset-signup-postgres-budget)
     (let* ((results (make-array 32 :initial-element :not-run))
            (threads
              (loop for i below 32
                    collect
                    (let ((index i))
                      (bordeaux-threads:make-thread
                       (lambda ()
                         (setf (aref results index)
                               (call-with-signup-postgres
                                (lambda ()
                                  (let ((asteroid::*signup-submit-minute-limit* 7)
                                        (asteroid::*signup-submit-hour-limit* 100))
                                    (multiple-value-bind (allowed retry)
                                        (asteroid::signup-admission-check :submit)
                                      (cond (allowed :admitted)
                                            (retry :limited)
                                            (t :failed)))))))))))))
       (dolist (thread threads) (bordeaux-threads:join-thread thread))
       (is = 7 (count :admitted results))
       (is = 25 (count :limited results))
       (is = 0 (count :failed results))
       (is = 7 (gethash "submit_count"
                       (first (rdb:sql "SELECT submit_count FROM asteroid_signup_admission"))))
       (is = 1 (gethash "count"
                       (first (rdb:sql "SELECT count(*)::integer AS count
                                       FROM asteroid_signup_admission"))))))))

(define-test signup-postgres/lock-timeout-fails-closed
  (call-with-signup-postgres
   (lambda ()
     (reset-signup-postgres-budget)
     (let ((result :not-run))
       (db:with-transaction ()
         (rdb:sql "SELECT singleton FROM asteroid_signup_admission FOR UPDATE")
         (bordeaux-threads:join-thread
          (bordeaux-threads:make-thread
           (lambda ()
             (setf result (call-with-signup-postgres
                           (lambda ()
                             (multiple-value-list
                              (asteroid::signup-admission-check :submit)))))))))
       (is equal '(nil nil) result)
       (is = 0 (gethash "submit_count"
                       (first (rdb:sql "SELECT submit_count FROM asteroid_signup_admission"))))))))

(define-test signup-postgres/missing-row-fails-closed-and-storage-is-bounded
  (call-with-signup-postgres
   (lambda ()
     (rdb:sql "DELETE FROM asteroid_signup_admission WHERE singleton=1")
     (unwind-protect
          (is equal '(nil nil) (multiple-value-list (asteroid::signup-admission-check :view)))
       (rdb:sql "INSERT INTO asteroid_signup_admission (singleton) VALUES (1)
                 ON CONFLICT (singleton) DO NOTHING"))
     (fail (rdb:sql "INSERT INTO asteroid_signup_admission (singleton) VALUES (2)"))
     (is = 1 (gethash "count"
                     (first (rdb:sql "SELECT count(*)::integer AS count
                                     FROM asteroid_signup_admission")))))))
