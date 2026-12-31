;;;; SPDX-License-Identifier: AGPL-3.0-or-later
;;;; account-security.lisp - Method and session-bound form-token boundaries

(in-package :asteroid-tests)

(defun issue-test-account-token (session)
  "Issue a real random token using a mocked session boundary."
  (call-with-account-actor nil "asteroid/register"
                           #'asteroid::make-account-csrf-token
                           :token nil :session session))

(defun call-protected-account-route (endpoint method token session &key (active t))
  "Return status, mutation/lookup counts, rendered bindings, and Allow header."
  (let ((mutations 0) (lookups 0) (rendered nil)
        (fields (alexandria:alist-hash-table '(("username" . "target"))
                                           :test 'equal)))
    (call-with-account-actor
     :admin "api/asteroid/account-test"
     (lambda ()
       (dolist (field (registration-fields))
         (setf (gethash (car field) (radiance:post-data radiance:*request*)) (cdr field)))
       (with-stubbed-functions
           ((asteroid::create-user
             (lambda (&rest arguments) (declare (ignore arguments)) (incf mutations) t))
            (asteroid::find-user-by-username
             (lambda (name) (declare (ignore name)) (incf lookups) nil))
            (asteroid::find-user-by-id
             (lambda (id) (declare (ignore id)) (incf lookups) :target))
            (asteroid::activate-user
             (lambda (id) (declare (ignore id)) (incf mutations) t))
            (asteroid::deactivate-user
             (lambda (id) (declare (ignore id)) (incf mutations) t))
            (asteroid::update-user-role
             (lambda (&rest arguments) (declare (ignore arguments)) (incf mutations) t))
            (dm:field-table
             (lambda (user) (declare (ignore user)) fields))
            (asteroid::fixed-window-check
             (lambda (&rest arguments) (declare (ignore arguments)) t))
            (asteroid::load-template (lambda (name) name))
            (clip:process-to-string
             (lambda (template &rest bindings)
               (declare (ignore template)) (setf rendered bindings) "form"))
            (radiance:api-output
             (lambda (data &key (status 200) &allow-other-keys)
               (declare (ignore data))
               (setf (radiance:return-code radiance:*response*) status)
               "api-response")))
         (cond
           ((eq endpoint :register)
            (funcall (radiance:dispatch-function
                      (radiance:uri-dispatcher 'asteroid::register))))
           ((string= endpoint "asteroid/users/create")
            (radiance:call-api endpoint "name" "email" "x" "listener"))
           ((string= endpoint "asteroid/user/activate")
            (radiance:call-api endpoint "17" "0"))
           (t (radiance:call-api endpoint "17" "listener"))))
       (values (radiance:return-code radiance:*response*)
               mutations lookups rendered
               (radiance:header "Allow" radiance:*response*)))
     :method method :token token :session session :session-active active)))

(define-test account-csrf/binds-tokens-to-active-sessions
  (let* ((first (make-hash-table)) (second (make-hash-table))
         (token (issue-test-account-token first)))
    (is = 64 (length token))
    (false (member token (gethash :account-csrf-digests first) :test #'equal))
    (call-with-account-actor nil "asteroid/register"
      (lambda () (true (asteroid::valid-account-csrf-token-p token)))
      :token nil :session first)
    (call-with-account-actor nil "asteroid/register"
      (lambda () (false (asteroid::valid-account-csrf-token-p token)))
      :token nil :session second)
    (call-with-account-actor nil "asteroid/register"
      (lambda () (false (asteroid::valid-account-csrf-token-p token)))
      :token nil :session first :session-active nil)))

(define-test account-csrf/bounds-recent-form-digests
  (let* ((session (make-hash-table))
         (oldest (issue-test-account-token session))
         (recent nil))
    (dotimes (i 8) (setf recent (issue-test-account-token session)))
    (is = 8 (length (gethash :account-csrf-digests session)))
    (call-with-account-actor nil "asteroid/register"
      (lambda ()
        (false (asteroid::valid-account-csrf-token-p oldest))
        (true (asteroid::valid-account-csrf-token-p recent)))
      :token nil :session session)))

(define-test account-csrf/fails-closed-on-random-source-error
  (let ((session (make-hash-table)))
    (call-with-account-actor nil "asteroid/register"
      (lambda ()
        (with-stubbed-functions
            ((ironclad:random-data
              (lambda (&rest arguments)
                (declare (ignore arguments)) (error "Synthetic entropy failure"))))
          (fail (asteroid::make-account-csrf-token))))
      :token nil :session session)
    (is = 0 (hash-table-count session))))

(define-test account-methods/reject-wrong-method-before-account-access
  (dolist (endpoint '(:register "asteroid/users/create"
                     "asteroid/user/activate" "asteroid/user/role"))
    (dolist (method (if (eq endpoint :register)
                       '(:put :delete :head :patch :options)
                       '(:get :put :delete :head :patch :options)))
      (let ((session (make-hash-table)))
        (multiple-value-bind (status mutations lookups rendered allow)
            (call-protected-account-route endpoint method nil session)
          (declare (ignore rendered))
          (is = 405 status)
          (is = 0 mutations)
          (is = 0 lookups)
          (is string= (if (eq endpoint :register) "GET, POST" "POST") allow)
          (is = 0 (hash-table-count session)))))))

(define-test account-csrf/rejects-missing-invalid-and-cross-session-tokens
  (let* ((other (make-hash-table))
         (foreign (issue-test-account-token other)))
    (dolist (endpoint '(:register "asteroid/users/create"
                       "asteroid/user/activate" "asteroid/user/role"))
      (dolist (candidate (list nil "" '("invalid") (make-string 64 :initial-element #\z)
                              (make-string 64 :initial-element #\0) foreign))
        (let ((session (make-hash-table)))
          (multiple-value-bind (status mutations lookups)
              (call-protected-account-route endpoint :post candidate session)
            (is = 403 status)
            (is = 0 mutations)
            (is = 0 lookups)
            (is = 0 (hash-table-count session))))))))

(define-test account-csrf/accepts-legitimate-posts
  (dolist (endpoint '(:register "asteroid/users/create"
                     "asteroid/user/activate" "asteroid/user/role"))
    (let* ((session (make-hash-table))
           (token (issue-test-account-token session)))
      (multiple-value-bind (status mutations)
          (call-protected-account-route endpoint :post token session)
        (is = (if (eq endpoint :register) 303 200) status)
        (is = 1 mutations)))))

(define-test account-csrf/rejects-expired-session-before-account-access
  (let* ((session (make-hash-table)) (token (issue-test-account-token session)))
    (dolist (endpoint '(:register "asteroid/users/create"
                       "asteroid/user/activate" "asteroid/user/role"))
      (multiple-value-bind (status mutations lookups)
          (call-protected-account-route endpoint :post token session :active nil)
        (is = 403 status)
        (is = 0 mutations)
        (is = 0 lookups)))))

(define-test account-registration/get-ignores-submitted-account-fields
  (let ((session (make-hash-table)))
    (multiple-value-bind (status mutations lookups rendered)
        (call-protected-account-route :register :get nil session)
      (is = 200 status)
      (is = 0 mutations)
      (is = 0 lookups)
      (true (stringp (getf rendered :csrf-token)))
      (is string= "display: none;" (getf rendered :display-error))
      (multiple-value-bind (post-status post-mutations)
          (call-protected-account-route :register :post (getf rendered :csrf-token) session)
        (is = 303 post-status)
        (is = 1 post-mutations)))))
