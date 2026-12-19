;;;; SPDX-License-Identifier: AGPL-3.0-or-later
;;;; registration.lisp - Unicode new-account validation

(in-package :asteroid-tests)

(defun unicode-test-name (code length)
  "Return LENGTH copies of the Unicode character at CODE."
  (make-string length :initial-element (code-char code)))

(define-test existing-identities/login-does-not-apply-new-name-rules
  (let ((name "legacy name") (lookups ()))
    (with-stubbed-functions
        ((asteroid::valid-new-username-p
          (lambda (&rest arguments)
            (declare (ignore arguments))
            (error "New-name validation reached an existing identity.")))
         (asteroid::find-user-by-username
          (lambda (username) (push username lookups) :legacy-user))
         (dm:field
          (lambda (user field)
            (declare (ignore user))
            (cond ((string= field "active") 1)
                  ((string= field "password-hash") "synthetic-test-hash"))))
         ((setf dm:field)
          (lambda (value user field) (declare (ignore user field)) value))
         (asteroid::verify-password
          (lambda (password hash) (declare (ignore password hash)) t))
         (asteroid::format-timestamp-iso8601
          (lambda (timestamp) (declare (ignore timestamp)) "synthetic-timestamp"))
         (asteroid::data-model-save
          (lambda (user) (declare (ignore user)) t)))
      (is eq :legacy-user (asteroid::authenticate-user name "test-password"))
      (is equal (list name) lookups)
      (is eq name (first lookups)))))

(define-test new-usernames/count-unicode-scalars
  (dolist (code '(#x61 #xe9 #x4e2d #x1f680))
    (false (asteroid::valid-new-username-p (unicode-test-name code 2)))
    (true (asteroid::valid-new-username-p (unicode-test-name code 3)))
    (true (asteroid::valid-new-username-p (unicode-test-name code 50)))
    (false (asteroid::valid-new-username-p (unicode-test-name code 51)))))

(define-test new-usernames/reject-whitespace-controls-and-non-scalars
  (dolist (code '(#x9 #xa #xb #xc #xd #x20 #x85 #xa0 #x1680
                 #x2000 #x2001 #x2002 #x2003 #x2004 #x2005 #x2006
                 #x2007 #x2008 #x2009 #x200a #x2028 #x2029 #x202f #x205f #x3000
                 #x0 #x1 #x1f #x7f #x9f #xd800 #xdfff))
    (let ((character (code-char code)))
      (when character
        (false (asteroid::valid-new-username-p
                (concatenate 'string "a" (string character) "b")))))))

(defun valid-unicode-test-names ()
  "Return names that exercise scripts, combining marks, and joiners."
  (list "José" "李小龍" "مريم"
        (concatenate 'string "e" (string (code-char #x301)) "x")
        (concatenate 'string "ب" (string (code-char #x200c)) "ت")
        (unicode-test-name #x1f680 50)))

(define-test new-usernames/accept-multicultural-spelling
  (dolist (name (valid-unicode-test-names))
    (true (asteroid::valid-new-username-p name))
    (false (asteroid::new-account-input-error name "e" "x"))))

(define-test account-inputs/reject-before-hashing-or-model-access
  (let ((hashes 0) (hulls 0) (inserts 0))
    (with-stubbed-functions
        ((asteroid::hash-password
          (lambda (&rest arguments) (declare (ignore arguments)) (incf hashes)))
         (dm:hull
          (lambda (&rest arguments) (declare (ignore arguments)) (incf hulls)))
         (dm:insert
          (lambda (&rest arguments) (declare (ignore arguments)) (incf inserts))))
      (dolist (inputs (append
                       (loop for name in (list nil 42 '("name") "" "ab" "a b"
                                               (unicode-test-name #x1f680 51))
                             collect (list name "email" "password"))
                       (loop for email in '(nil 42 "" ("email"))
                             collect (list "name" email "password"))
                       (loop for password in '(nil 42 "" ("password"))
                             collect (list "name" "email" password))))
        (fail (apply #'asteroid::create-user inputs) asteroid::validation-error)
        (is = 0 hashes)
        (is = 0 hulls)
        (is = 0 inserts)))))

(defun call-registration (fields method)
  "Return creation calls, lookups, rendered bindings, status, and redirect."
  (let ((calls ()) (lookups ()) (rendered nil))
    (call-with-account-actor
     nil "asteroid/register"
     (lambda ()
       (setf (radiance:http-method radiance:*request*) method)
       (dolist (field fields)
         (setf (gethash (car field) (radiance:post-data radiance:*request*)) (cdr field)))
       (with-stubbed-functions
           ((asteroid::fixed-window-check
             (lambda (&rest arguments) (declare (ignore arguments)) t))
            (asteroid::find-user-by-username
             (lambda (name) (push name lookups) nil))
            (asteroid::create-user
             (lambda (&rest arguments) (push arguments calls) t))
            (asteroid::load-template (lambda (name) name))
            (clip:process-to-string
             (lambda (template &rest bindings)
               (declare (ignore template))
               (setf rendered bindings)
               "registration-form")))
         (funcall (radiance:dispatch-function
                   (radiance:uri-dispatcher 'asteroid::register))))
       (values (nreverse calls) (nreverse lookups) rendered
               (radiance:return-code radiance:*response*)
               (radiance:header "Location" radiance:*response*))))))

(defun registration-fields (&key (username "name") (email "email")
                                (password "x") (confirmation "x"))
  "Return synthetic form inputs without any encoding conversion."
  (list (cons "username" username) (cons "email" email)
        (cons "password" password) (cons "confirm-password" confirmation)))

(define-test registration/rejects-malformed-input-before-account-access
  (dolist (fields (list nil
                       (registration-fields :username nil)
                       (registration-fields :username '("name"))
                       (registration-fields :username "ab")
                       (registration-fields :username (unicode-test-name #x1f680 51))
                       (registration-fields :username "a b")
                       (registration-fields :email nil)
                       (registration-fields :email '("email"))
                       (registration-fields :email "")
                       (registration-fields :password nil)
                       (registration-fields :password '("password"))
                       (registration-fields :password "")
                       (registration-fields :confirmation nil)
                       (registration-fields :confirmation '("x"))
                       (registration-fields :confirmation "different")))
    (multiple-value-bind (calls lookups rendered) (call-registration fields :post)
      (false calls)
      (false lookups)
      (is string= "display: block;" (getf rendered :display-error))
      (true (getf rendered :error-message)))))

(define-test registration/preserves-valid-unicode-spelling
  (dolist (name (valid-unicode-test-names))
    (multiple-value-bind (calls lookups rendered status location)
        (call-registration (registration-fields :username name) :post)
      (is equal (list (list name "email" "x" :role :listener :active t)) calls)
      (is eq name (first (first calls)))
      (is equal (list name name) lookups)
      (false rendered)
      (is = 303 status)
      (is string= "/asteroid/profile" location))))

(define-test registration/shows-empty-get-without-error
  (multiple-value-bind (calls lookups rendered) (call-registration nil :get)
    (false calls)
    (false lookups)
    (is string= "display: none;" (getf rendered :display-error))
    (is string= "" (getf rendered :error-message))))

(defun call-admin-registration (username email password)
  "Return creation status and captured calls for an authorized administrator."
  (let ((calls ()))
    (values
     (call-with-account-actor
      :admin "api/asteroid/users/create"
      (lambda ()
        (with-stubbed-functions
            ((asteroid::create-user
              (lambda (&rest arguments) (push arguments calls) t))
             (radiance:api-output
              (lambda (data &key (status 200) &allow-other-keys)
                (declare (ignore data)) status)))
          (radiance:call-api "asteroid/users/create" username email password "listener"))))
     (nreverse calls))))

(define-test admin-registration/rejects-malformed-input-before-creation
  (dolist (inputs '((nil "email" "x") (("name") "email" "x")
                    ("a b" "email" "x") ("name" nil "x") ("name" ("email") "x")
                    ("name" "" "x") ("name" "email" nil) ("name" "email" ("x"))
                    ("name" "email" "")))
    (multiple-value-bind (status calls) (apply #'call-admin-registration inputs)
      (is = 400 status)
      (false calls))))

(define-test admin-registration/preserves-valid-unicode-spelling
  (dolist (name (valid-unicode-test-names))
    (multiple-value-bind (status calls) (call-admin-registration name "email" "x")
      (is = 200 status)
      (is eq name (first (first calls)))
      (is equal (list (list name "email" "x" :role :listener :active t)) calls))))
