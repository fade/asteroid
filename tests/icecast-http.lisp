;;;; SPDX-License-Identifier: AGPL-3.0-or-later
(in-package :asteroid-tests)

(defun icecast-status-api-result ()
  "Capture data and keyword options passed to API-OUTPUT by the live status API."
  (let ((radiance:*request*
          (make-instance 'radiance:request
                         :uri (radiance:make-uri :path "api/asteroid/icecast-status")
                         :http-method :get))
        (radiance:*response* (make-instance 'radiance:response)))
    (with-stubbed-functions
        ((radiance:api-output (lambda (data &rest options) (list data options))))
      (radiance:call-api "asteroid/icecast-status"))))

(define-test icecast/recorded-listener-states
  (dolist (entry '(("zero" . "0") ("mounted-zero" . "0")
                   ("multi-mount" . "3") ("unavailable" . "Unavailable")))
    (multiple-value-bind (body status) (recorded-icecast-response (car entry))
      (with-icecast-response (body status)
        (is equal (cdr entry) (partial-listener-text))
        (dolist (mount '("asteroid.mp3" "asteroid-shuffle.mp3" "asteroid.aac"))
          (let ((stats (asteroid::icecast-now-playing asteroid::*stream-base-url* mount)))
            (if (= status 200)
                (is = (parse-integer (cdr entry)) (cdr (assoc :listeners stats)))
                (false stats)))))))
  (multiple-value-bind (body status) (recorded-icecast-response "multi-mount")
    (declare (ignore status))
    (let ((sources (asteroid::parse-icecast-sources body)))
      (is = 2 (length sources))
      (is = 2 (getf (find "/asteroid.mp3" sources :test #'equal
                         :key (lambda (source) (getf source :mount))) :listeners))
      (is = 1 (getf (find "/asteroid-shuffle.mp3" sources :test #'equal
                         :key (lambda (source) (getf source :mount))) :listeners)))))

(define-test icecast/admin-transport-policy
  (with-icecast-response ("<icestats><listeners>0</listeners></icestats>")
    (let ((calls 0))
      (with-stubbed-functions
          ((drakma:http-request
             (lambda (uri &rest options)
               (incf calls)
               (true (puri:uri-p uri))
               (is eq nil (getf options :redirect :not-provided))
               (is eq nil (getf options :proxy :not-provided))
               (is eq :required (getf options :verify))
               (is = 5 (getf options :connection-timeout))
               (true (equal '("admin" "fixture-admin-password")
                            (getf options :basic-authorization)))
               (values "<icestats><listeners>0</listeners></icestats>" 200))))
        (dolist (url '("http://localhost:8000/admin/stats.xml"
                       "http://127.0.0.1:8000/admin/stats.xml"
                       "http://[::1]:8000/admin/stats.xml"
                       "https://ice.example.invalid/admin/stats.xml"))
          (true (asteroid::icecast-admin-request url)))
        (is = 4 calls)
        (dolist (url '(nil "/admin/stats.xml" "ftp://localhost/admin/stats.xml"
                       "http://ice.example.invalid/admin/stats.xml"
                       "http://127.0.0.1.evil.invalid/admin/stats.xml"
                       "http://localhost.evil.invalid/admin/stats.xml"
                       "http://localhost@evil.invalid/admin/stats.xml"
                       "https://user@example.invalid/admin/stats.xml"
                       "https://user:fixture-private@example.invalid/admin/stats.xml"
                       "https://ice.example.invalid/admin/stats.xml#fragment"
                       "http://localhost:99999/admin/stats.xml"))
          (false (asteroid::icecast-admin-request url)))
        (is = 4 calls)))))

(define-test icecast/admin-settings-shared-by-all-request-paths
  (multiple-value-bind (body status) (recorded-icecast-response "multi-mount")
    (with-icecast-response (body status)
      (with-env-vars (("ICECAST_ADMIN_USER" "fixture-admin"))
        (let ((asteroid::*stream-base-url* "https://ice.example.invalid/radio/")
              (seen nil))
          (with-stubbed-functions
              ((drakma:http-request
                 (lambda (uri &rest options)
                   (true (equal '("fixture-admin" "fixture-admin-password")
                                (getf options :basic-authorization)))
                   (push (puri:render-uri uri nil) seen)
                   (values body status))))
            (true (asteroid::icecast-stats-xml asteroid::*stream-base-url*))
            (true (asteroid::fetch-icecast-stats))
            (true (asteroid::fetch-icecast-listclients "/asteroid.mp3"))
            (let* ((result (icecast-status-api-result))
                   (stats (cdr (assoc "icestats" (first result) :test #'equal)))
                   (source (cdr (assoc "source" stats :test #'equal))))
              (is = 2 (cdr (assoc "listeners" source :test #'equal))))
            (is = 3 (count "https://ice.example.invalid/radio/admin/stats.xml"
                           seen :test #'equal))
            (true (member "https://ice.example.invalid/radio/admin/listclients?mount=%2Fasteroid.mp3"
                          seen :test #'equal))))))))

(define-test icecast/missing-or-invalid-credentials-are-unavailable
  (with-icecast-response ("<icestats><listeners>0</listeners></icestats>")
    (dolist (settings '((nil nil) ("" nil) ("fixture-password" "")
                        ("fixture-password" "bad:user") ("fixture-password" "bad
user")))
      (with-env-vars (("ICECAST_ADMIN_PASSWORD" (first settings))
                      ("ICECAST_ADMIN_USER" (second settings)))
        (let ((calls 0))
          (with-stubbed-functions
              ((drakma:http-request
                 (lambda (&rest args)
                   (declare (ignore args))
                   (incf calls)
                   (error "Unexpected HTTP request"))))
            (false (asteroid::fetch-icecast-stats))
            (false (asteroid::fetch-icecast-listclients "/asteroid.mp3"))
            (is equal "Unavailable" (partial-listener-text))
            (is = 503 (getf (second (icecast-status-api-result)) :status))
            (is = 0 calls)))))))

(define-test icecast/redirects-and-errors-do-not-become-zero
  ;; Redirect and malformed/error cases are synthetic protocol tests.
  (dolist (status '(301 302 303 307 308 401 403 404 500))
    (with-icecast-response ("<icestats><listeners>0</listeners></icestats>" status)
      (false (asteroid::fetch-icecast-stats))
      (is equal "Unavailable" (partial-listener-text))
      (is = 503 (getf (second (icecast-status-api-result)) :status))))
  (with-icecast-response (nil)
    (let* ((private "credential-diagnostic-canary")
           (text (capturing-log
                   (with-stubbed-functions
                       ((drakma:http-request
                          (lambda (&rest args)
                            (declare (ignore args))
                            (error "~a" private))))
                     (false (asteroid::fetch-icecast-stats))))))
      (false (search private text))
      (false (search "http://" text)))))

(define-test icecast/redirect-refusal-through-drakma
  ;; Synthetic redirect wire data exercises Drakma without opening a socket.
  (with-env-vars (("ICECAST_ADMIN_PASSWORD" "fixture-wire-password")
                  ("ICECAST_ADMIN_USER" nil))
    (let* ((wire (with-output-to-string (out)
                   (dolist (line '("HTTP/1.1 302 Found"
                                   "Location: https://other.example.invalid/stats"
                                   "Content-Length: 0" "Connection: close" ""))
                     (write-string line out)
                     (write-char #\Return out)
                     (write-char #\Newline out))))
           (input (flexi-streams:make-in-memory-input-stream (babel:string-to-octets wire)))
           (output (flexi-streams:make-in-memory-output-stream))
           (raw (make-two-way-stream input output))
           (original (fdefinition 'drakma:http-request))
           (trace (make-string-output-stream))
           (drakma:*header-stream* trace)
           (status nil) (calls 0))
      (with-stubbed-functions
          ((usocket:socket-connect
             (lambda (&rest args) (declare (ignore args)) (incf calls) nil))
           (usocket:socket-stream (lambda (socket) (declare (ignore socket)) raw))
           (usocket:socket-close (lambda (socket) (declare (ignore socket)) nil))
           (drakma:http-request
             (lambda (&rest args)
               (multiple-value-bind (body code) (apply original args)
                 (setf status code)
                 (values body code)))))
        (false (asteroid::icecast-admin-request "http://127.0.0.1:8000/admin/stats.xml")))
      (is = 1 calls)
      (is = 302 status)
      (is = 0 (length (get-output-stream-string trace))))))

(define-test icecast/tls-verifies-the-requested-host
  (with-env-vars (("ICECAST_ADMIN_PASSWORD" "fixture-tls-password")
                  ("ICECAST_ADMIN_USER" nil))
    (let ((tls nil) (connections 0)
          (raw (make-two-way-stream (make-string-input-stream "")
                                    (make-string-output-stream))))
      ;; Stop at the TLS boundary; no socket or TLS session is created.
      (with-stubbed-functions
          ((usocket:socket-connect
             (lambda (&rest args) (declare (ignore args)) (incf connections) nil))
           (usocket:socket-stream (lambda (socket) (declare (ignore socket)) raw))
           (usocket:socket-close (lambda (socket) (declare (ignore socket)) nil))
           (cl+ssl:make-ssl-client-stream
             (lambda (stream &rest options)
               (declare (ignore stream))
               (setf tls options)
               (error "Synthetic TLS boundary stop"))))
        (false (asteroid::icecast-admin-request "https://ice.example.invalid/admin/stats.xml")))
      (is = 1 connections)
      (is equal "ice.example.invalid" (getf tls :hostname))
      (is eq :required (getf tls :verify)))))
