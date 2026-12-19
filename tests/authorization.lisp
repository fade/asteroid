;;;; SPDX-License-Identifier: AGPL-3.0-or-later
;;;; authorization.lisp - Account creation and management-page access

(in-package :asteroid-tests)

(defun call-with-account-actor (actor path thunk)
  "Call THUNK with a request and mocked account lookup for ACTOR's role."
  (let ((radiance:*request*
          (make-instance 'radiance:request :uri (radiance:make-uri :path path)))
        (radiance:*response* (make-instance 'radiance:response)))
    (with-stubbed-functions
        ((asteroid::get-current-user (lambda () actor))
         (asteroid::user-has-role-p
          (lambda (user role) (and user (eq user role)))))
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
  "Return page output, template loads, render count, status, and redirect for ACTOR."
  (let ((loads ()) (renders 0))
    (call-with-account-actor
     actor "asteroid/admin/user"
     (lambda ()
       (let ((output
               (with-stubbed-functions
                   ((asteroid::load-template
                     (lambda (name) (push name loads) :users-template))
                    (clip:process-to-string
                     (lambda (template &rest arguments)
                       (declare (ignore arguments))
                       (is eq :users-template template)
                       (incf renders)
                       "users-page")))
                 (funcall
                  (radiance:dispatch-function
                   (radiance:uri-dispatcher 'asteroid::users-management))))))
         (values output (nreverse loads) renders
                 (radiance:return-code radiance:*response*)
                 (radiance:header "Location" radiance:*response*)))))))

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
