;;;; SPDX-License-Identifier: AGPL-3.0-or-later
;;;; account-security.lisp - Session-bound account form protection

(in-package :asteroid)

(defvar *account-csrf-lock* (bordeaux-threads:make-lock "account-csrf"))

(defun account-csrf-digest (token)
  "Return the SHA-256 digest of TOKEN as hexadecimal."
  (ironclad:byte-array-to-hex-string
   (ironclad:digest-sequence :sha256 (babel:string-to-octets token :encoding :utf-8))))

(defun make-account-csrf-token ()
  "Issue a token using OS randomness; retain only eight digests in session state."
  (bordeaux-threads:with-lock-held (*account-csrf-lock*)
    (let* ((session (session:start))
           (token (ironclad:byte-array-to-hex-string
                   (ironclad:random-data 32 (ironclad:make-prng :os))))
           (previous (session:field session :account-csrf-digests))
           (digests (cons (account-csrf-digest token)
                          (when (listp previous) previous))))
      ;; The session backend prints persisted fields, so retain no replayable tokens.
      (setf (session:field session :account-csrf-digests)
            (subseq digests 0 (min 8 (length digests))))
      token)))

(defun valid-account-csrf-token-p (candidate)
  "Match CANDIDATE against an active session's digests without issuing a token."
  (and (stringp candidate)
       (= 64 (length candidate))
       (every (lambda (character) (find character "0123456789abcdef")) candidate)
       (bordeaux-threads:with-lock-held (*account-csrf-lock*)
         (let* ((session (session:get))
                (digests (when session (session:field session :account-csrf-digests)))
                (digest (account-csrf-digest candidate)))
           (and (listp digests)
                (some (lambda (expected)
                        (and (stringp expected)
                             (= 64 (length expected))
                             (ironclad:constant-time-equal
                              (babel:string-to-octets expected :encoding :utf-8)
                              (babel:string-to-octets digest :encoding :utf-8))))
                      digests))))))

(defun account-post-error ()
  "Return 405 for a non-POST request, 403 for invalid CSRF, or NIL."
  (cond
    ((not (eq :post (radiance:http-method *request*))) 405)
    ((not (valid-account-csrf-token-p (radiance:post-var "csrf-token"))) 403)))

(defun account-request-error (status &key api)
  "Return an account request error response with STATUS, optionally as an API response."
  (setf (radiance:return-code *response*) status
        (radiance:header "Cache-Control") "no-store")
  (when (= status 405)
    (setf (radiance:header "Allow") (if api "POST" "GET, POST")))
  (let ((message (if (= status 405) "POST required" "Invalid form token; reload the form")))
    (if api
        (api-output `(("status" . "error") ("message" . ,message)) :status status)
        (clip:process-to-string (load-template "error")
                                :error-message message
                                :error-action "Reload the form and try again."))))

(defun render-registration-form (&optional (message ""))
  "Render a non-cacheable registration form with its session-bound token."
  (setf (radiance:header "Cache-Control") "no-store")
  (clip:process-to-string
   (load-template "register")
   :title "Asteroid Radio - Register"
   :csrf-token (make-account-csrf-token)
   :display-error (if (string= message "") "display: none;" "display: block;")
   :display-success "display: none;"
   :error-message message
   :success-message ""))
