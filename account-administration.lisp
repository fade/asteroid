;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package :asteroid)

(defparameter *account-deletion-relations*
  '("USERS" "playlists" "playlist_tracks" "user_favorites" "listening_history"
    "user_listening_history" "track_requests" "user_playlists" "listener_sessions"))

(defparameter *account-deletion-links*
  '(("playlists" "user-id" "USERS" "_id" "c")
    ("playlist_tracks" "playlist_id" "playlists" "_id" "c")
    ("user_favorites" "user-id" "USERS" "_id" "c")
    ("listening_history" "user-id" "USERS" "_id" "c")
    ("user_listening_history" "user_id" "USERS" "_id" "c")
    ("track_requests" "user-id" "USERS" "_id" "c")
    ("track_requests" "reviewed-by" "USERS" "_id" "a")
    ("user_playlists" "user_id" "USERS" "_id" "c")
    ("user_playlists" "reviewed_by" "USERS" "_id" "a")
    ("listener_sessions" "user_id" "USERS" "_id" "n")))

(defun account-target-ids (text)
  "Return sorted unique IDs from at most fifty comma-separated explicit targets."
  (unless (and (stringp text) (<= 1 (length text) 999))
    (error 'validation-error :message "Select between one and fifty accounts"))
  (let ((parts (uiop:split-string text :separator ",")))
    (unless (<= 1 (length parts) 50)
      (error 'validation-error :message "Select between one and fifty accounts"))
    (sort (remove-duplicates (mapcar #'account-id parts)) #'<)))

(defun account-action (action)
  "Validate an explicit bulk account action without interning request input."
  (unless (member action '("activate" "deactivate" "delete") :test #'equal)
    (error 'validation-error :message "Invalid account action"))
  action)

(defun account-placeholders (ids)
  "Return SQL parameter placeholders for a nonempty bounded target list."
  (format nil "~{~a~^,~}" (make-list (length ids) :initial-element "?")))

(defun account-confirmation-text (action ids)
  "Return the exact confirmation phrase for ACTION and canonical IDS."
  (format nil "~a ~{~d~^,~}" (string-upcase action) ids))

(defun verify-account-deletion-schema ()
  "Reject unsupported deletion relations, incoming links, or executable side effects."
  (unless (equal "origin" (gethash "mode" (first
            (rdb:sql "SELECT current_setting('session_replication_role') AS mode"))))
    (error 'database-error :message "Deletion requires enforced referential integrity"))
  (let* ((names *account-deletion-relations*)
         (marks (account-placeholders names))
         (relations
           (apply #'rdb:sql
                  (format nil
                   "SELECT c.oid, c.relname AS name, c.relkind::text AS kind,
                           c.relrowsecurity AS rls, c.relispartition AS partitioned,
                           to_regclass(quote_ident(c.relname))=c.oid AS resolved,
                           EXISTS(SELECT 1 FROM pg_inherits
                                  WHERE inhrelid=c.oid OR inhparent=c.oid) AS inherited,
                           EXISTS(SELECT 1 FROM pg_trigger
                                  WHERE tgrelid=c.oid AND NOT tgisinternal
                                  AND ((tgtype & 8)<>0 OR
                                       (c.relname='listener_sessions' AND (tgtype & 16)<>0)))
                             AS triggers,
                           EXISTS(SELECT 1 FROM pg_rewrite WHERE ev_class=c.oid
                                  AND (ev_type='4' OR
                                       (c.relname='listener_sessions' AND ev_type='2')))
                             AS rules
                    FROM pg_class c WHERE c.relnamespace='public'::regnamespace
                    AND c.relname IN (~a)" marks)
                  names))
         (links
           (apply #'rdb:sql
                  (format nil
                   "SELECT child.relname AS child, ns.nspname AS child_schema,
                           ca.attname AS field, parent.relname AS parent,
                           pa.attname AS parent_field, k.confdeltype::text AS action,
                           k.convalidated AS valid, k.condeferrable AS deferred,
                           ((SELECT count(*) FROM pg_trigger WHERE tgconstraint=k.oid)=4
                            AND NOT EXISTS(SELECT 1 FROM pg_trigger WHERE tgconstraint=k.oid
                                           AND tgenabled NOT IN ('O','A'))) AS enforced,
                           cardinality(k.conkey) AS width,
                           cardinality(k.confkey) AS parent_width
                    FROM pg_constraint k
                    JOIN pg_class child ON child.oid=k.conrelid
                    JOIN pg_namespace ns ON ns.oid=child.relnamespace
                    JOIN pg_class parent ON parent.oid=k.confrelid
                    JOIN pg_attribute ca ON ca.attrelid=child.oid AND ca.attnum=k.conkey[1]
                    JOIN pg_attribute pa ON pa.attrelid=parent.oid AND pa.attnum=k.confkey[1]
                    WHERE k.contype='f' AND parent.relnamespace='public'::regnamespace
                    AND parent.relname IN (~a)" marks)
                  names)))
    (unless (and (= (length names) (length relations))
                 (every (lambda (row)
                          (and (equal "r" (gethash "kind" row))
                               (gethash "resolved" row)
                               (notany (lambda (key) (gethash key row))
                                       '("rls" "partitioned" "inherited" "triggers" "rules"))))
                        relations)
                 (= (length links) (length *account-deletion-links*))
                 (every
                  (lambda (row)
                    (and (equal "public" (gethash "child_schema" row))
                         (gethash "valid" row) (gethash "enforced" row)
                         (not (gethash "deferred" row))
                         (= 1 (gethash "width" row) (gethash "parent_width" row))
                         (member (mapcar (lambda (key) (gethash key row))
                                         '("child" "field" "parent" "parent_field" "action"))
                                 *account-deletion-links* :test #'equal)))
                  links)
                 (every
                  (lambda (expected)
                    (= 1 (count expected links
                                :key (lambda (row)
                                       (mapcar (lambda (key) (gethash key row))
                                               '("child" "field" "parent"
                                                 "parent_field" "action")))
                                :test #'equal)))
                  *account-deletion-links*))
      (error 'database-error
             :message "Unsupported deletion schema; use deactivation instead"))
    t))

(defun call-with-account-administration (action thunk)
  "Call THUNK inside a bounded, serialised READ COMMITTED administration transaction."
  (handler-case
      (db:with-transaction ()
        (unless (equal "read committed" (gethash "isolation" (first
                  (rdb:sql "SELECT current_setting('transaction_isolation') AS isolation"))))
          (error 'database-error :message "Account changes require read committed isolation"))
        (unless (gethash "resolved" (first
                  (rdb:sql "SELECT to_regclass('\"USERS\"')='public.\"USERS\"'::regclass
                            AS resolved")))
          (error 'database-error :message "Unsupported account schema"))
        (rdb:sql "SET LOCAL lock_timeout='2s'")
        (rdb:sql
         (format nil "LOCK TABLE ~{~a~^, ~} IN SHARE ROW EXCLUSIVE MODE"
                 (mapcar (lambda (name) (format nil "public.\"~a\"" name))
                         (if (equal action "delete")
                             *account-deletion-relations* '("USERS")))))
        (when (equal action "delete") (verify-account-deletion-schema))
        (funcall thunk))
    (asteroid-error (condition) (error condition))
    (error () (error 'database-error :message "Account administration failed"))))

(defun account-deletion-counts (ids)
  "Count approved cascades and retained sessions for the locked explicit targets."
  (let ((marks (account-placeholders ids)))
    (append
     (loop for (table column) in '(("playlists" "user-id") ("user_favorites" "user-id")
                                  ("listening_history" "user-id")
                                  ("user_listening_history" "user_id")
                                  ("track_requests" "user-id") ("user_playlists" "user_id")
                                  ("listener_sessions" "user_id"))
           collect
           (cons table (gethash "count" (first
                        (apply #'rdb:sql
                               (format nil
                                "SELECT count(*)::bigint AS count FROM public.\"~a\"
                                 WHERE \"~a\" IN (~a)" table column marks)
                               ids)))))
     (list (cons "playlist_tracks"
                 (gethash "count" (first
                  (apply #'rdb:sql
                         (format nil
                          "SELECT count(*)::bigint AS count FROM public.playlist_tracks t
                           JOIN public.playlists p ON p._id=t.playlist_id
                           WHERE p.\"user-id\" IN (~a)" marks)
                         ids))))))))

(defun account-administration-snapshot (action ids actor-id)
  "Validate the locked actor and targets; return exact display data and linked counts."
  (let* ((marks (account-placeholders ids))
         (actor (first (rdb:sql
                        "SELECT role,active FROM public.\"USERS\" WHERE _id=?" actor-id)))
         (rows (apply #'rdb:sql
                      (format nil
                       "SELECT _id,username,email,role,active FROM public.\"USERS\"
                        WHERE _id IN (~a) ORDER BY _id" marks) ids)))
    (unless (and actor (eql 1 (gethash "active" actor))
                 (equalp "admin" (gethash "role" actor)))
      (error 'authorization-error :message "Administrator access required"))
    (unless (= (length ids) (length rows))
      (error 'not-found-error :message "One or more selected accounts no longer exist"))
    (when (and (member action '("deactivate" "delete") :test #'equal)
               (member actor-id ids))
      (error 'authorization-error :message "You cannot deactivate or delete your own account"))
    (when (and (member action '("deactivate" "delete") :test #'equal)
               (not (first (apply #'rdb:sql
                                  (format nil
                                   "SELECT _id FROM public.\"USERS\" WHERE active=1
                                    AND lower(role)='admin' AND _id NOT IN (~a) LIMIT 1"
                                   marks) ids))))
      (error 'authorization-error :message "An active administrator must remain"))
    (when (equal action "delete")
      (dolist (spec '(("track_requests" "user-id" "reviewed-by")
                      ("user_playlists" "user_id" "reviewed_by")))
        (destructuring-bind (table owner reviewer) spec
          (when (first
                 (apply #'rdb:sql
                        (format nil
                         "SELECT _id FROM public.\"~a\" WHERE \"~a\" IN (~a)
                          AND \"~a\" NOT IN (~a) LIMIT 1" table reviewer marks owner marks)
                        (append ids ids)))
            (error 'validation-error
                   :message "Surviving review references prevent deletion; deactivate instead")))))
    (list
     (cons "targets"
           (mapcar (lambda (row)
                     (list (cons "id" (princ-to-string (gethash "_id" row)))
                           (cons "username" (gethash "username" row))
                           (cons "email" (gethash "email" row))
                           (cons "role" (gethash "role" row))
                           (cons "active" (gethash "active" row))))
                   rows))
     (cons "counts" (when (equal action "delete") (account-deletion-counts ids))))))

(defun account-preview-signature (snapshot)
  "Digest the canonical server snapshot using the established digest implementation."
  (account-csrf-digest
   (with-standard-io-syntax (prin1-to-string snapshot))))

(defun make-account-administration-preview (action targets)
  "Issue one five-minute session-bound preview for explicit target IDs."
  (let* ((action (account-action action))
         (ids (account-target-ids targets))
         (actor (account-id (or (get-current-user-id)
                               (error 'authorization-error
                                      :message "Administrator access required"))))
         (snapshot
           (call-with-account-administration
            action (lambda () (account-administration-snapshot action ids actor))))
         (token (ironclad:byte-array-to-hex-string
                 (ironclad:random-data 32 (ironclad:make-prng :os)))))
    (bordeaux-threads:with-lock-held (*account-csrf-lock*)
      (let ((session (session:get)))
        (unless session (error 'authentication-error :message "Session expired"))
        (setf (session:field session :account-administration-preview)
              (list :digest (account-csrf-digest token) :actor actor :action action
                    :ids ids :signature (account-preview-signature snapshot)
                    :expires (+ (get-universal-time) 300)))))
    (append snapshot
            (list (cons "token" token) (cons "action" action)
                  (cons "confirmation" (account-confirmation-text action ids))
                  (cons "expires-in" 300)
                  (cons "retained" '("Aggregate statistics" "Audit records"
                                     "Avatar files" "Generated files"))))))

(defun consume-account-administration-preview (action ids actor token confirmation)
  "Consume an unexpired session preview matching the actor, action, IDs, and exact phrase."
  (bordeaux-threads:with-lock-held (*account-csrf-lock*)
    (let* ((session (session:get))
           (state (when session (session:field session :account-administration-preview))))
      (unless (and (listp state) (getf state :expires)
                   (< (get-universal-time) (getf state :expires))
                   (eql actor (getf state :actor))
                   (equal action (getf state :action)) (equal ids (getf state :ids))
                   (equal confirmation (account-confirmation-text action ids))
                   (stringp token) (= 64 (length token))
                   (every (lambda (char) (find char "0123456789abcdef")) token)
                   (ironclad:constant-time-equal
                    (babel:string-to-octets (account-csrf-digest token) :encoding :utf-8)
                    (babel:string-to-octets (getf state :digest) :encoding :utf-8)))
        (error 'authorization-error :message "Confirmation expired or does not match selection"))
      (setf (session:field session :account-administration-preview) nil)
      (getf state :signature))))

(defun confirm-account-administration (action targets token confirmation)
  "Atomically apply an exact confirmed batch after rechecking schema, actor, and snapshot."
  (let* ((action (account-action action))
         (ids (account-target-ids targets))
         (actor (account-id (or (get-current-user-id)
                               (error 'authorization-error
                                      :message "Administrator access required"))))
         (signature (consume-account-administration-preview
                     action ids actor token confirmation)))
    (call-with-account-administration
     action
     (lambda ()
       (unless (equal signature
                      (account-preview-signature
                       (account-administration-snapshot action ids actor)))
         (error 'authorization-error :message "Accounts or linked counts changed; preview again"))
       (when (equal action "delete")
         (dolist (spec '(("track_requests" "user-id") ("user_playlists" "user_id")))
           (apply #'rdb:sql
                  (format nil "DELETE FROM public.\"~a\" WHERE \"~a\" IN (~a)"
                          (first spec) (second spec) (account-placeholders ids))
                  ids)))
       (let ((rows
               (if (equal action "delete")
                   (apply #'rdb:sql
                          (format nil "DELETE FROM public.\"USERS\" WHERE _id IN (~a)
                                       RETURNING _id" (account-placeholders ids))
                          ids)
                   (apply #'rdb:sql
                          (format nil "UPDATE public.\"USERS\" SET active=? WHERE _id IN (~a)
                                       RETURNING _id" (account-placeholders ids))
                          (if (equal action "activate") 1 0) ids))))
         (unless (= (length ids) (length rows))
           (error 'database-error :message "Account batch did not match the confirmed targets"))
         (length rows))))))

(define-api asteroid/users/preview (action ids) ()
  "Preview one explicit administrator account batch without mutating accounts."
  (unless (require-role :admin :api t)
    (return-from asteroid/users/preview
      (api-output '(("status" . "error") ("message" . "Administrator access required"))
                  :status 403)))
  (let ((status (account-post-error)))
    (when status
      (return-from asteroid/users/preview (account-request-error status :api t))))
  (setf (header "Cache-Control") "no-store")
  (with-error-handling
    (api-output (list (cons "status" "success")
                      (cons "preview" (make-account-administration-preview action ids))))))

(define-api asteroid/users/confirm (action ids preview-token confirmation) ()
  "Apply an exact, session-bound confirmed administrator account batch."
  (unless (require-role :admin :api t)
    (return-from asteroid/users/confirm
      (api-output '(("status" . "error") ("message" . "Administrator access required"))
                  :status 403)))
  (let ((status (account-post-error)))
    (when status
      (return-from asteroid/users/confirm (account-request-error status :api t))))
  (setf (header "Cache-Control") "no-store")
  (with-error-handling
    (api-output
     (list (cons "status" "success")
           (cons "changed" (confirm-account-administration
                            action ids preview-token confirmation))))))
