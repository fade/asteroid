;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package :asteroid-tests)

(define-condition expected-transaction-abort (error) ()
  (:report "Expected test transaction abort"))

(define-test account-lifecycle)

(defun call-with-lifecycle-functions (stubs thunk)
  "Call THUNK with serial function substitutions, then restore all definitions."
  (let ((originals (mapcar (lambda (stub)
                            (cons (car stub)
                                  (when (fboundp (car stub)) (fdefinition (car stub)))))
                          stubs)))
    (unwind-protect
         (progn
           (dolist (stub stubs) (setf (fdefinition (car stub)) (cdr stub)))
           (funcall thunk))
      (dolist (original originals)
        (if (cdr original)
            (setf (fdefinition (car original)) (cdr original))
            (fmakunbound (car original)))))))

(defun reset-lifecycle-accounts ()
  "Create synthetic accounts only in the explicitly checked disposable database."
  (rdb:sql "TRUNCATE TABLE \"USERS\" RESTART IDENTITY CASCADE")
  (loop for (name role active) in '(("admin-one" "admin" 1)
                                  ("admin-two" "admin" 1)
                                  ("legacy name" "listener" 1)
                                  ("inactive-admin" "admin" 0))
        do (rdb:sql "INSERT INTO \"USERS\" (username,email,\"password-hash\",role,active)
                    VALUES (?, ?, 'synthetic-unused-hash', ?, ?)"
                    name (concatenate 'string name "@example.invalid") role active)))

(defun lifecycle-account (id)
  "Read a synthetic account from the explicitly checked disposable database."
  (first (rdb:sql "SELECT * FROM \"USERS\" WHERE _id=?" id)))

(defun lifecycle-outcome (thunk)
  "Return a mutation result or the condition class for THUNK."
  (handler-case (if (funcall thunk) :changed :unchanged)
    (asteroid::authorization-error () :denied)
    (asteroid::validation-error () :invalid)
    (asteroid::not-found-error () :missing)
    (error (condition) (format t "~&LIFECYCLE-ERROR ~a~%" condition) :failed)))

(define-test account-lifecycle/existing-mutation-paths
  :parent account-lifecycle
  (call-with-signup-postgres
   (lambda ()
     (reset-lifecycle-accounts)
     (let ((actor 1))
       (call-with-lifecycle-functions
        (list (cons 'session:field (lambda (&rest args) (declare (ignore args)) actor)))
        (lambda ()
          (true (asteroid::deactivate-user "3"))
          (is = 0 (gethash "active" (lifecycle-account 3)))
          (true (asteroid::activate-user 3))
          (true (asteroid::update-user-role 3 :dj))
          (is equal "dj" (gethash "role" (lifecycle-account 3)))
          (is eq :denied (lifecycle-outcome (lambda () (asteroid::deactivate-user 1))))
          (true (asteroid::deactivate-user 2))
          (is eq :denied
              (lifecycle-outcome (lambda () (asteroid::update-user-role 1 :dj))))
          (setf actor 4)
          (dolist (thunk (list (lambda () (asteroid::activate-user 2))
                              (lambda () (asteroid::deactivate-user 3))
                              (lambda () (asteroid::update-user-role 3 :admin))))
            (is eq :denied (lifecycle-outcome thunk)))))))))

(define-test account-lifecycle/stale-model-save-preserves-access
  :parent account-lifecycle
  (call-with-signup-postgres
   (lambda ()
     (reset-lifecycle-accounts)
     (let ((stale (lifecycle-account 2)))
       (true (asteroid::change-user-access 2 :active 0 :actor-id 1))
       (true (asteroid::change-user-access 2 :role :dj :actor-id 1))
       (setf (gethash "password-hash" stale) "synthetic-updated-hash")
       (call-with-lifecycle-functions
        (list (cons 'dm:collection (lambda (model) (declare (ignore model)) "USERS"))
              (cons 'dm:id (lambda (model) (gethash "_id" model)))
              (cons 'dm:field-table #'identity)
              (cons 'dm:field (lambda (model field) (gethash field model)))
              (cons '(setf dm:field)
                    (lambda (value model field) (setf (gethash field model) value)))
              (cons 'asteroid::lambdalite-db-p (constantly nil))
              (cons 'dm:save (lambda (&rest args)
                               (declare (ignore args))
                               (error "Unexpected whole-model save"))))
        (lambda () (is eq stale (asteroid::data-model-save stale))))
       (let ((current (lifecycle-account 2)))
         (is = 0 (gethash "active" current))
         (is equal "dj" (gethash "role" current))
         (is equal "synthetic-updated-hash" (gethash "password-hash" current)))
       (is = 1 (gethash "active" stale))
       (is equal "admin" (gethash "role" stale))))))

(define-test account-lifecycle/handlers-propagate-protection-errors
  :parent account-lifecycle
  (call-with-signup-postgres
   (lambda ()
     (reset-lifecycle-accounts)
     (let ((actor 1)
           (radiance:*request*
             (make-instance 'radiance:request :uri (radiance:make-uri :path "api/")
                                              :http-method :post))
           (radiance:*response* (make-instance 'radiance:response)))
       (call-with-lifecycle-functions
        (list
         (cons 'session:field (lambda (&rest args) (declare (ignore args)) actor))
         (cons 'asteroid::require-role
               (lambda (&rest args) (declare (ignore args)) t))
         (cons 'asteroid::account-post-error (constantly nil))
         (cons 'asteroid::find-user-by-id
               (lambda (id) (lifecycle-account (asteroid::account-id id))))
         (cons 'dm:field (lambda (model field) (gethash field model)))
         (cons 'radiance:api-output
               (lambda (data &key (status 200) &allow-other-keys)
                 (declare (ignore data)) status)))
        (lambda ()
          (is = 403 (radiance:call-api "asteroid/user/activate" "1" "0"))
          (is = 200 (radiance:call-api "asteroid/user/activate" "2" "0"))
          (is = 403 (radiance:call-api "asteroid/user/role" "1" "dj"))
          (setf actor 4)
          (is = 403 (radiance:call-api "asteroid/user/activate" "2" "1"))
          (is = 1 (gethash "active" (lifecycle-account 1)))
          (is = 0 (gethash "active" (lifecycle-account 2)))))))))

(define-test account-lifecycle/strict-identifiers
  :parent account-lifecycle
  (dolist (value '(nil "" " 1" "1 " "+1" "-1" "1x" 0 -1 1.0 "99999999999999999999"))
    (is eq :invalid (lifecycle-outcome (lambda () (asteroid::account-id value)))))
  (is = 1 (asteroid::account-id 1))
  (is = 2 (asteroid::account-id "002")))

(define-test account-lifecycle/authorisation-and-missing-target
  :parent account-lifecycle
  (call-with-signup-postgres
   (lambda ()
     (reset-lifecycle-accounts)
     (dolist (actor '(nil 3 4 99))
       (is eq :denied
           (lifecycle-outcome
            (lambda () (asteroid::change-user-access 2 :active 0 :actor-id actor)))))
     (is = 1 (gethash "active" (lifecycle-account 2)))
     (is eq :missing
         (lifecycle-outcome
          (lambda () (asteroid::change-user-access 99 :active 0 :actor-id 1))))
     (is eq :invalid
         (lifecycle-outcome
          (lambda () (asteroid::change-user-access 2 :role :bogus :actor-id 1))))
     (is eq :invalid
         (lifecycle-outcome
          (lambda () (asteroid::change-user-access 2 :active 2 :actor-id 1))))
     (is equal "admin" (gethash "role" (lifecycle-account 2))))))

(define-test account-lifecycle/self-and-final-administrator
  :parent account-lifecycle
  (call-with-signup-postgres
   (lambda ()
     (reset-lifecycle-accounts)
     (is eq :denied
         (lifecycle-outcome
          (lambda () (asteroid::change-user-access 1 :active 0 :actor-id 1))))
     (true (asteroid::change-user-access 2 :active 0 :actor-id 1))
     (is eq :denied
         (lifecycle-outcome
          (lambda () (asteroid::change-user-access 1 :role :dj :actor-id 1))))
     (is equal "admin" (gethash "role" (lifecycle-account 1)))
     (true (asteroid::change-user-access 2 :active 1 :actor-id 1))
     (true (asteroid::change-user-access 1 :role :dj :actor-id 1))
     (is equal "dj" (gethash "role" (lifecycle-account 1)))
     (is eq :denied
         (lifecycle-outcome
          (lambda () (asteroid::change-user-access 3 :active 0 :actor-id 1)))))))

(defun race-lifecycle-changes (first-change second-change)
  "Run two mutations on independent checked connections with a common release barrier."
  (let ((ready (bordeaux-threads:make-semaphore))
        (release (bordeaux-threads:make-semaphore))
        (results (make-array 2 :initial-element :not-run)))
    (let ((threads
            (loop for change in (list first-change second-change)
                  for index from 0
                  collect
                  (let ((thunk change) (slot index))
                    (bordeaux-threads:make-thread
                     (lambda ()
                       (setf (aref results slot)
                             (call-with-signup-postgres
                              (lambda ()
                                (bordeaux-threads:signal-semaphore ready)
                                (bordeaux-threads:wait-on-semaphore release)
                                (lifecycle-outcome thunk))))))))))
      (dotimes (index 2) (bordeaux-threads:wait-on-semaphore ready))
      (bordeaux-threads:signal-semaphore release :count 2)
      (dolist (thread threads) (bordeaux-threads:join-thread thread)))
    results))

(define-test account-lifecycle/concurrent-stale-save-and-access-change
  :parent account-lifecycle
  (call-with-signup-postgres
   (lambda ()
     (call-with-lifecycle-functions
      (list (cons 'dm:collection (lambda (model) (declare (ignore model)) "USERS"))
            (cons 'dm:id (lambda (model) (gethash "_id" model)))
            (cons 'dm:field-table #'identity)
            (cons 'dm:field (lambda (model field) (gethash field model)))
            (cons '(setf dm:field)
                  (lambda (value model field) (setf (gethash field model) value)))
            (cons 'asteroid::lambdalite-db-p (constantly nil)))
      (lambda ()
        (dotimes (iteration 12)
          (reset-lifecycle-accounts)
          (let* ((stale (lifecycle-account 2))
                 (results
                   (race-lifecycle-changes
                    (lambda ()
                      (asteroid::change-user-access 2 :active 0 :actor-id 1)
                      (asteroid::change-user-access 2 :role :dj :actor-id 1))
                    (lambda () (asteroid::data-model-save stale)))))
            (format t "~&STALE-SAVE-RACE ~d ~s~%" iteration results)
            (is = 2 (count :changed results))
            (is = 0 (gethash "active" (lifecycle-account 2)))
            (is equal "dj" (gethash "role" (lifecycle-account 2))))))))))

(define-test account-lifecycle/concurrent-self-demotions
  :parent account-lifecycle
  (call-with-signup-postgres
   (lambda ()
     (dotimes (iteration 12)
       (reset-lifecycle-accounts)
       (let ((results
               (race-lifecycle-changes
                (lambda () (asteroid::change-user-access 1 :role :dj :actor-id 1))
                (lambda () (asteroid::change-user-access 2 :role :dj :actor-id 2)))))
         (format t "~&SELF-DEMOTION-RACE ~d ~s~%" iteration results)
         (is = 1 (count :changed results))
         (is = 1 (count :denied results))
         (is = 1 (gethash "count" (first (rdb:sql
                  "SELECT count(*)::integer AS count FROM \"USERS\"
                   WHERE role='admin' AND active=1")))))))))

(define-test account-lifecycle/concurrent-mutual-deactivation
  :parent account-lifecycle
  (call-with-signup-postgres
   (lambda ()
     (dotimes (iteration 12)
       (reset-lifecycle-accounts)
       (let ((results
               (race-lifecycle-changes
                (lambda () (asteroid::change-user-access 2 :active 0 :actor-id 1))
                (lambda () (asteroid::change-user-access 1 :active 0 :actor-id 2)))))
         (format t "~&DEACTIVATION-RACE ~d ~s~%" iteration results)
         (is = 1 (count :changed results))
         (is = 1 (count :denied results))
         (is = 1 (gethash "count" (first (rdb:sql
                  "SELECT count(*)::integer AS count FROM \"USERS\"
                   WHERE role='admin' AND active=1")))))))))

(define-test account-lifecycle/lock-timeout-and-rollback
  :parent account-lifecycle
  (call-with-signup-postgres
   (lambda ()
     (reset-lifecycle-accounts)
     (let ((result :not-run))
       (db:with-transaction ()
         (rdb:sql "LOCK TABLE \"USERS\" IN SHARE ROW EXCLUSIVE MODE")
         (bordeaux-threads:join-thread
          (bordeaux-threads:make-thread
           (lambda ()
             (setf result
                   (call-with-signup-postgres
                    (lambda ()
                      (lifecycle-outcome
                       (lambda ()
                         (asteroid::change-user-access 2 :active 0 :actor-id 1))))))))))
       (is eq :failed result)
       (is = 1 (gethash "active" (lifecycle-account 2))))
     (handler-case
         (db:with-transaction ()
           (true (asteroid::change-user-access 2 :active 0 :actor-id 1))
           (error 'expected-transaction-abort))
       (expected-transaction-abort () nil))
     (is = 1 (gethash "active" (lifecycle-account 2))))))

(define-test account-lifecycle/reject-stale-snapshot-isolation
  :parent account-lifecycle
  (call-with-signup-postgres
   (lambda ()
     (reset-lifecycle-accounts)
     (db:with-transaction ()
       (rdb:sql "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
       (is eq :failed
           (lifecycle-outcome
            (lambda () (asteroid::change-user-access 2 :active 0 :actor-id 1)))))
     (is = 1 (gethash "active" (lifecycle-account 2))))))
