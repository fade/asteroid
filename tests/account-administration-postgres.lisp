;;;; SPDX-License-Identifier: AGPL-3.0-or-later
(in-package :asteroid-tests)
(defvar *bulk-test-session* nil)
(defvar *bulk-test-actor* 1)
(define-test account-administration)

(defun preview-value (key preview)
  "Read a field from a server preview."
  (cdr (assoc key preview :test #'equal)))

(defun call-with-bulk-session (thunk)
  "Run THUNK with synthetic sessions and real transactional account checks."
  (let ((*bulk-test-session* (make-hash-table)) (*bulk-test-actor* 1))
    (call-with-lifecycle-functions
     (list
      (cons 'asteroid::get-current-user-id (lambda () *bulk-test-actor*))
      (cons 'session:start (lambda (&rest args)
                             (declare (ignore args)) *bulk-test-session*))
      (cons 'session:get (lambda (&rest args)
                           (declare (ignore args)) *bulk-test-session*))
      (cons 'session:field
            (lambda (owner &optional field)
              (gethash (or field owner) *bulk-test-session*)))
      (cons '(setf session:field)
            (lambda (value owner &optional field)
              (setf (gethash (or field owner) *bulk-test-session*) value))))
     thunk)))

(defun apply-bulk-preview (action ids preview &optional confirmation)
  "Confirm PREVIEW using its token and exact phrase unless explicitly overridden."
  (asteroid::confirm-account-administration
   action ids (preview-value "token" preview)
   (or confirmation (preview-value "confirmation" preview))))

(defun seed-account-deletion-links ()
  "Populate actual relations with synthetic account-linked records."
  (rdb:sql "TRUNCATE tracks CASCADE")
  (rdb:sql "INSERT INTO tracks (_id,title,\"file-path\") VALUES (1,'Synthetic','fixture')")
  (rdb:sql "INSERT INTO playlists (_id,\"user-id\",name) VALUES
            (1,2,'Synthetic playlist'),(2,3,'Synthetic second playlist')")
  (rdb:sql "INSERT INTO playlist_tracks (playlist_id,track_id,position) VALUES (1,1,1)")
  (rdb:sql "INSERT INTO user_favorites (\"user-id\",track_title) VALUES (2,'Fixture')")
  (rdb:sql "INSERT INTO listening_history (\"user-id\",track_title) VALUES (2,'Fixture')")
  (rdb:sql "INSERT INTO user_listening_history (user_id,track_title) VALUES (3,'Fixture')")
  (rdb:sql "INSERT INTO track_requests (\"user-id\",track_title,\"reviewed-by\")
            VALUES (2,'Fixture',3)")
  (rdb:sql "INSERT INTO user_playlists (user_id,name,reviewed_by) VALUES (3,'Fixture',2)")
  (rdb:sql "INSERT INTO listener_sessions (session_id,ip_hash,mount,user_id)
            VALUES ('synthetic-retained','synthetic-unused-hash','fixture',2)")
  (rdb:sql "INSERT INTO listener_daily_stats (date,mount,unique_listeners)
            VALUES (CURRENT_DATE,'synthetic-retained',17)
            ON CONFLICT (date,mount) DO UPDATE SET unique_listeners=17")
  (rdb:sql "INSERT INTO scheduler_events (event,actor) VALUES ('enabled','synthetic-retained')"))

(define-test account-administration/api-requires-admin-post-and-csrf
  :parent account-administration
  (let ((radiance:*request*
          (make-instance 'radiance:request :uri (radiance:make-uri :path "api/")
                                           :http-method :get))
        (radiance:*response* (make-instance 'radiance:response)))
    (call-with-lifecycle-functions
     (list
      (cons 'asteroid::require-role (lambda (&rest args) (declare (ignore args)) nil))
      (cons 'radiance:api-output
            (lambda (data &key (status 200) &allow-other-keys)
              (declare (ignore data)) status)))
     (lambda ()
       (is = 403 (radiance:call-api "asteroid/users/preview" "delete" "3"))
       (is = 403 (radiance:call-api "asteroid/users/confirm" "delete" "3" "bad" "yes"))))
    (call-with-lifecycle-functions
     (list
      (cons 'asteroid::require-role (lambda (&rest args) (declare (ignore args)) t))
      (cons 'session:get (constantly nil))
      (cons 'radiance:api-output
            (lambda (data &key (status 200) &allow-other-keys)
              (declare (ignore data)) status)))
     (lambda ()
       (is = 405 (radiance:call-api "asteroid/users/preview" "delete" "3"))
       (is = 405 (radiance:call-api "asteroid/users/confirm" "delete" "3" "bad" "yes"))
       (setf (radiance:http-method radiance:*request*) :post)
       (is = 403 (radiance:call-api "asteroid/users/preview" "delete" "3"))
       (is = 403 (radiance:call-api "asteroid/users/confirm" "delete" "3" "bad" "yes"))))))

(define-test account-administration/rollback-activation-and-schema-recheck
  :parent account-administration
  (call-with-signup-postgres
   (lambda ()
     (reset-lifecycle-accounts)
     (seed-account-deletion-links)
     (call-with-bulk-session
      (lambda ()
        (let ((changed nil)
              (preview (asteroid::make-account-administration-preview "delete" "2,3")))
          (handler-case
              (db:with-transaction ()
                (setf changed (= 2 (apply-bulk-preview "delete" "2,3" preview)))
                (error 'expected-transaction-abort))
            (expected-transaction-abort () nil))
          (true changed)
          (true (lifecycle-account 2))
          (true (lifecycle-account 3))
          (is = 1 (gethash "count" (first
                   (rdb:sql "SELECT count(*)::integer AS count FROM user_playlists")))))
        (let ((preview (asteroid::make-account-administration-preview "deactivate" "2,3")))
          (is = 2 (apply-bulk-preview "deactivate" "3,2" preview)))
        (let ((preview (asteroid::make-account-administration-preview "activate" "2,3")))
          (is = 2 (apply-bulk-preview "activate" "2,3" preview))
          (is = 1 (gethash "active" (lifecycle-account 2)))
          (is = 1 (gethash "active" (lifecycle-account 3))))
        (let ((preview (asteroid::make-account-administration-preview "delete" "2,3"))
              (checked nil))
          (handler-case
              (db:with-transaction ()
                (rdb:sql "ALTER TABLE user_favorites
                          DROP CONSTRAINT \"user_favorites_user-id_fkey\"")
                (is eq :failed (lifecycle-outcome
                               (lambda () (apply-bulk-preview "delete" "2,3" preview))))
                (setf checked t)
                (error 'expected-transaction-abort))
            (expected-transaction-abort () nil))
          (true checked)
          (true (lifecycle-account 2))))))))

(define-test account-administration/api-valid-token-and-explicit-application-role
  :parent account-administration
  (call-with-signup-postgres
   (lambda ()
     (reset-lifecycle-accounts)
     (call-with-bulk-session
      (lambda ()
        (let ((radiance:*request*
                (make-instance 'radiance:request :uri (radiance:make-uri :path "api/")
                                                 :http-method :post))
              (radiance:*response* (make-instance 'radiance:response)))
          (setf (gethash "csrf-token" (radiance:post-data radiance:*request*))
                (asteroid::make-account-csrf-token))
          (call-with-lifecycle-functions
           (list
            (cons 'asteroid::require-role
                  (lambda (&rest args) (declare (ignore args)) t))
            (cons 'radiance:api-output
                  (lambda (data &key (status 200) &allow-other-keys)
                    (if (= status 200) data (error "Unexpected handler rejection")))))
           (lambda ()
             (db:with-transaction ()
               (rdb:sql "SET LOCAL ROLE asteroid")
               (let* ((data (radiance:call-api "asteroid/users/preview" "delete" "3"))
                      (preview (preview-value "preview" data))
                      (json (cl-json:encode-json-to-string preview)))
                 (is equal "DELETE 3" (preview-value "confirmation" preview))
                 (true (search "\"counts\"" json))
                 (is = 0 (cdr (assoc "playlists" (preview-value "counts" preview)
                                    :test #'equal)))
                 (let ((result
                         (radiance:call-api "asteroid/users/confirm" "delete" "3"
                                            (preview-value "token" preview) "DELETE 3")))
                   (is = 1 (preview-value "changed" result)))
                 (false (lifecycle-account 3))))))))))))

(define-test account-administration/bounded-targets
  :parent account-administration
  (is equal '(2 3) (asteroid::account-target-ids "3,2,3"))
  (dolist (text '("" "1," ",1" " 1" "1 2" "*" "1,abc"))
    (is eq :invalid
        (lifecycle-outcome (lambda () (asteroid::account-target-ids text)))))
  (is eq :invalid
      (lifecycle-outcome
       (lambda () (asteroid::account-target-ids
                   (format nil "~{~d~^,~}" (loop for i from 1 to 51 collect i)))))))

(define-test account-administration/verified-schema-and-retention
  :parent account-administration
  (call-with-signup-postgres
   (lambda ()
     (reset-lifecycle-accounts)
     (seed-account-deletion-links)
     (call-with-bulk-session
      (lambda ()
        (let* ((preview (asteroid::make-account-administration-preview "delete" "3,2"))
               (counts (preview-value "counts" preview)))
          (is equal "DELETE 2,3" (preview-value "confirmation" preview))
          (is = 2 (cdr (assoc "playlists" counts :test #'equal)))
          (dolist (name '("playlist_tracks" "user_favorites" "listening_history"
                          "user_listening_history" "track_requests"
                          "user_playlists" "listener_sessions"))
            (is = 1 (cdr (assoc name counts :test #'equal))))
          (is equal '("2" "3")
              (mapcar (lambda (target) (preview-value "id" target))
                      (preview-value "targets" preview)))
          (is equal "legacy name"
              (preview-value "username" (second (preview-value "targets" preview))))
          (false (equal (preview-value "token" preview)
                        (getf (gethash :account-administration-preview *bulk-test-session*)
                              :digest)))
          (is = 2 (apply-bulk-preview "delete" "2,3" preview))
          (false (lifecycle-account 2))
          (false (lifecycle-account 3))
          (true (lifecycle-account 1))
          (dolist (table '("playlists" "playlist_tracks" "user_favorites"
                           "listening_history" "user_listening_history"
                           "track_requests" "user_playlists"))
            (is = 0 (gethash "count" (first (rdb:sql
                    (format nil "SELECT count(*)::integer AS count FROM ~a" table))))))
          (is = 1 (gethash "count" (first
                   (rdb:sql "SELECT count(*)::integer AS count FROM tracks"))))
          (true (gethash "anonymised" (first
                 (rdb:sql "SELECT user_id IS NULL AS anonymised FROM listener_sessions"))))
          (is = 17 (gethash "unique_listeners" (first
                    (rdb:sql "SELECT unique_listeners FROM listener_daily_stats
                              WHERE mount='synthetic-retained'"))))
          (true (first (rdb:sql "SELECT _id FROM scheduler_events
                                WHERE actor='synthetic-retained'")))
          (is eq :denied (lifecycle-outcome
                         (lambda () (apply-bulk-preview "delete" "2,3" preview))))))))))

(define-test account-administration/bindings-expiry-and-stale-counts
  :parent account-administration
  (call-with-signup-postgres
   (lambda ()
     (reset-lifecycle-accounts)
     (call-with-bulk-session
      (lambda ()
        (let ((preview (asteroid::make-account-administration-preview "deactivate" "2,3")))
          (is eq :denied (lifecycle-outcome
                         (lambda () (apply-bulk-preview "deactivate" "3" preview))))
          (is eq :denied (lifecycle-outcome
                         (lambda () (apply-bulk-preview "delete" "2,3" preview))))
          (is eq :denied (lifecycle-outcome
                         (lambda () (apply-bulk-preview "deactivate" "2,3" preview "yes"))))
          (let ((*bulk-test-actor* 2))
            (is eq :denied (lifecycle-outcome
                           (lambda () (apply-bulk-preview "deactivate" "2,3" preview)))))
          (let ((*bulk-test-session* (make-hash-table)))
            (is eq :denied (lifecycle-outcome
                           (lambda () (apply-bulk-preview "deactivate" "2,3" preview)))))
          (setf (getf (gethash :account-administration-preview *bulk-test-session*) :expires)
                (1- (get-universal-time)))
          (is eq :denied (lifecycle-outcome
                         (lambda () (apply-bulk-preview "deactivate" "2,3" preview))))
          (is = 1 (gethash "active" (lifecycle-account 2))))
        (let ((preview (asteroid::make-account-administration-preview "delete" "3")))
          (rdb:sql "INSERT INTO user_favorites (\"user-id\",track_title) VALUES (3,'New link')")
          (is eq :denied (lifecycle-outcome
                         (lambda () (apply-bulk-preview "delete" "3" preview))))
          (true (lifecycle-account 3))))))))

(define-test account-administration/reviewer-and-atomic-validation
  :parent account-administration
  (call-with-signup-postgres
   (lambda ()
     (reset-lifecycle-accounts)
     (rdb:sql "INSERT INTO track_requests (\"user-id\",track_title,\"reviewed-by\")
               VALUES (1,'Synthetic survivor',2)")
     (call-with-bulk-session
      (lambda ()
        (is eq :invalid
            (lifecycle-outcome
             (lambda () (asteroid::make-account-administration-preview "delete" "2"))))
        (dolist (ids '("1,3" "3,99"))
          (true (member
                 (lifecycle-outcome
                  (lambda () (asteroid::make-account-administration-preview "delete" ids)))
                 '(:denied :missing))))
        (true (lifecycle-account 3))
        (let ((preview (asteroid::make-account-administration-preview "deactivate" "2")))
          (is = 1 (apply-bulk-preview "deactivate" "2" preview))
          (is = 0 (gethash "active" (lifecycle-account 2))))
        (let ((preview (asteroid::make-account-administration-preview "deactivate" "3")))
          (rdb:sql "UPDATE \"USERS\" SET role='dj' WHERE _id=1")
          (is eq :denied (lifecycle-outcome
                         (lambda () (apply-bulk-preview "deactivate" "3" preview))))
          (is = 1 (gethash "active" (lifecycle-account 3)))))))))

(defun check-unsupported-deletion-schema (ddl)
  "Verify synthetic DDL disables deletion, then roll back the schema change."
  (let ((checked nil))
    (handler-case
        (db:with-transaction ()
          (rdb:sql ddl)
          (is eq :failed
              (lifecycle-outcome
               (lambda ()
                 (asteroid::call-with-account-administration "delete" (constantly t)))))
          (setf checked t)
          (error 'expected-transaction-abort))
      (expected-transaction-abort () nil))
    (true checked))
  (true (asteroid::call-with-account-administration "delete" (constantly t))))

(define-test account-administration/unsupported-schema
  :parent account-administration
  (call-with-signup-postgres
   (lambda ()
     (check-unsupported-deletion-schema
      "ALTER TABLE user_favorites DROP CONSTRAINT \"user_favorites_user-id_fkey\"")
     (check-unsupported-deletion-schema
      "CREATE TABLE synthetic_unknown_reference
       (_id serial PRIMARY KEY, user_id integer REFERENCES \"USERS\" ON DELETE CASCADE)")
     (check-unsupported-deletion-schema
      "ALTER TABLE user_playlists RENAME COLUMN user_id TO \"user-id\"")
     (check-unsupported-deletion-schema
      "CREATE TRIGGER synthetic_delete_trigger BEFORE DELETE ON user_favorites
       FOR EACH ROW EXECUTE FUNCTION update_modified_date()")
     (check-unsupported-deletion-schema
      "ALTER TABLE user_favorites ENABLE ROW LEVEL SECURITY")
     (check-unsupported-deletion-schema
      "ALTER TABLE \"USERS\" DISABLE TRIGGER ALL")
     (check-unsupported-deletion-schema
      "SET LOCAL session_replication_role='replica'")
     (check-unsupported-deletion-schema
      "CREATE TABLE synthetic_session_reference
       (_id serial PRIMARY KEY, session_id integer REFERENCES listener_sessions(_id))"))))

(define-test account-administration/concurrent-confirmation-is-single-use
  :parent account-administration
  (call-with-signup-postgres
   (lambda ()
     (reset-lifecycle-accounts)
     (call-with-bulk-session
      (lambda ()
        (let* ((session *bulk-test-session*)
               (preview (asteroid::make-account-administration-preview "delete" "3"))
               (operation (lambda ()
                            (let ((*bulk-test-session* session) (*bulk-test-actor* 1))
                              (apply-bulk-preview "delete" "3" preview))))
               (results (race-lifecycle-changes operation operation)))
          (format t "~&SINGLE-USE-CONFIRMATION ~s~%" results)
          (is = 1 (count :changed results))
          (is = 1 (count :denied results))
          (false (lifecycle-account 3))))))))

(define-test account-administration/concurrent-mutual-removal
  :parent account-administration
  (call-with-signup-postgres
   (lambda ()
     (call-with-bulk-session
      (lambda ()
        (dolist (action '("delete" "deactivate"))
          (dotimes (iteration 8)
            (reset-lifecycle-accounts)
            (let* ((first-session (make-hash-table))
                   (second-session (make-hash-table))
                   (first-preview
                     (let ((*bulk-test-session* first-session) (*bulk-test-actor* 1))
                       (asteroid::make-account-administration-preview action "2")))
                   (second-preview
                     (let ((*bulk-test-session* second-session) (*bulk-test-actor* 2))
                       (asteroid::make-account-administration-preview action "1")))
                   (results
                     (race-lifecycle-changes
                      (lambda ()
                        (let ((*bulk-test-session* first-session) (*bulk-test-actor* 1))
                          (apply-bulk-preview action "2" first-preview)))
                      (lambda ()
                        (let ((*bulk-test-session* second-session) (*bulk-test-actor* 2))
                          (apply-bulk-preview action "1" second-preview))))))
              (format t "~&BULK-REMOVAL-RACE ~a ~d ~s~%" action iteration results)
              (is = 1 (count :changed results))
              (is = 1 (count :denied results))
              (is = 1 (gethash "count" (first
                       (rdb:sql "SELECT count(*)::integer AS count FROM \"USERS\"
                                 WHERE role='admin' AND active=1"))))))))))))
