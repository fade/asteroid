;;;; SPDX-License-Identifier: AGPL-3.0-or-later
;;;; authorization.lisp - Account creation and management-page access

(in-package :asteroid-tests)

(defun call-with-account-actor (actor path thunk
                                &key (method :post) (token :valid)
                                  (session (make-hash-table)) (session-active t))
  "Call THUNK with mocked account/session boundaries and an optional form token."
  (let ((radiance:*request*
          (make-instance 'radiance:request :uri (radiance:make-uri :path path)
                                          :http-method method))
        (radiance:*response* (make-instance 'radiance:response)))
    (with-stubbed-functions
        ((asteroid::signup-admission-check
          (lambda (kind) (declare (ignore kind)) (values t 0)))
         (asteroid::get-current-user (lambda () actor))
         (asteroid::user-has-role-p
          (lambda (user role) (and user (eq user role))))
         (session:start (lambda (&optional ignored) (declare (ignore ignored)) session))
         (session:get (lambda (&optional ignored)
                        (declare (ignore ignored)) (when session-active session)))
         (session:field
          (lambda (owner &optional (field nil field-p))
            (gethash (if field-p field owner) session)))
         ((setf session:field)
          (lambda (value owner &optional (field nil field-p))
            (setf (gethash (if field-p field owner) session) value))))
      (when token
        (setf (gethash "csrf-token" (radiance:post-data radiance:*request*))
              (if (eq token :valid) (asteroid::make-account-csrf-token) token)))
      (funcall thunk))))

(defun call-account-creation (actor role &optional (created t))
  "Return the response status and captured creation calls for ACTOR and ROLE."
  (let ((calls ()))
    (values
     (call-with-account-actor
      actor "api/asteroid/users/create"
      (lambda ()
        (with-stubbed-functions
            ((asteroid::create-user
              (lambda (&rest arguments)
                (push arguments calls)
                created))
             (radiance:api-output
              (lambda (data &key (status 200) &allow-other-keys)
                (declare (ignore data))
                status)))
          (radiance:call-api "asteroid/users/create"
                             "new-user" "new@example.invalid" "test-password" role))))
     (nreverse calls))))

(define-test account-creation/denies-non-administrators
  (dolist (actor '(nil :listener :dj))
    (multiple-value-bind (status calls) (call-account-creation actor "admin")
      (is = 403 status)
      (false calls))))

(define-test account-creation/accepts-administrator-role-choices
  (loop for role in '("listener" "DJ" "Admin")
        for expected in '(:listener :dj :admin)
        do (multiple-value-bind (status calls) (call-account-creation :admin role)
             (is = 200 status)
             (is equal
                 (list (list "new-user" "new@example.invalid" "test-password"
                             :role expected :active t))
                 calls))))

(define-test account-creation/rejects-invalid-roles-without-interning
  (let* ((role "INVALID-ACCOUNT-ROLE-FOR-TEST")
         (before (find-symbol role :keyword)))
    (dolist (invalid (list role "" nil '("admin") :admin))
      (multiple-value-bind (status calls) (call-account-creation :admin invalid)
        (is = 400 status)
        (false calls)))
    (is eq before (find-symbol role :keyword))))

(define-test account-creation/reports-insertion-failure
  (multiple-value-bind (status calls) (call-account-creation :admin "listener" nil)
    (is = 500 status)
    (is = 1 (length calls))))

(defun call-users-management (actor)
  "Return for ACTOR:
page output
template loads
render count
status
redirect."
  (let ((loads ()) (renders 0))
    (call-with-account-actor
     actor "asteroid/admin/user"
     (lambda ()
       (setf (radiance:http-method radiance:*request*) :get)
       (let ((output
               (with-stubbed-functions
                   ((asteroid::load-template
                     (lambda (name) (push name loads) :users-template))
                    (clip:process-to-string
                     (lambda (template &rest arguments)
                       (true (stringp (getf arguments :csrf-token)))
                       (is string= "no-store" (radiance:header "Cache-Control"
                                                              radiance:*response*))
                       (is eq :users-template template)
                       (incf renders)
                       "users-page")))
                 (funcall
                  (radiance:dispatch-function
                   (radiance:uri-dispatcher 'asteroid::users-management))))))
         (values output (nreverse loads) renders
                 (radiance:return-code radiance:*response*)
                 (radiance:header "Location" radiance:*response*)))))))

(defun call-account-mutation (actor endpoint input &key (found t))
  "Return status, account lookups, and mutations for ACTOR's account request."
  (let ((lookups ()) (mutations ())
        (fields (alexandria:alist-hash-table '(("username" . "target-user"))
                                           :test 'equal)))
    (values
     (call-with-account-actor
      actor (concatenate 'string "api/" endpoint)
      (lambda ()
        (with-stubbed-functions
            ((asteroid::find-user-by-id
              (lambda (id) (push id lookups) (when found :target-user)))
             (dm:field-table
              (lambda (user) (declare (ignore user)) fields))
             (asteroid::activate-user
              (lambda (id) (push (list :activate id) mutations) t))
             (asteroid::deactivate-user
              (lambda (id) (push (list :deactivate id) mutations) t))
             (asteroid::update-user-role
              (lambda (id role) (push (list :role id role) mutations) t))
             (radiance:api-output
              (lambda (data &key (status 200) &allow-other-keys)
                (declare (ignore data))
                status)))
          (radiance:call-api endpoint "17" input))))
     (nreverse lookups)
     (nreverse mutations))))

(define-test account-mutations/denies-non-administrators-before-lookup
  (dolist (actor '(nil :listener :dj))
    (dolist (request '(("asteroid/user/activate" "0")
                       ("asteroid/user/activate" "1")
                       ("asteroid/user/role" "admin")
                       ("asteroid/user/role" ("invalid"))))
      (multiple-value-bind (status lookups mutations)
          (call-account-mutation actor (first request) (second request))
        (is = 403 status)
        (false lookups)
        (false mutations)))))

(define-test account-activation/accepts-administrator-state-changes
  (loop for input in '(0 "0" 1 "1")
        for action in '(:deactivate :deactivate :activate :activate)
        do (multiple-value-bind (status lookups mutations)
               (call-account-mutation :admin "asteroid/user/activate" input)
             (is = 200 status)
             (is equal '("17") lookups)
             (is equal (list (list action "17")) mutations))))

(define-test account-role-change/accepts-administrator-role-choices
  (loop for input in '("listener" "DJ" "Admin")
        for role in '(:listener :dj :admin)
        do (multiple-value-bind (status lookups mutations)
               (call-account-mutation :admin "asteroid/user/role" input)
             (is = 200 status)
             (is equal '("17") lookups)
             (is equal (list (list :role "17" role)) mutations))))

(define-test account-role-change/rejects-invalid-roles-without-interning
  (let* ((input "INVALID-ROLE-CHANGE-FOR-TEST")
         (before (find-symbol input :keyword)))
    (dolist (invalid (list input "" nil '("admin") :admin))
      (multiple-value-bind (status lookups mutations)
          (call-account-mutation :admin "asteroid/user/role" invalid)
        (declare (ignore lookups))
        (is = 400 status)
        (false mutations)))
    (is eq before (find-symbol input :keyword))))

(define-test account-mutations/reports-missing-target-without-mutation
  (dolist (request '(("asteroid/user/activate" "0") ("asteroid/user/role" "listener")))
    (multiple-value-bind (status lookups mutations)
        (call-account-mutation :admin (first request) (second request) :found nil)
      (is = 404 status)
      (is equal '("17") lookups)
      (false mutations))))

(define-test users-management/denies-non-administrators-before-rendering
  (dolist (actor '(nil :listener :dj))
    (multiple-value-bind (output loads renders status location)
        (call-users-management actor)
      (is string= "" output)
      (false loads)
      (is = 0 renders)
      (is = 307 status)
      (is string= "/asteroid/login" location))))

(define-test users-management/renders-for-administrators
  (multiple-value-bind (output loads renders status location)
      (call-users-management :admin)
    (is string= "users-page" output)
    (is equal '("users") loads)
    (is = 1 renders)
    (is = 200 status)
    (false location)))
