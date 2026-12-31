;;;; SPDX-License-Identifier: AGPL-3.0-or-later
;;;; user-management.lisp - User Management System for Asteroid Radio
;;;; Core user management functionality and database operations

(in-package :asteroid)

;; User roles and permissions
(defparameter *user-roles* '(:listener :dj :admin))

;; User management functions

(defun unicode-whitespace-p (character)
  "Return true for characters with the Unicode White_Space property."
  (let ((code (char-code character)))
    (or (<= #x0009 code #x000d)
        (<= #x2000 code #x200a)
        (member code '(#x0020 #x0085 #x00a0 #x1680 #x2028 #x2029
                       #x202f #x205f #x3000)))))

(defun valid-new-username-p (username)
  "Accept 3-50 Unicode scalar characters without whitespace or control characters."
  (and (stringp username)
       (<= 3 (length username) 50)
       (every (lambda (character)
                (let ((code (char-code character)))
                  (and (<= 0 code #x10ffff)
                       (not (<= #xd800 code #xdfff))
                       (not (< code #x20))
                       (not (<= #x7f code #x9f))
                       (not (unicode-whitespace-p character)))))
              username)))

(defun new-account-input-error (username email password)
  "Return an input error message, or NIL without modifying account strings."
  (cond
    ((not (valid-new-username-p username))
     "Username must contain 3-50 Unicode characters without whitespace or control characters")
    ((not (and (stringp email) (plusp (length email))))
     "Email is required")
    ((not (and (stringp password) (plusp (length password))))
     "Password is required")))

(defun registration-input-error (username email password confirmation)
  "Return an account or password-confirmation error message, or NIL."
  (or (new-account-input-error username email password)
      (cond
        ((not (stringp confirmation)) "Password confirmation is required")
        ((not (string= password confirmation)) "Passwords do not match"))))

(defun create-user (username email password &key (role :listener) (active t))
  "Create a new user account; signal VALIDATION-ERROR before hashing invalid inputs."
  (let ((message (new-account-input-error username email password)))
    (when message
      (error 'validation-error :message message)))
  (let ((user (dm:hull "USERS"))
        (password-hash (hash-password password)))
    (setf (dm:field user "username") username
          (dm:field user "email") email
          (dm:field user "password-hash") password-hash
          (dm:field user "role") (string-downcase (symbol-name role))
          (dm:field user "active") (if active 1 0)
          ;; Let database defaults handle created-date (CURRENT_TIMESTAMP)
          (dm:field user "last-login") nil)
    (handler-case
        (db:with-transaction ()
          (dm:insert user)
          t)
      (error ()
        (emit-operational-event :error :auth :auth.failure :reason :create)
        nil))))

(defun find-user-by-username (username)
  "Find a user by username."
  (handler-case (dm:get-one "USERS" (db:query (:= 'username username)))
    (error (condition)
      (emit-operational-event :error :auth :auth.failure :reason :lookup)
      (error condition))))

(defun find-user-by-id (user-id)
  "Find a user by ID."
  (handler-case
      (let ((id (if (stringp user-id) (parse-integer user-id) user-id)))
        (dm:get-one "USERS" (db:query (:= '_id id))))
    (error (condition)
      (emit-operational-event :error :auth :auth.failure :reason :lookup)
      (error condition))))

(defun authenticate-user (username password)
  "Authenticate an active account and update its last-login timestamp."
  (let ((user (find-user-by-username username)))
    (if (and user (= 1 (dm:field user "active"))
             (verify-password password (dm:field user "password-hash")))
        (progn
          (handler-case
              (progn
                (setf (dm:field user "last-login")
                      (format-timestamp-iso8601 (local-time:now)))
                (data-model-save user))
            (error ()
              (emit-operational-event :warn :auth :auth.failure :reason :last-login)))
          (emit-operational-event :debug :auth :auth.result :reason :accepted)
          user)
        (progn
          (emit-operational-event :debug :auth :auth.result :reason :denied)
          nil))))

(defun hash-password (password)
  "Hash a password using ironclad"
  (let ((digest (ironclad:make-digest :sha256)))
    (ironclad:update-digest digest (babel:string-to-octets password))
    (ironclad:byte-array-to-hex-string (ironclad:produce-digest digest))))

(defun verify-password (password hash)
  "Verify a password against its hash without logging either value."
  (string= (hash-password password) hash))

(defun reset-user-password (username new-password)
  "Reset the account password and verify the stored hash without logging it."
  (let ((user (find-user-by-username username)))
    (when user
      (handler-case
          (let ((new-hash (hash-password new-password)))
            (setf (dm:field user "password-hash") new-hash)
            (data-model-save user)
            (let* ((updated-user (find-user-by-username username))
                   (match (string= (dm:field updated-user "password-hash") new-hash)))
              (unless match
                (emit-operational-event :warn :auth :auth.failure :reason :verification))
              match))
        (error ()
          (emit-operational-event :error :auth :auth.failure :reason :reset)
          nil)))))

(defun user-has-role-p (user role)
  "Check if user has the specified role"
  (when user
    (let* ((role-value (dm:field user "role"))
           (user-role (intern (string-upcase role-value) :keyword)))
      (or (eq user-role role)
          (and (eq role :listener) (member user-role '(:dj :admin)))
          (and (eq role :dj) (eq user-role :admin))))))

(defun get-current-user ()
  "Return the session's existing active account, or NIL on lookup failure."
  (handler-case
      (let ((user-id (session:field "user-id")))
        (when user-id
          (let ((user (handler-case (find-user-by-id user-id)
                        (error () nil))))
            (when (and user (eql 1 (dm:field user "active"))) user))))
    (error ()
      (emit-operational-event :error :auth :auth.failure :reason :lookup)
      nil)))

(defun get-current-user-id ()
  "Return the active session account's ID, or NIL."
  (let ((user (get-current-user)))
    (when user (dm:id user))))

(defun get-auth-state-js-var ()
  "Builds a JavaScript variable definition with the current authentication state
   for a request. The variable definition is a string ready to be injected in a
   template file."
  (let ((user (get-current-user)))
    (format nil "var AUTHSTATE = ~a"
            (cl-json:encode-json-to-string
             `(("loggedIn" .  ,(when user t))
               ("isAdmin" . ,(when (and user (user-has-role-p user :admin)) t))
               ("username" . ,(when user (dm:field user "username"))))))))

(defun require-authentication (&key (api nil))
  "Return T for an active account; otherwise emit a denial and return NIL."
  (if (get-current-user)
      t
      (let ((uri (radiance:path (radiance:uri radiance:*request*))))
        (if (or api (search "/api/" uri) (search "api/" uri))
            (api-output '(("status" . "error") ("message" . "Authentication required"))
                        :status 401)
            (radiance:redirect "/asteroid/login"))
        nil)))

(defun require-role (role &key (api nil))
  "Return T for an active account with ROLE; otherwise deny and return NIL."
  (let ((user (get-current-user))
        (uri (radiance:path (radiance:uri radiance:*request*))))
    (if (and user (user-has-role-p user role))
        t
        (progn
          (unless (or api (search "/api/" uri) (search "api/" uri))
            (radiance:redirect "/asteroid/login"))
          nil))))

(defun account-id (value)
  "Return a positive signed-64-bit account ID, or signal VALIDATION-ERROR."
  (let ((id (cond ((integerp value) value)
                  ((and (stringp value) (<= 1 (length value) 19)
                        (every (lambda (character) (find character "0123456789")) value))
                   (parse-integer value)))))
    (unless (and id (<= 1 id 9223372036854775807))
      (error 'validation-error :message "Invalid account ID"))
    id))

(defun change-user-access (user-id &key (role nil role-p) (active nil active-p)
                                       (actor-id (session:field "user-id")))
  "Change one account's role or active state under a shared database table lock.
Recheck the actor, reject self-deactivation, and retain an active administrator."
  (unless actor-id
    (error 'authorization-error :message "Administrator access required"))
  (let ((target-id (account-id user-id)) (actor-id (account-id actor-id)))
    (when (or (eq role-p active-p)
              (and role-p (not (member role *user-roles*)))
              (and active-p (not (member active '(0 1) :test #'eql))))
      (error 'validation-error :message "Invalid account access change"))
    (handler-case
        (db:with-transaction ()
          (unless (equal "read committed" (gethash "isolation" (first
                    (rdb:sql "SELECT current_setting('transaction_isolation') AS isolation"))))
            (error 'database-error :message "Account changes require read committed isolation"))
          (rdb:sql "SET LOCAL lock_timeout = '2s'")
          (rdb:sql "LOCK TABLE \"USERS\" IN SHARE ROW EXCLUSIVE MODE")
          (let ((actor (first (rdb:sql "SELECT role, active FROM \"USERS\" WHERE _id=?"
                                      actor-id)))
                (target (first (rdb:sql "SELECT role, active FROM \"USERS\" WHERE _id=?"
                                       target-id))))
            (unless (and actor (eql 1 (gethash "active" actor))
                         (equalp "admin" (gethash "role" actor)))
              (error 'authorization-error :message "Administrator access required"))
            (unless target (error 'not-found-error :message "User not found"))
            (when (and active-p (zerop active) (= target-id actor-id))
              (error 'authorization-error :message "You cannot deactivate your own account"))
            (when (and (eql 1 (gethash "active" target))
                       (equalp "admin" (gethash "role" target))
                       (or (and role-p (not (eq role :admin)))
                           (and active-p (zerop active)))
                       (not (first (rdb:sql
                            "SELECT _id FROM \"USERS\" WHERE active=1
                             AND lower(role)='admin' AND _id<>? LIMIT 1" target-id))))
              (error 'authorization-error :message "An active administrator must remain"))
            (unless (= 1 (length
                     (if role-p
                         (rdb:sql "UPDATE \"USERS\" SET role=? WHERE _id=? RETURNING _id"
                                  (string-downcase (symbol-name role)) target-id)
                         (rdb:sql "UPDATE \"USERS\" SET active=? WHERE _id=? RETURNING _id"
                                  active target-id))))
              (error 'database-error :message "Account change did not update one account"))
            t))
      (asteroid-error (condition) (error condition))
      (error () (error 'database-error :message "Account access change failed")))))

(defun update-user-role (user-id new-role)
  "Set USER-ID's role through the transactional administrator checks."
  (change-user-access user-id :role new-role))

(defun deactivate-user (user-id)
  "Deactivate USER-ID through the transactional administrator checks."
  (change-user-access user-id :active 0))

(defun activate-user (user-id)
  "Activate USER-ID through the transactional administrator checks."
  (change-user-access user-id :active 1))

(defun get-all-users ()
  "Return all stored accounts without logging account data."
  (dm:get "USERS" (db:query :all)))

(defun get-user-stats ()
  "Get user statistics"
  (let ((all-users (get-all-users)))
    `(("total-users" . ,(length all-users))
      ("active-users" . ,(count-if (lambda (user) (= 1 (dm:field user "active"))) all-users))
      ("listeners" . ,(count-if (lambda (user) 
                                  (let ((role (dm:field user "role")))
                                    (string= role "listener"))) all-users))
      ("djs" . ,(count-if (lambda (user) 
                            (let ((role (dm:field user "role")))
                              (string= role "dj"))) all-users))
      ("admins" . ,(count-if (lambda (user) 
                               (let ((role (dm:field user "role")))
                                 (string= role "admin"))) all-users)))))

(defun create-default-admin ()
  "Create default admin user if no admin exists"
  (let ((existing-admins (remove-if-not 
                          (lambda (user) 
                            (let ((role (dm:field user "role")))
                              (string= role "admin")))
                          (get-all-users))))
    (unless existing-admins
      (create-user "admin" "admin@asteroid.radio" "asteroid123" :role :admin :active t))))

(defun initialize-user-system ()
  "Initialize the user management system"
  nil
  ;; Skip database check at startup - database queries hang with current setup
  ;; Try immediate initialization first
  #+nil
  (handler-case
      (progn
        (create-default-admin)
        nil)
    (error ()
      ;; Fallback to delayed initialization
      (bt:make-thread 
       (lambda ()
         (dotimes (a 5)
           (unless (db:connected-p)
             (sleep 3)) ; Give database more time to initialize
           (handler-case
               (progn
                 (create-default-admin)
                 (return))
             (error ()
               nil))))
       :name "user-init"))))

(defun dump-users (users)
  (with-open-file (s "userdump.csv" :direction :output :if-exists :supersede)
    (loop for user in users
          do
             (let* ((_id (dm:field user "_id"))
                    (username (dm:field user "username"))
                    (email (dm:field user "email"))
                    (password-hash (dm:field user "password-hash"))
                    (role (dm:field user "role"))
                    (active (dm:field user "active"))
                    (created-date (dm:field user "created-date"))
                    (last-login (dm:field user "last-login")))
               (format s "~&~{~A~^,~}~%" (list _id username email password-hash role active created-date last-login))
               (finish-output s)))))

(defun get-users-from-csv (filename)
  (with-open-file (s filename :direction :input)
    (let ((csv-data (cl-csv:read-csv s)))
      csv-data)))

(defun ensure-users (filename)
  (loop for (_id username email password-hash role active created-date last-login)
          in (get-users-from-csv filename)
        do (let ((user (dm:hull "USERS")))
             (setf (dm:field user "username") username
                   (dm:field user "email") email
                   (dm:field user "password-hash") password-hash
                   (dm:field user "role") role
                   (dm:field user "active") active
                   (dm:field user "created-date") created-date
                   (dm:field user "last-login") nil)
             (handler-case
                 (db:with-transaction () (dm:insert user) nil)
               (error ()
                 (emit-operational-event :error :auth :auth.failure :reason :import))))))
