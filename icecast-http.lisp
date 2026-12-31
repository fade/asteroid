;;;; SPDX-License-Identifier: AGPL-3.0-or-later
(in-package :asteroid)

(defvar *stream-base-url*)

(defun icecast-admin-uri (url)
  "Validate URL for administrative requests. Return URI and a fixed failure reason."
  (handler-case
      (let* ((uri (if (puri:uri-p url) (puri:copy-uri url) (puri:parse-uri url)))
             (host (puri:uri-host uri))
             (scheme (puri:uri-scheme uri)))
        (cond
          ((or (not (member scheme '(:http :https)))
               (not (and host (plusp (length host))))
               (find-if (lambda (char)
                          (or (find char "@\\/?#") (<= (char-code char) 32)))
                        host)
               (puri:uri-fragment uri)
               (and (puri:uri-port uri) (not (<= 1 (puri:uri-port uri) 65535))))
           (values nil :invalid-endpoint))
          ((and (eq scheme :http)
                (not (member (string-downcase host) '("localhost" "127.0.0.1" "::1")
                             :test #'string=)))
           (values nil :unprotected-transport))
          (t (values uri nil))))
    (error () (values nil :invalid-endpoint))))

(defun icecast-admin-endpoint (base-url resource &optional query)
  "Build an administrative RESOURCE under BASE-URL, preserving its path prefix."
  (multiple-value-bind (base reason) (icecast-admin-uri base-url)
    (declare (ignore reason))
    (when base
      (puri:copy-uri base
                     :path (format nil "~a/admin/~a"
                                   (string-right-trim "/" (or (puri:uri-path base) ""))
                                   resource)
                     :query query :fragment nil))))

(defun icecast-admin-credentials ()
  "Read deployment credentials. Return authorization or a fixed failure reason."
  (let ((password (uiop:getenv "ICECAST_ADMIN_PASSWORD"))
        (user (or (uiop:getenv "ICECAST_ADMIN_USER") "admin")))
    (cond
      ((or (null password) (zerop (length password)))
       (values nil :missing-password))
      ((or (zerop (length user)) (find #\: user)
           (some (lambda (value)
                   (find-if (lambda (char)
                              (or (< (char-code char) 32) (= (char-code char) 127)))
                            value))
                 (list user password)))
       (values nil :invalid-credentials))
      (t (values (list user password) nil)))))

(defun icecast-admin-request (url)
  "Read a successful admin response without redirects or credential diagnostics.
Require verified TLS except for literal loopback HTTP endpoints."
  (multiple-value-bind (uri uri-reason) (icecast-admin-uri url)
    (multiple-value-bind (authorization auth-reason) (icecast-admin-credentials)
      (unless (and uri authorization)
        (log:warn "Icecast admin request unavailable: ~a" (or uri-reason auth-reason))
        (return-from icecast-admin-request nil))
      (let ((drakma:*header-stream* nil))
        (handler-case
            (multiple-value-bind (body status)
                (drakma:http-request uri :want-stream nil :connection-timeout 5
                                        :basic-authorization authorization
                                        :redirect nil :proxy nil :verify :required)
              (when (and body (eql status 200))
                (if (stringp body)
                    body
                    (babel:octets-to-string body :encoding :utf-8))))
          (error ()
            (log:warn "Icecast admin request unavailable: request-failed")
            nil))))))
