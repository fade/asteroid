;;;; SPDX-License-Identifier: AGPL-3.0-or-later
(in-package :asteroid)

(defvar *operational-event-logger*
  (log4cl:make-logger '("asteroid" "operational")))

(defun operational-log-level (value)
  "Return an accepted application log setting, defaulting to :PROD."
  (or (and (eq value :prod) :prod)
      (and (stringp value) (<= (length value) 6)
           (cdr (assoc value '(("prod" . :prod) (":prod" . :prod)
                               ("debug" . :debug) ("info" . :info) ("warn" . :warn)
                               ("error" . :error) ("fatal" . :fatal))
                       :test #'string-equal)))
      :prod))

(defun operational-event-message (severity component event fields)
  "Encode an allowlisted event as a bounded line without formatting rejected inputs."
  (let* ((level (case severity (:debug "debug") (:info "info") (:warn "warn")
                              (:error "error") (:fatal "fatal")))
         (schema (assoc event
                   '((:station.starting :station :startup)
                     (:auth.result :auth :accepted :denied)
                     (:auth.failure :auth :lookup :session :create :reset :last-login :verification :initialize :import)
                     (:request.failed :api :database :stream :connectivity :application :unexpected)
                     (:stream.scheme :stream :match :mismatch :malformed :derived :default)
                     (:scheduler.failure :scheduler :connectivity)
                     (:limiter.failure :limiter :database)
                     (:station.failure :station :root :stats-start :stats-stop :environment :asset :metadata :skip :startup-failed)
                     (:station.state :station :started :stopped :running :interrupt :environment :slynk)))))
    (when (and level schema (eq component (second schema))
               (or (and (eq event :station.starting) (null fields))
                   (and (consp fields) (eq (first fields) :reason)
                        (consp (rest fields)) (null (cddr fields))
                        (member (second fields) (cddr schema) :test #'eq))))
      (format nil "severity=~A component=~A event=~A~@[ reason=~A~]"
              level (string-downcase (symbol-name component))
              (string-downcase (symbol-name event))
              (when fields (string-downcase (symbol-name (second fields))))))))

(defvar *operational-events-active* nil)

(defun initialize-operational-events ()
  "Install one non-additive stderr appender and the validated environment threshold."
  (let ((logger *operational-event-logger*))
    (setf (log4cl:logger-additivity logger) nil
          (log4cl:logger-log-level logger)
          (log4cl:log-level-from-object
           (let ((setting (operational-log-level (uiop:getenv "ASTEROID_LOG_LEVEL"))))
       (if (eq setting :prod) :info setting))
           (find-package :asteroid)))
    (log4cl:remove-all-appenders logger)
    (log4cl:add-appender
     logger
     (make-instance 'log4cl:fixed-stream-appender
                    :stream (make-synonym-stream '*error-output*)
                    :immediate-flush t
                    :layout (make-instance 'log4cl:pattern-layout
                                           :conversion-pattern "%m%n"))))
  (values))

(defun call-with-operational-events (thunk)
  "Configure logging once within a startup call chain and return THUNK's values."
  (if *operational-events-active*
      (funcall thunk)
      (let ((*operational-events-active* t))
        (initialize-operational-events)
        (funcall thunk))))

(defun emit-operational-event (severity component event &rest fields)
  "Return true for an accepted event, even if filtered; reject other inputs silently."
  (let ((message (operational-event-message severity component event fields)))
    (when message
      (ecase severity
        (:debug (log:debug :logger *operational-event-logger* "~A" message))
        (:info (log:info :logger *operational-event-logger* "~A" message))
        (:warn (log:warn :logger *operational-event-logger* "~A" message))
        (:error (log:error :logger *operational-event-logger* "~A" message))
        (:fatal (log:fatal :logger *operational-event-logger* "~A" message)))
      t)))

(defclass bounded-condition-stream (sb-gray:fundamental-character-output-stream)
  ((text :initform (make-array 0 :element-type 'character :adjustable t :fill-pointer 0)
         :reader diagnostic-text)))

(defmethod sb-gray:stream-write-char ((stream bounded-condition-stream) character)
  (let ((text (diagnostic-text stream)))
    (when (< (length text) 256)
      (vector-push-extend (if (<= 32 (char-code character) 126) character #\Space) text)))
  character)

(defmethod sb-gray:stream-write-string ((stream bounded-condition-stream) string
                                       &optional (start 0) end)
  (loop for index from start below (min (or end (length string))
                                       (+ start (- 256 (length (diagnostic-text stream)))))
        do (sb-gray:stream-write-char stream (char string index)))
  string)

(defun bounded-condition-message (condition)
  "Render only CONDITION's existing report, limited to 256 printable ASCII characters."
  (let ((stream (make-instance 'bounded-condition-stream))
        (*print-level* 3) (*print-length* 8) (*print-circle* t) (*print-readably* nil))
    (handler-case (princ condition stream)
      (error () (return-from bounded-condition-message "unavailable")))
    (diagnostic-text stream)))

(defun development-condition-diagnostics-p ()
  "Require explicit development diagnostics and the effective debug threshold."
  (and (equal "development" (uiop:getenv "ASTEROID_ENVIRONMENT"))
       (equal "1" (uiop:getenv "ASTEROID_DEVELOPMENT_DIAGNOSTICS"))
       (= (log4cl:effective-log-level *operational-event-logger*)
          (log4cl:log-level-from-object :debug (find-package :asteroid)))))

(defun report-condition-failure (reason condition)
  "Emit a safe failure; render existing condition text only with development debug opt-in."
  (when (member reason '(:database :stream :connectivity :application :unexpected))
    (emit-operational-event :error :api :request.failed :reason reason)
    (when (development-condition-diagnostics-p)
      (log:debug :logger *operational-event-logger*
                 "severity=debug component=api event=request.diagnostic reason=~A detail=~A"
                 (string-downcase (symbol-name reason)) (bounded-condition-message condition))))
  nil)

(defun report-background-condition-failure (component reason condition)
  "Emit a bounded background failure with explicitly gated development detail."
  (let ((event (cond ((and (eq component :scheduler) (eq reason :connectivity))
                     :scheduler.failure)
                    ((and (eq component :limiter) (eq reason :database))
                     :limiter.failure))))
    (when event
      (emit-operational-event :warn component event :reason reason)
      (when (development-condition-diagnostics-p)
        (log:debug :logger *operational-event-logger*
                   "severity=debug component=~A event=condition.diagnostic reason=~A detail=~A"
                   (string-downcase (symbol-name component))
                   (string-downcase (symbol-name reason))
                   (bounded-condition-message condition)))))
  nil)
