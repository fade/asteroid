;;;; SPDX-License-Identifier: AGPL-3.0-or-later
;;;; signup-admission.lisp - Fixed-window transitions and request boundaries

(in-package :asteroid-tests)

(define-test signup-window/admission-and-exhaustion
  (multiple-value-bind (allowed start count retry)
      (asteroid::signup-window-step 100 100 6 7 60)
    (true allowed) (is = 100 start) (is = 7 count) (is = 0 retry))
  (multiple-value-bind (allowed start count retry)
      (asteroid::signup-window-step 110 100 7 7 60)
    (false allowed) (is = 100 start) (is = 7 count) (is = 50 retry)))

(define-test signup-window/resets-at-boundary
  (multiple-value-bind (allowed start count retry)
      (asteroid::signup-window-step 160 100 7 7 60)
    (true allowed) (is = 160 start) (is = 1 count) (is = 0 retry)))

(define-test signup-window/rejects-invalid-limit
  (fail (asteroid::signup-window-step 100 0 0 0 60) type-error))

(define-test signup-admission/rejects-before-account-or-session-work
  (dolist (method '(:get :post))
    (dolist (retry '(7 nil))
      (let ((side-effects 0) (budgets ()) (session (make-hash-table)))
        (call-with-account-actor
         nil "asteroid/register"
         (lambda ()
           (with-stubbed-functions
               ((asteroid::signup-admission-check
                 (lambda (kind) (push kind budgets) (values nil retry)))
                (asteroid::create-user
                 (lambda (&rest args) (declare (ignore args)) (incf side-effects)))
                (asteroid::hash-password
                 (lambda (&rest args) (declare (ignore args)) (incf side-effects)))
                (asteroid::find-user-by-username
                 (lambda (&rest args) (declare (ignore args)) (incf side-effects)))
                (asteroid::make-account-csrf-token
                 (lambda () (incf side-effects)))
                (asteroid::load-template (lambda (name) name))
                (clip:process-to-string
                 (lambda (&rest args) (declare (ignore args)) nil)))
             (is string= ""
                 (funcall (radiance:dispatch-function
                           (radiance:uri-dispatcher 'asteroid::register))))
             (is = (if retry 429 503) (radiance:return-code radiance:*response*))
             (is string= (if retry "7" "60") (radiance:header "Retry-After" radiance:*response*))
             (is string= "no-store" (radiance:header "Cache-Control" radiance:*response*))))
         :method method :token nil :session session)
        (is equal (list (if (eq method :get) :view :submit)) budgets)
        (is = 0 side-effects)
        (is = 0 (hash-table-count session))))))
