;;;; SPDX-License-Identifier: AGPL-3.0-or-later
;;;; signup-admission.lisp - Database-wide bounded registration admission

(in-package :asteroid)

(defparameter *signup-view-limit* 60)
(defparameter *signup-submit-minute-limit* 10)
(defparameter *signup-submit-hour-limit* 60)

(defun signup-window-step (now started count limit seconds)
  "Return allowed, start, incremented count, and retry seconds for one fixed window."
  (check-type limit (integer 1 *))
  (when (>= now (+ started seconds))
    (setf started now count 0))
  (if (< count limit)
      (values t started (1+ count) 0)
      (values nil started count (max 1 (- (+ started seconds) now)))))

(defun signup-admission-check (kind)
  "Consume a global view or submission budget on the shared primary database.
Return T on admission, NIL/retry on exhaustion, or NIL/NIL on storage failure."
  (handler-case
      (db:with-transaction ()
        (rdb:sql "SET LOCAL lock_timeout = '2s'")
        (let* ((row (first (rdb:sql "SELECT * FROM asteroid_signup_admission
                                   WHERE singleton = 1 FOR UPDATE")))
               (now (gethash "now" (first (rdb:sql
                    "SELECT floor(extract(epoch FROM clock_timestamp()))::bigint AS now"))))
               (windows (ecase kind
                          (:view (list (list "view_started" "view_count"
                                             *signup-view-limit* 60)))
                          (:submit (list (list "submit_started" "submit_count"
                                               *signup-submit-minute-limit* 60)
                                         (list "hour_started" "hour_count"
                                               *signup-submit-hour-limit* 3600)))))
               (updates ()) (retry 0))
          (unless row (error "Signup admission row missing"))
          (dolist (window windows)
            (destructuring-bind (start-field count-field limit seconds) window
              (multiple-value-bind (allowed start count wait)
                  (signup-window-step now (gethash start-field row)
                                      (gethash count-field row) limit seconds)
                (unless allowed (setf retry (max retry wait)))
                (setf updates (append updates (list start count))))))
          (if (plusp retry)
              (values nil retry)
              (progn
                (unless
                    (= 1 (length
                          (ecase kind
                            (:view (apply #'rdb:sql
                              "UPDATE asteroid_signup_admission
                               SET view_started = ?, view_count = ?
                               WHERE singleton = 1 RETURNING singleton" updates))
                            (:submit (apply #'rdb:sql
                              "UPDATE asteroid_signup_admission
                               SET submit_started = ?, submit_count = ?,
                                   hour_started = ?, hour_count = ?
                               WHERE singleton = 1 RETURNING singleton" updates)))))
                  (error "Signup admission row missing"))
                (values t 0)))))
    (error () (values nil nil))))

(defun signup-admission-error (kind)
  "Return NIL when admitted, otherwise a non-NIL 429 or 503 response body."
  (multiple-value-bind (allowed retry) (signup-admission-check kind)
    (unless allowed
      (setf (radiance:return-code *response*) (if retry 429 503)
            (radiance:header "Cache-Control") "no-store"
            (radiance:header "Retry-After") (princ-to-string (or retry 60)))
      (or (clip:process-to-string
           (load-template "error")
           :error-message (if retry "Registration is busy; please try again later."
                                  "Registration is temporarily unavailable.")
           :error-action "Wait before reloading the registration form.")
          ""))))
