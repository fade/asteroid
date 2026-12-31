;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package :asteroid-tests)

(defun call-with-stored-account (account thunk &key (id 17) lookup-error
                                                 (method :post) (token :valid))
  "Call THUNK with real account gates and synthetic stored-account boundaries."
  (let ((current-user (fdefinition 'asteroid::get-current-user))
        (role-check (fdefinition 'asteroid::user-has-role-p))
        (session (make-hash-table :test 'equal))
        (fields (alexandria:alist-hash-table account :test 'equal)))
    (setf (gethash "user-id" session) id)
    (call-with-account-actor
     nil "api/asteroid/users"
     (lambda ()
       (with-stubbed-functions
           ((asteroid::get-current-user current-user)
            (asteroid::user-has-role-p role-check)
            (asteroid::find-user-by-id
             (lambda (target)
               (is eql id target)
               (when lookup-error (error "Synthetic account storage failure."))
               account))
            (dm:field-table (lambda (user) (declare (ignore user)) fields))
            (dm:id (lambda (user) (cdr (assoc "_id" user :test #'equal)))))
         (funcall thunk)))
     :session session :method method :token token)))

(define-test sessions/reject-inactive-missing-and-storage-failures
  (dolist (account '(nil (("_id" . 17) ("active" . 0) ("role" . "admin"))
                        (("_id" . 17) ("active" . nil) ("role" . "admin"))))
    (call-with-stored-account
     account
     (lambda ()
       (false (asteroid::get-current-user))
       (false (asteroid::get-current-user-id))
       (false (asteroid::require-role :admin :api t))
       (with-stubbed-functions
           ((radiance:api-output
             (lambda (data &key (status 200) &allow-other-keys)
               (declare (ignore data))
               (is = 401 status)
               :non-nil-response)))
         (false (asteroid::require-authentication :api t))))))
  (call-with-stored-account
   nil
   (lambda ()
     (false (asteroid::get-current-user))
     (false (asteroid::get-current-user-id)))
   :lookup-error t)
  (call-with-stored-account
   '(("_id" . 17) ("active" . 1) ("role" . "admin"))
   (lambda () (false (asteroid::get-current-user))) :id nil))

(define-test sessions/accept-active-accounts-with-current-roles
  (dolist (role '("listener" "dj" "admin"))
    (let ((account (list '("_id" . 17) '("active" . 1) (cons "role" role))))
      (call-with-stored-account
       account
       (lambda ()
         (is eq account (asteroid::get-current-user))
         (is = 17 (asteroid::get-current-user-id))
         (true (asteroid::require-authentication :api t))
         (is eql (string= "admin" role) (asteroid::require-role :admin :api t)))))))

(define-test sessions/redirect-denial-returns-nil
  (call-with-stored-account
   nil
   (lambda ()
     (setf (radiance:uri radiance:*request*) (radiance:make-uri :path "asteroid/admin"))
     (false (asteroid::require-authentication))
     (is string= "/asteroid/login" (radiance:header "Location" radiance:*response*))
     (false (asteroid::require-role :admin)))))

(defun call-account-administration (account endpoint &key (method :post) (token :valid))
  "Return status and boundary calls for an account-list, statistics, or reset request."
  (let ((calls nil))
    (values
     (call-with-stored-account
      account
      (lambda ()
        (with-stubbed-functions
            ((asteroid::get-all-users (lambda () (push :list calls) nil))
             (asteroid::get-user-stats (lambda () (push :stats calls) nil))
             (asteroid::find-user-by-username
              (lambda (name) (push (list :lookup name) calls) :target))
             (asteroid::reset-user-password
              (lambda (name password) (push (list :reset name password) calls) t))
             (radiance:api-output
              (lambda (data &key (status 200) &allow-other-keys)
                (declare (ignore data)) status)))
          (if (equal endpoint "asteroid/admin/reset-password")
              (radiance:call-api endpoint "target" "new-password")
              (radiance:call-api endpoint))))
      :method method :token token)
     (nreverse calls))))

(define-test account-administration/denies-inactive-and-non-administrators
  (dolist (account '(nil
                    (("_id" . 17) ("active" . 0) ("role" . "admin"))
                    (("_id" . 17) ("active" . 1) ("role" . "listener"))
                    (("_id" . 17) ("active" . 1) ("role" . "dj"))))
    (dolist (endpoint '("asteroid/users" "asteroid/user-stats"
                        "asteroid/admin/reset-password"))
      (multiple-value-bind (status calls) (call-account-administration account endpoint)
        (is = 403 status)
        (false calls)))))

(define-test account-administration/permits-active-administrators
  (let ((account '(("_id" . 17) ("active" . 1) ("role" . "admin"))))
    (loop for endpoint in '("asteroid/users" "asteroid/user-stats"
                            "asteroid/admin/reset-password")
          for expected in '((:list) (:stats)
                            ((:lookup "target") (:reset "target" "new-password")))
          do (multiple-value-bind (status calls)
                 (call-account-administration account endpoint)
               (is = 200 status)
               (is equal expected calls)))))

(define-test account-administration/reset-requires-post-and-session-token
  (let ((account '(("_id" . 17) ("active" . 1) ("role" . "admin"))))
    (dolist (method '(:get :put :delete))
      (multiple-value-bind (status calls)
          (call-account-administration account "asteroid/admin/reset-password" :method method)
        (is = 405 status)
        (false calls)))
    (dolist (token '(nil "" "invalid-token"))
      (multiple-value-bind (status calls)
          (call-account-administration account "asteroid/admin/reset-password" :token token)
        (is = 403 status)
        (false calls)))))
