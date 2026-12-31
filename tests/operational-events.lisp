;;;; SPDX-License-Identifier: AGPL-3.0-or-later
(in-package :asteroid-tests)

(defvar *operational-capture-appender* nil)

(defun call-capturing-operational-event (thunk)
  "Return temporary appender, stdout, and stderr text from THUNK."
  (let* ((logger asteroid::*operational-event-logger*)
         (appenders (copy-list (log4cl:logger-appenders logger)))
         (level (log4cl:logger-log-level logger))
         (additive (log4cl:logger-additivity logger))
         (out (make-string-output-stream))
         (err (make-string-output-stream))
         (capture (make-string-output-stream))
         (appender (make-instance 'log4cl:fixed-stream-appender
                                  :stream capture :immediate-flush t
                                  :layout (make-instance 'log4cl:pattern-layout
                                                        :conversion-pattern "%m%n"))))
    (unwind-protect
         (let ((*standard-output* out) (*error-output* err))
           (let ((initialize (fdefinition 'asteroid::initialize-operational-events))
                 (*operational-capture-appender* appender))
             (with-stubbed-functions
                 ((asteroid::initialize-operational-events
                   (lambda ()
                     (funcall initialize)
                     (log4cl:add-appender logger appender)
                     (values))))
               (asteroid::initialize-operational-events)
               (funcall thunk))))
      (log4cl:remove-all-appenders logger)
      (setf (log4cl:logger-log-level logger) (or level :unset)
            (log4cl:logger-additivity logger) additive)
      (dolist (old appenders) (log4cl:add-appender logger old)))
    (values (get-output-stream-string capture)
            (get-output-stream-string out)
            (get-output-stream-string err))))

(define-test authentication-event-privacy)

(define-test bootstrap-event-privacy
  :depends-on (check-stream-url-scheme/match check-stream-url-scheme/mismatch
               check-stream-url-scheme/either-unset check-stream-url-scheme/malformed))

(defun capture-private-operation (thunk)
  "Capture operational and root appenders, stdout, stderr, and THUNK's values."
  (let (events out err result)
    (let ((root (call-capturing-log
                 (lambda ()
                   (multiple-value-setq (events out err)
                     (call-capturing-operational-event
                      (lambda () (setf result (multiple-value-list (funcall thunk))))))))))
      (values (concatenate 'string root events out err) events out err result))))

(defun call-private-login (username password &key (active 1) missing session-error lookup-error)
  "Call the login dispatcher with a synthetic account and session."
  (let* ((lookup (fdefinition 'asteroid::find-user-by-username))
         (session (make-hash-table :test 'equal))
         (fields (alexandria:alist-hash-table
                  (list (cons "username" username) (cons "active" active)
                        (cons "role" "admin")
                        (cons "password-hash" (asteroid::hash-password "password-CANARY")))
                  :test 'equal)))
    (call-with-account-actor nil "asteroid/login"
      (lambda ()
        (setf (gethash "username" (radiance:post-data radiance:*request*)) username
              (gethash "password" (radiance:post-data radiance:*request*)) password
              (gethash "Cookie" (radiance:headers radiance:*request*)) "cookie-CANARY"
              (gethash "session" (radiance:cookies radiance:*request*)) "token-CANARY")
        (let ((setter (fdefinition '(setf session:field))))
          (with-stubbed-functions
              ((asteroid::fixed-window-check
                (lambda (&rest args) (declare (ignore args)) t))
               (asteroid::find-user-by-username
                (lambda (name)
                  (if lookup-error (funcall lookup name) (unless missing :privacy-user))))
               (dm:field-table (lambda (user) (declare (ignore user)) fields))
               (dm:id (lambda (user) (declare (ignore user)) 17))
               (asteroid::data-model-save (lambda (user) (declare (ignore user)) t))
               (asteroid::load-template (lambda (name) name))
               (clip:process-to-string (lambda (&rest args) (declare (ignore args)) "login-form"))
               ((setf session:field)
                (lambda (&rest args)
                  (if session-error (error "session-condition-CANARY")
                      (apply setter args)))))
            (let ((response (funcall (radiance:dispatch-function
                                     (radiance:uri-dispatcher 'asteroid::login)))))
              (values response (radiance:return-code radiance:*response*)
                      (radiance:header "Location" radiance:*response*)
                      (gethash "user-id" session))))))
      :token nil :session session)))

(define-test authentication-output-and-behaviour
  :parent authentication-event-privacy
  (dolist (level '("info" "debug"))
    (with-env-vars (("ASTEROID_LOG_LEVEL" level) ("ASTEROID_ENVIRONMENT" "production"))
      (dolist (mode '(:success :password :inactive :missing :malformed :session))
        (dotimes (repeat 3)
          (multiple-value-bind (all events out err result)
              (capture-private-operation
               (lambda ()
                 (call-private-login (unless (eq mode :malformed) "username-CANARY")
                  (if (eq mode :password) "wrong-password-CANARY" "password-CANARY")
                  :active (if (eq mode :inactive) 0 1)
                  :missing (eq mode :missing) :session-error (eq mode :session))))
            (declare (ignore err))
            (dolist (canary (list "username-CANARY" "password-CANARY" "cookie-CANARY"
                                  "token-CANARY" "session-condition-CANARY"
                                  (asteroid::hash-password "password-CANARY")))
              (false (search canary all)))
            (is string= "" out)
            (cond ((eq mode :success)
                   (is = 307 (second result)) (is string= "/admin" (third result))
                   (is = 17 (fourth result)))
                  ((eq mode :session)
                   (is string= "Login successful but session error occurred" (first result))
                   (true (search "reason=session" events)))
                  (t (is string= "login-form" (first result))
                     (is = 200 (second result)) (false (fourth result))))
            (when (and (string= level "info") (not (eq mode :session)))
              (is string= "" events))))))))

(define-test authentication-backend-failure
  :parent authentication-event-privacy
  (dolist (level '("info" "debug"))
    (with-env-vars (("ASTEROID_LOG_LEVEL" level))
      (multiple-value-bind (all events)
          (capture-private-operation
           (lambda ()
             (with-stubbed-functions
                 ((dm:get-one (lambda (&rest args) (declare (ignore args))
                                (error "backend-password-CANARY~%forged"))))
               (fail (call-private-login "username-CANARY" "password-CANARY" :lookup-error t)))))
        (false (search "CANARY" all))
        (true (search "component=auth" events))
        (true (search "reason=lookup" events))
        (is = 1 (count #\Newline events))))))

(define-test current-user-failure-is-single :parent authentication-event-privacy
  (let ((original (uiop:getenv "ASTEROID_LOG_LEVEL")))
    (unwind-protect
         (progn
           (sb-posix:setenv "ASTEROID_LOG_LEVEL" "error" 1)
           (dolist (operation '(:direct :current :session))
             (multiple-value-bind (all events)
                 (capture-private-operation
                  (lambda ()
                    (with-stubbed-functions
                        ((session:field
                          (lambda (&rest args)
                            (declare (ignore args))
                            (if (eq operation :session)
                                (error "session-CANARY") "bad-id-CANARY"))))
                      (if (eq operation :direct)
                          (fail (asteroid::find-user-by-id "bad-id-CANARY"))
                          (false (asteroid::get-current-user))))))
               (false (search "CANARY" all))
               (true (search "reason=lookup" events))
               (is = 1 (count #\Newline events)))))
      (if original
          (sb-posix:setenv "ASTEROID_LOG_LEVEL" original 1)
          (sb-posix:unsetenv "ASTEROID_LOG_LEVEL")))
    (is equal original (uiop:getenv "ASTEROID_LOG_LEVEL"))))

(defun private-condition-response (kind message)
  "Return data and options passed to stubbed API-OUTPUT by the shared handler."
  (let ((response nil))
    (with-stubbed-functions
        ((radiance:api-output (lambda (data &rest options)
                                (setf response (cons data options)))))
      (asteroid::with-error-handling
        (error (case kind
                 (:database (make-condition 'asteroid::database-error :message message))
                 (:stream (make-condition 'asteroid::asteroid-stream-error :message message))
                 (:connectivity (make-condition 'asteroid::stream-connectivity-error :message message))
                 (:application (make-condition 'asteroid::asteroid-error :message message))
                 (:unexpected (make-condition 'simple-error :format-control "~A"
                                               :format-arguments (list message)))))))
    response))

(define-test condition-diagnostic-gates
  :parent bootstrap-event-privacy
  (dolist (environment '("production" "development"))
    (dolist (level '(nil "prod" ":prod" "invalid-CANARY" "info" "debug"))
      (dolist (opt-in '(nil "0" "1"))
        (with-env-vars (("ASTEROID_ENVIRONMENT" environment) ("ASTEROID_LOG_LEVEL" level)
                        ("ASTEROID_DEVELOPMENT_DIAGNOSTICS" opt-in))
          (dolist (kind '(:database :stream :connectivity :application :unexpected))
            (let* ((canary (format nil "condition-password-CANARY~%forged~C~A"
                                   #\Escape (make-string 2000 :initial-element #\x)))
                   (allowed (and (string= environment "development")
                                 (equal level "debug") (equal opt-in "1"))))
              (multiple-value-bind (all events out err result)
                  (capture-private-operation (lambda () (private-condition-response kind canary)))
                (declare (ignore err))
                (is string= "" out)
                (is = (if (eq kind :connectivity) 503 500)
                    (getf (cdr (first result)) :status))
                (let ((expected (case kind
                                  (:database "Database operation failed")
                                  (:stream "Stream operation failed")
                                  ((:connectivity :application) canary)
                                  (:unexpected "An unexpected error occurred"))))
                  (is string= expected
                      (cdr (assoc "message" (car (first result)) :test #'equal)))
                  (is string= expected (getf (cdr (first result)) :message)))
                (true (search "component=api event=request.failed" events))
                (if allowed
                    (progn
                      (true (search "condition-password-CANARY" events))
                      (is = 2 (count #\Newline events))
                      (true (< (length events) 600))
                      (false (find #\Escape events)))
                    (progn
                      (false (search "condition-password-CANARY" all))
                      (is = 1 (count #\Newline events))))))))))))

(define-test production-profile-threshold
  :parent bootstrap-event-privacy
  (dolist (setting '(nil "prod" ":prod" "PROD" "" "invalid-CANARY"))
    (with-env-vars (("ASTEROID_LOG_LEVEL" setting))
      (multiple-value-bind (all events)
          (capture-private-operation
           (lambda ()
             (is eq :prod (asteroid::operational-log-level setting))
             (is = (log4cl:log-level-from-object :info (find-package :asteroid))
                 (log4cl:effective-log-level asteroid::*operational-event-logger*))
             (asteroid::emit-operational-event :info :station :station.starting)))
        (false (search "CANARY" all))
        (true (search "severity=info component=station event=station.starting" events))
        (is = 1 (count #\Newline events))))))

(define-test bootstrap-input-privacy
  :parent bootstrap-event-privacy
  (dolist (level '("info" "debug"))
    (dolist (station (list "https://user:password-CANARY@station.invalid"
                           (format nil "scheme-CANARY~%forged://secret")
                           "malformed-CANARY"))
      (with-env-vars (("ASTEROID_LOG_LEVEL" level) ("STATION_URL" station)
                      ("ASTEROID_STREAM_URL" "http://user:stream-CANARY@stream.invalid"))
        (let ((asteroid::*stream-base-url* "http://initial-CANARY"))
          (multiple-value-bind (all events out)
              (capture-private-operation
               (lambda ()
                 (with-stubbed-functions
                     ((asteroid::ensure-radiance-environment (lambda () nil))
                      (asteroid::initialize-user-system (lambda () nil))
                      (asteroid::run-server (lambda () nil)))
                   (asteroid:-main '("argv-password-CANARY") nil))))
            (false (search "CANARY" all))
            (false (search "forged" all))
            (is string= "" out)
            (true (search "event=station.starting" events))
            (true (search "event=stream.scheme" events))))))))

(defun call-isolated-station-entry (entry failure)
  "Exercise an entry point with synthetic startup dependencies and no services."
  (let ((asteroid::*stream-base-url* asteroid::*stream-base-url*)
        (asteroid::*debugger* nil)
        (run (fdefinition 'asteroid::run-server)))
    (with-stubbed-functions
        ((asteroid::asteroid-root
          (lambda () (if (eq failure :root) #P"/nonexistent-asteroid-regression/"
                         (asdf:system-source-directory :asteroid))))
         (asteroid::compile-styles
          (lambda () (when (eq failure :styles) (error "styles-CANARY"))))
         (radiance:startup
          (lambda () (when (eq failure :startup) (error "startup-CANARY"))))
         (asteroid::start-stats-polling (lambda () :started))
         (asteroid::run-server (lambda () (asteroid::start-server)))
         (asteroid::ensure-radiance-environment (lambda () nil))
         (asteroid::initialize-user-system (lambda () nil))
         (uiop:quit (lambda (&optional code finish)
                      (declare (ignore finish)) (is = 1 code) :failed)))
      (handler-case
          (ecase entry
            (:start (asteroid::start-server))
            (:run (handler-case (sb-ext:with-timeout 2 (funcall run))
                    (sb-ext:timeout () nil)))
            (:main (asteroid:-main nil nil)))
        (error () :failed)))))

(define-test station-entry-logging :parent bootstrap-event-privacy
  (dolist (entry '(:start :run :main))
    (dolist (failure '(nil :root :styles :startup))
      (with-env-vars (("ASTEROID_LOG_LEVEL" "debug")
                      ("STATION_URL" nil) ("ASTEROID_STREAM_URL" nil))
        (let* ((logger asteroid::*operational-event-logger*)
               (before (copy-list (log4cl:logger-appenders logger)))
               (level (log4cl:logger-log-level logger))
               (additive (log4cl:logger-additivity logger)))
          (multiple-value-bind (all events out err result)
              (capture-private-operation
               (lambda ()
                 (setf (log4cl:logger-log-level logger)
                       (log4cl:log-level-from-object :fatal (find-package :asteroid))
                       (log4cl:logger-additivity logger) t)
                 (multiple-value-prog1 (call-isolated-station-entry entry failure)
                   (is = (log4cl:log-level-from-object :debug (find-package :asteroid))
                       (log4cl:effective-log-level logger))
                   (false (log4cl:logger-additivity logger))
                   (is = 1 (length (remove *operational-capture-appender*
                                          (log4cl:logger-appenders logger)))))))
            (declare (ignore err))
            (is string= "" out)
            (false (search "CANARY" all))
            (if failure
                (progn (is eq :failed (first result))
                       (false (search "reason=started" events)))
                (progn (true (search "reason=started" events))
                       (is = 1 (loop for pos = (search "reason=started" events)
                                     then (search "reason=started" events :start2 (1+ pos))
                                     while pos count pos)))))
          (is equal before (log4cl:logger-appenders logger))
          (is eql level (log4cl:logger-log-level logger))
          (is eql additive (log4cl:logger-additivity logger)))))))

(define-test bootstrap-failure-is-safe :parent bootstrap-event-privacy
  (let ((original asteroid::*stream-base-url*))
    (let ((asteroid::*stream-base-url* original))
      (dolist (level '("info" "debug"))
        (with-env-vars (("ASTEROID_LOG_LEVEL" level) ("STATION_URL" nil)
                        ("ASTEROID_STREAM_URL" "http://credential-CANARY@stream.invalid"))
          (multiple-value-bind (all events out)
              (capture-private-operation
               (lambda ()
                 (with-stubbed-functions
                     ((asteroid::ensure-radiance-environment
                       (lambda () (error "bootstrap-password-CANARY~%forged")))
                      (uiop:quit
                       (lambda (&optional (code 0) finish)
                         (declare (ignore finish)) (is = 1 code) :failed)))
                   (is eq :failed (asteroid:-main '("argv-CANARY") nil)))))
            (is string= "" out)
            (false (search "CANARY" all))
            (false (search "forged" all))
            (true (search "severity=fatal component=station event=station.failure reason=startup-failed" events))))))
    (is equal original asteroid::*stream-base-url*)))

(define-test liquidsoap-condition-is-safe
  :parent bootstrap-event-privacy
  (dolist (level '("info" "debug"))
    (with-env-vars (("ASTEROID_LOG_LEVEL" level) ("ASTEROID_ENVIRONMENT" "production"))
      (multiple-value-bind (all events)
          (capture-private-operation
           (lambda ()
             (with-stubbed-functions
                 ((uiop:run-program
                   (lambda (&rest arguments) (declare (ignore arguments))
                     (error "synthetic-protocol-password-CANARY")) )
                  (radiance:api-output
                   (lambda (data &key status &allow-other-keys)
                     (declare (ignore data)) (is = 503 status))))
               (asteroid::with-error-handling
                 (asteroid::liquidsoap-command "command-password-CANARY")))))
        (false (search "CANARY" all))
        (true (search "reason=connectivity" events))))))

(define-test background-condition-privacy :parent bootstrap-event-privacy
  (dolist (environment '("production" "development"))
    (dolist (level '(nil "info" "debug"))
      (dolist (opt-in '(nil "1"))
        (with-env-vars (("ASTEROID_ENVIRONMENT" environment)
                        ("ASTEROID_LOG_LEVEL" level)
                        ("ASTEROID_DEVELOPMENT_DIAGNOSTICS" opt-in))
          (dolist (operation '(:scheduler :limiter))
            (let ((calls 0)
                  (allowed (and (equal environment "development")
                                (equal level "debug") (equal opt-in "1"))))
              (multiple-value-bind (all events out err result)
                  (capture-private-operation
                   (lambda ()
                     (with-stubbed-functions
                         ((asteroid::liquidsoap-command
                           (lambda (&rest args)
                             (declare (ignore args))
                             (incf calls)
                             (error 'asteroid::stream-connectivity-error
                                    :message (format nil "background-password-CANARY~%forged"))))
                          (database:remove
                           (lambda (&rest args)
                             (declare (ignore args))
                             (incf calls)
                             (error "background-password-CANARY~%forged"))))
                       (ecase operation
                         (:scheduler
                          (asteroid::liquidsoap-reload-and-skip
                           :max-retries 1 :retry-delay 0))
                         (:limiter (asteroid::cleanup-corrupted-rate-limits))))))
                (declare (ignore err))
                (is string= "" out)
                (is = (if (eq operation :scheduler) 2 1) calls)
                (false (first result))
                (when (eq operation :scheduler) (false (second result)))
                (true (search
                       (if (eq operation :scheduler)
                           "component=scheduler event=scheduler.failure reason=connectivity"
                           "component=limiter event=limiter.failure reason=database")
                       events))
                (if allowed
                    (true (search "background-password-CANARY" events))
                    (false (search "CANARY" all)))
                (is = (* calls (if allowed 2 1)) (count #\Newline events))))))))))

(define-test operational-emission-does-not-write-files
  :parent bootstrap-event-privacy
  (flet ((snapshot ()
           (loop for path in (directory
                              (merge-pathnames "*.log" (asdf:system-source-directory :asteroid)))
                 collect (cons path (with-open-file (in path :element-type '(unsigned-byte 8))
                                  (let ((bytes (make-array (file-length in)
                                                          :element-type '(unsigned-byte 8))))
                                    (read-sequence bytes in)
                                    bytes))))))
    (let ((before (snapshot)))
      (capture-private-operation
       (lambda ()
         (false (some (lambda (appender) (typep appender 'log4cl:file-appender))
                      (log4cl:effective-appenders asteroid::*operational-event-logger*)))
         (asteroid::emit-operational-event :error :api :request.failed :reason :unexpected)))
      (is equalp before (snapshot)))))

(define-test condition-diagnostics-use-effective-threshold
  :parent bootstrap-event-privacy
  (with-env-vars (("ASTEROID_LOG_LEVEL" "debug") ("ASTEROID_ENVIRONMENT" "development")
                  ("ASTEROID_DEVELOPMENT_DIAGNOSTICS" "1"))
    (multiple-value-bind (all events)
        (capture-private-operation
         (lambda ()
           (setf (log4cl:logger-log-level asteroid::*operational-event-logger*)
                 (log4cl:log-level-from-object :info (find-package :asteroid)))
           (private-condition-response :unexpected "effective-level-CANARY")))
      (false (search "effective-level-CANARY" all))
      (is = 1 (count #\Newline events)))))

(define-test operational-event/startup
  (with-env-vars (("ASTEROID_LOG_LEVEL" nil))
    (multiple-value-bind (captured out err)
        (call-capturing-operational-event
         (lambda ()
           (true (asteroid::emit-operational-event
                  :info :station :station.starting :reason :startup))))
      (true (search "severity=info component=station event=station.starting reason=startup" captured))
      (is = 1 (count #\Newline captured))
      (is = 1 (count #\Newline err))
      (true (search "event=station.starting" err))
      (is string= "" out))))

(define-test operational-event/rejects-unapproved-data
  (let ((canary (format nil "credential-canary~%forged-line~C" #\Escape)))
    (dolist (arguments
             (list (list :info :station :station.starting :password canary)
                   (list :info :station :station.starting :reason canary)
                   (list :info :station :station.starting :reason (make-string 100000 :initial-element #\x))
                   (list canary :station :station.starting)
                   (list :info canary :station.starting)
                   (list :info :station canary)
                   (list :info :station :station.starting :reason)
                   (list :info :station :station.starting :reason :startup :reason :startup)
                   (list :info :station :station.starting :reason (list :startup))))
      (multiple-value-bind (captured out err)
          (call-capturing-operational-event
           (lambda () (false (apply #'asteroid::emit-operational-event arguments))))
        (is string= "" captured)
        (is string= "" out)
        (is string= "" err)))))

(define-test operational-event/level-validation
  (dolist (entry '(("DEBUG" . :debug) ("info" . :info) ("warn" . :warn)
                   ("error" . :error) ("fatal" . :fatal) (nil . :prod)
                   ("prod" . :prod) (":prod" . :prod) (:prod . :prod)
                   ("" . :prod) ("credential-canary" . :prod)))
    (is eq (cdr entry) (asteroid::operational-log-level (car entry)))))

(define-test operational-event/initialization-is-idempotent
  (call-capturing-operational-event
   (lambda ()
     (asteroid::initialize-operational-events)
     (asteroid::initialize-operational-events)
     (is = 1 (length (remove *operational-capture-appender*
                            (log4cl:logger-appenders asteroid::*operational-event-logger*))))
     (false (log4cl:logger-additivity asteroid::*operational-event-logger*))
     (false (some (lambda (appender) (typep appender 'log4cl:file-appender))
                  (log4cl:effective-appenders asteroid::*operational-event-logger*))))))

(define-test operational-event/threshold
  (with-env-vars (("ASTEROID_LOG_LEVEL" "error"))
    (multiple-value-bind (captured out err)
        (call-capturing-operational-event
         (lambda () (asteroid::emit-operational-event :info :station :station.starting)))
      (is string= "" captured)
      (is string= "" out)
      (is string= "" err))))

(define-test operational-event/entry-point
  (with-env-vars (("STATION_URL" "http://127.0.0.1:8080")
                  ("ASTEROID_STREAM_URL" "http://127.0.0.1:8000"))
    (let ((events nil)
          (initializations 0)
          (asteroid::*stream-base-url* "http://127.0.0.1:8000"))
      (with-stubbed-functions
          ((asteroid::initialize-operational-events
            (lambda () (incf initializations)))
           (asteroid::emit-operational-event
            (lambda (&rest arguments)
              (is = 1 initializations)
              (push arguments events)))
           (asteroid::check-stream-url-scheme (lambda () nil))
           (asteroid::ensure-radiance-environment (lambda () nil))
           (asteroid::initialize-user-system (lambda () nil))
           (asteroid::run-server (lambda () nil)))
        (let ((*standard-output* (make-broadcast-stream)))
          (asteroid:-main nil nil)))
      (is = 1 initializations)
      (is equal '((:info :station :station.starting :reason :startup))
          (remove-if-not (lambda (event) (eq (third event) :station.starting)) events)))))
